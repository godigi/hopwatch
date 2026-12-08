import Foundation
import os

private let runnerLog = Logger(subsystem: "com.godigi.hopwatch", category: "runner")

enum HopwatchError: LocalizedError {
    case binaryNotFound
    case scriptError(String)
    case badJSON(String)
    case cancelled
    /// `--show` could not resolve that id. Not a failure of the tool: the
    /// run store rolls over into an archive and is eventually pruned, so a
    /// list held in memory can outlive a record on disk.
    case runNotFound
    /// `CapabilityStore` gated a feature the resolved CLI's handshake
    /// doesn't have — or, for a CLI old enough to exit 3 on
    /// `--capabilities` itself, doesn't demonstrably have. `found` is the
    /// CLI's own `--version` string when the handshake was able to learn
    /// one, nil when it wasn't (a pre-handshake CLI answers neither
    /// `--capabilities` nor `--version`, so there is nothing to cite).
    /// `needs` always comes from `CapabilityStore.requiredVersion` — see
    /// its doc comment for why that's the one place the number lives.
    case cliTooOld(found: String?, needs: String)
    /// `bin/hopwatch` exited 3 because Bash 5+ was not found in Homebrew,
    /// MacPorts, or PATH (macOS only ships Bash 3.2).
    case bash5Required

    var errorDescription: String? {
        switch self {
        case .binaryNotFound:      return BinaryLocator.missingBinaryMessage
        // Exit 3 is the CLI's "the script itself broke" status, deliberately
        // distinct from 1 and 2, which are verdicts about the network. Say
        // so rather than dressing a tool failure up as a diagnosis.
        case .scriptError(let s):  return "hopwatch couldn't complete the check: \(s)"
        case .badJSON(let s):      return "hopwatch returned something unreadable: \(s)"
        case .cancelled:           return "Check cancelled."
        case .runNotFound:         return "That check is no longer in your history — it may have been pruned."
        case .bash5Required:
            return """
                Hopwatch requires Bash 5 or newer (macOS ships Bash 3.2). \
                Install it in Terminal with: brew install bash
                """
        case .cliTooOld(let found, let needs):
            // Reachable only through a user override: the bundled copy
            // (BinaryLocator's first choice after the override itself) is
            // always this exact build's own CLI, so it always answers the
            // handshake. Say so explicitly rather than leaving a user who
            // has never touched Settings → Advanced to wonder what broke.
            let fix = "Point Settings → Advanced back at the app's built-in copy, or update the override."
            guard let found else {
                return """
                    Your hopwatch command doesn't answer this app's version check — \
                    this app needs \(AppVersion.phrase(for: needs)) or newer. \(fix)
                    """
            }
            if found == needs {
                return "The override reports an unexpected version format. \(fix)"
            }
            return """
                Your hopwatch command is too old (\(found)) — this app \
                needs \(AppVersion.phrase(for: needs)) or newer. \(fix)
                """
        }
    }
}

typealias NetdiagError = HopwatchError
typealias NetdiagRunner = HopwatchRunner

/// Runs `hopwatch --json` and decodes the result.
///
/// A plain async function returning a value, not an actor holding state:
/// the concurrency hazard around `Process` is shared mutable state, and a
/// function that owns its process for the length of one call and hands back
/// an immutable result has none.
///
/// `--json` still only emits at the very end of a run — that is acceptance
/// criterion 2, `hopwatch --json | jq .`, and it is why there is no partial
/// result to stream. What *does* stream is the fd-3 progress protocol from
/// `docs/design/watching-it-happen.md`: the CLI points fd 3 at stderr under
/// `--progress` and announces a plan and one event per phase, which this
/// file parses as it arrives and hands to a `ScanProgress`.
struct HopwatchRunner {

    enum Depth {
        /// Everything. Slow, and the only mode that produces bufferbloat,
        /// MTU, per-hop loss and a speed test.
        case full
        /// The CLI's --quick: skips bufferbloat, mtr, the speed test, the
        /// internet loss probe, the baseline diff and the WiFi scan.
        case quick
        /// What an alert triggers. Full depth *minus* bufferbloat, which
        /// deliberately saturates the link — running a load test on a
        /// connection that is already failing makes the user's situation
        /// worse in the middle of whatever they were doing.
        case alertTriggered
        /// Focused throughput test: runs --speed-only to measure download, upload,
        /// latency and jitter, recording the result to history without diagnosing the whole link.
        case speedOnly
        var arguments: [String] {
            switch self {
            case .full:           return ["--json", "--no-gping"]
            case .quick:          return ["--json", "--no-gping", "--quick"]
            case .alertTriggered: return ["--json", "--no-gping", "--no-bufferbloat", "--no-speed"]
            case .speedOnly:      return ["--json", "--no-gping", "--speed-only"]
            }
        }

        /// Rough wall-clock, for the "this usually takes about…" line. An
        /// honest estimate beats a fake progress bar; the CLI's own budget
        /// is 30 s full / 8 s quick and it measures itself against it.
        var estimate: String {
            switch self {
            case .full:           return "about a minute"
            case .quick:          return "about 10 seconds"
            case .alertTriggered: return "about 30 seconds"
            case .speedOnly:      return "about 20 seconds"
            }
        }
    }

    /// Run and decode, reporting progress as it happens.
    ///
    /// Cancellation terminates the child: a scan the user abandoned must not
    /// go on saturating the link, and must not go on holding the monitor
    /// paused.
    static func run(depth: Depth, target: String? = nil,
                    extraArguments: [String] = [],
                    progress: ScanProgress? = nil) async throws -> RunResult {
        var args = depth.arguments + extraArguments
        if let target, !target.isEmpty { args.append(target) }

        // Ordering matters, so events go through an AsyncStream rather than
        // one hop-to-the-main-actor Task per line. The stream buffers FIFO;
        // a task per line does not, and a `done` overtaking its `start`
        // leaves a finished phase rendered as running.
        var continuation: AsyncStream<String>.Continuation?
        var pump: Task<Void, Never>?
        if let progress, await CapabilityStore.shared.supports(.progress) {
            args.append("--progress")
            let (stream, sink) = AsyncStream.makeStream(of: String.self)
            continuation = sink
            pump = Task { @MainActor in
                for await line in stream { progress.ingest(line: line) }
            }
        }

        let started = Date()
        let (out, err, status) = try await execute(arguments: args,
                                                   stderrLines: continuation)
        // Every event is applied before the caller sees the result, so the
        // view never renders a finished run over a half-filled phase list.
        await pump?.value

        // Cancelling terminates the child, which returns here as an
        // ordinary signal status with no JSON on stdout. Saying so as
        // `CancellationError` is what lets the coordinator tell "the user
        // pressed Cancel" apart from "netdiag emitted garbage".
        try Task.checkCancellation()

        if status == 3 {
            if err.contains("requires bash 5+") {
                throw NetdiagError.bash5Required
            }
            let detail = err.isEmpty ? (out.isEmpty ? "exit status 3" : out) : err
            throw NetdiagError.scriptError(String(detail.prefix(400)))
        }
        guard let data = out.data(using: .utf8) else {
            throw NetdiagError.badJSON(String(out.prefix(200)))
        }
        let snapshot: RunSnapshot
        do {
            snapshot = try JSONDecoder().decode(RunSnapshot.self, from: data)
        } catch {
            runnerLog.error("RunSnapshot decode failed: \(error.localizedDescription, privacy: .public)")
            throw NetdiagError.badJSON(String(out.prefix(200)))
        }
        return RunResult(snapshot: snapshot, rawJSON: out, exitCode: status,
                         startedAt: started, finishedAt: Date())
    }

    /// `netdiag --history`, returning both the raw UTF-8 JSON bytes and the
    /// decoded document so callers can persist a fingerprint-validated cache.
    static func historyRaw(limit: Int = 0) async throws -> (data: Data, document: HistoryDocument) {
        try await CapabilityStore.shared.requireSupport(for: .history)
        var args: [String] = []
        if limit > 0 { args.append("--history=\(limit)") } else { args.append("--history") }

        let (out, err, status) = try await execute(arguments: args)
        if status != 0 {
            let detail = err.isEmpty ? out : err
            throw NetdiagError.scriptError(String(detail.prefix(400)))
        }
        guard let data = out.data(using: .utf8) else {
            throw NetdiagError.badJSON(String(out.prefix(200)))
        }
        do {
            return (data, try JSONDecoder().decode(HistoryDocument.self, from: data))
        } catch {
            runnerLog.error("HistoryDocument decode failed: \(error.localizedDescription, privacy: .public)")
            throw NetdiagError.badJSON(String(out.prefix(200)))
        }
    }

    /// `netdiag --history`, decoded. The CLI intentionally exposes one
    /// stable query shape; filters belong in the document consumer so the
    /// command and the GUI cannot drift over unsupported flags.
    static func history(limit: Int = 0) async throws -> HistoryDocument {
        try await historyRaw(limit: limit).document
    }

    /// What `hopwatch --repair=ID --json` prints.
    struct RepairResult: Decodable, Sendable {
        var id: String
        var ok: Bool
        var dryRun: Bool
        var ran: [String]
        var message: String
        enum CodingKeys: String, CodingKey {
            case id, ok, ran, message
            case dryRun = "dry_run"
        }
    }

    /// Run one repair: `hopwatch --repair=ID`.
    static func repair(id: String, params: [String: String] = [:]) async throws -> RepairResult {
        try await CapabilityStore.shared.requireSupport(for: .repair)
        var args = ["--repair=\(id)"]
        for key in params.keys.sorted() {
            args += ["--repair-param", "\(key)=\(params[key] ?? "")"]
        }
        args.append("--json")
        let (out, err, status) = try await execute(arguments: args)
        if status == 3 {
            throw NetdiagError.scriptError(String((err.isEmpty ? out : err).prefix(400)))
        }
        guard let data = out.data(using: .utf8),
              let result = try? JSONDecoder().decode(RepairResult.self, from: data) else {
            throw NetdiagError.badJSON(String(out.prefix(200)))
        }
        return result
    }

    /// Run one repair the user just confirmed: `hopwatch --repair=ID`.
    static func repair(_ repair: RunSnapshot.Diagnosis.Repair) async throws -> RepairResult {
        try await self.repair(id: repair.id, params: repair.params)
    }

    /// `netdiag --show=<id>`, decoded, with the bytes kept alongside.
    ///
    /// Exit 3 is read here as "that id is gone". The CLI uses 3 for both a
    /// malformed argument and an unknown id, and the two cannot be told
    /// apart from the status alone — but the app only ever passes back an
    /// id that `--history` handed it, so the malformed branch is
    /// unreachable from the UI while the pruned one is reached by simply
    /// leaving the window open long enough.
    static func show(id: String) async throws -> RunDetail {
        try await CapabilityStore.shared.requireSupport(for: .show)
        let (out, err, status) = try await execute(arguments: ["--show=\(id)"])
        if status == 3 { throw NetdiagError.runNotFound }
        if status != 0 {
            let detail = err.isEmpty ? out : err
            throw NetdiagError.scriptError(String(detail.prefix(400)))
        }
        guard let data = out.data(using: .utf8),
              var detail = try? JSONDecoder().decode(RunDetail.self, from: data) else {
            throw NetdiagError.badJSON(String(out.prefix(200)))
        }
        detail.rawJSON = out
        return detail
    }

    /// `netdiag --share=-`, fed the run's own JSON on stdin.
    ///
    /// stdin rather than a run id so the report on screen shares exactly
    /// as it is — including one that finished seconds ago and has not been
    /// looked up in the store yet. The redaction and every word of the
    /// wording are the CLI's; this returns its bytes untouched, per
    /// CLAUDE.md on where the app is allowed to have an opinion.
    static func share(rawJSON: String? = nil) async throws -> String {
        try await CapabilityStore.shared.requireSupport(for: .share)
        let args = rawJSON != nil ? ["--share=-"] : ["--share"]
        let (out, err, status) = try await execute(arguments: args, stdin: rawJSON)
        guard status == 0 else {
            throw NetdiagError.scriptError(
                String((err.isEmpty ? out : err).prefix(400)))
        }
        return out
    }

    /// Renders one stored run or piped JSON as redacted JSON.
    static func shareJSON(rawJSON: String? = nil) async throws -> String {
        try await CapabilityStore.shared.requireSupport(for: .share)
        let args = rawJSON != nil ? ["--share=-", "--json"] : ["--share", "--json"]
        let (out, err, status) = try await execute(arguments: args, stdin: rawJSON)
        guard status == 0 else {
            throw NetdiagError.scriptError(
                String((err.isEmpty ? out : err).prefix(400)))
        }
        return out
    }

    // MARK: - Process plumbing

    /// One child process, awaited. Returns (stdout, stderr, exit status).
    ///
    /// The child runs in its own process group (see `ChildProcess`), so a cancel reaches
    /// its grandchildren too.
    ///
    /// stdout and stderr are drained on background threads rather than read
    /// after `waitUntilExit`: netdiag can emit a few hundred KB of JSON,
    /// which is more than a pipe buffer holds, and reading afterwards
    /// deadlocks the moment it is.
    ///
    /// `stderrLines` reuses that same drain rather than adding a reader.
    /// Progress that arrived only after `waitUntilExit` would be a list of
    /// results for a run that had already finished — the moment progress
    /// stops being progress.
    ///
    /// Not `private`: `CapabilityStore` reuses this exact plumbing for its
    /// own `--capabilities` / `--progress --help` probes rather than
    /// hand-rolling a second `Process` wrapper. Still module-internal —
    /// nothing outside this target has a reason to spawn `netdiag` for
    /// itself.
    static func execute(
        arguments: [String],
        stdin: String? = nil,
        stderrLines: AsyncStream<String>.Continuation? = nil
    ) async throws -> (String, String, Int32) {
        // Every early throw below must end the progress stream first: its
        // consumer (`runScan`'s progress task) only stops when it finishes.
        guard let binary = BinaryLocator.resolve() else {
            stderrLines?.finish()
            throw NetdiagError.binaryNotFound
        }

        // A cancel that lands before the child exists must not be lost:
        // `onCancel` can fire at any moment, including before `spawn` has
        // produced a PID to signal, so the request is parked in `box` and
        // honoured the instant the child is attached.
        let box = CancelBox()
        if Task.isCancelled {
            stderrLines?.finish()
            throw CancellationError()
        }

        let collector = OutputCollector()
        let splitter = stderrLines.map { sink in
            LineSplitter { line in _ = sink.yield(line) }
        }

        let result: ChildProcess.Result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let child: ChildProcess
                do {
                    child = try ChildProcess(
                        path: binary,
                        arguments: arguments,
                        environment: BinaryLocator.environment(),
                        // The write happens off this thread *after* the
                        // process is running: a JSON body larger than the
                        // pipe buffer (64 KB on macOS) blocks the writer
                        // until the child drains it.
                        feedsStdin: stdin != nil,
                        onStdout: { collector.appendOut($0) },
                        onStderr: { chunk in
                            collector.appendErr(chunk)
                            splitter?.feed(chunk)
                        },
                        onExit: { status in
                            // The final `run done` event can sit in the last
                            // chunk, so flush before closing: a consumer
                            // that never sees it is one whose phase rows
                            // never stop spinning.
                            splitter?.flush()
                            stderrLines?.finish()
                            continuation.resume(returning: ChildProcess.Result(
                                stdout: collector.stdoutData,
                                stderr: collector.stderrData,
                                status: status))
                        })
                } catch {
                    stderrLines?.finish()
                    continuation.resume(throwing: NetdiagError.scriptError(
                        "couldn't start hopwatch (\(error))"))
                    return
                }
                // Checked immediately after the child exists: a cancel that
                // arrived first is applied now rather than lost.
                box.attach(child)
                if let stdin, let data = stdin.data(using: .utf8) { child.feed(data) }
            }
        } onCancel: {
            box.cancel()
        }

        // A cancelled run is reported as cancellation, never as the
        // signal-killed exit status it happened to produce.
        if box.wasCancelled { throw CancellationError() }
        return (String(decoding: result.stdout, as: UTF8.self),
                String(decoding: result.stderr, as: UTF8.self),
                result.status)
    }
}

/// Hands a cancel request to a child that may not exist yet.
private final class CancelBox: @unchecked Sendable {
    private let lock = NSLock()
    private var child: ChildProcess?
    private var cancelled = false

    func attach(_ child: ChildProcess) {
        lock.lock()
        self.child = child
        let pending = cancelled
        lock.unlock()
        if pending { child.cancel() }
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let child = self.child
        lock.unlock()
        child?.cancel()
    }

    var wasCancelled: Bool { lock.lock(); defer { lock.unlock() }; return cancelled }
}

/// Reassembles whole lines from arbitrary pipe chunks.
///
/// A read boundary lands wherever the kernel puts it, so `{"t":"phase"` and
/// `,"state":"done"}` routinely arrive as two callbacks. Handing each chunk
/// to a JSON decoder would drop both halves of every event unlucky enough
/// to straddle one.
private final class LineSplitter: @unchecked Sendable {
    private let lock = NSLock()
    private var buffer = Data()
    private let sink: @Sendable (String) -> Void

    init(sink: @escaping @Sendable (String) -> Void) { self.sink = sink }

    func feed(_ data: Data) {
        guard !data.isEmpty else { return }
        var lines: [String] = []
        lock.lock()
        buffer.append(data)
        while let index = buffer.firstIndex(of: UInt8(ascii: "\n")) {
            let line = buffer[buffer.startIndex..<index]
            buffer.removeSubrange(buffer.startIndex...index)
            if let text = String(data: line, encoding: .utf8) { lines.append(text) }
        }
        lock.unlock()
        for line in lines { sink(line) }
    }

    /// The last line of a stream has no trailing newline to end it.
    func flush() {
        lock.lock()
        let rest = buffer
        buffer = Data()
        lock.unlock()
        if let text = String(data: rest, encoding: .utf8), !text.isEmpty { sink(text) }
    }
}

/// A tiny lock-guarded buffer. `readabilityHandler` fires on an arbitrary
/// queue, so appending to a plain `Data` from it is a data race even in
/// Swift 5 mode — the kind that shows up as a truncated report once a week
/// rather than as a crash.
private final class OutputCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var out = Data()
    private var err = Data()

    func appendOut(_ d: Data) { lock.lock(); out.append(d); lock.unlock() }
    func appendErr(_ d: Data) { lock.lock(); err.append(d); lock.unlock() }

    var stdoutData: Data { lock.lock(); defer { lock.unlock() }; return out }
    var stderrData: Data { lock.lock(); defer { lock.unlock() }; return err }
}
