import Foundation
import os

/// Holds `netdiag --rules-catalog` in memory once it's been fetched, and
/// answers the question every `RuleChip` and every category-driven report
/// row asks: "does this rule id have plain-language prose?"
///
/// ── `@MainActor @Observable`, not an `actor` ────────────────────────────
/// `CapabilityStore` is the other CLI-handshake cache in this app and it's
/// an `actor` — but its callers are non-view service code (`NetdiagRunner`,
/// `MonitorStream`) making gating decisions off whatever thread happens to
/// be running, so isolating its state from the main actor is the whole
/// point. This store's callers are the opposite: `RuleChip` and every
/// `RunReportView` row read `catalog` straight out of a view body, on
/// every render, already on `@MainActor`. Making this an `actor` too would
/// force each of those into its own `.task { await … }` just to read a
/// value that — once loaded — never needs isolating from anything but
/// itself; `SettingsView`'s `@State private var capabilities` (see that
/// file's header) is exactly the workaround that would multiply across
/// every call site here. `@Observable` on `@MainActor` is what
/// `HistoryStore`, `RunDetailStore` and `AlertEngine` already use for the
/// same reason: a store views read synchronously and that updates them
/// reactively when the async fetch behind it finishes.
///
/// ── Two-tier fetch, cheapest first ──────────────────────────────────────
/// 1. A file this exact CLI version already wrote to Application Support
///    (`rules-catalog-<version>.json`) — no process spawn, so a warm
///    launch never blocks a chip's first paint on running the CLI again.
/// 2. `netdiag --rules-catalog` itself, on a cold launch or after the
///    resolved CLI's version has changed, persisted back to that same
///    file for next time.
///
/// Gated on `CapabilityStore.Feature.rulesCatalog` (T8) and on the
/// handshake actually naming a version — an old CLI, or one whose
/// `--capabilities` couldn't be read, degrades to `catalog == nil` and
/// every consumer's documented fallback. Never a thrown `cliTooOld`: the
/// plain-language layer is additive per CLAUDE.md, not something a run
/// needs to proceed.
@MainActor
@Observable
final class RulesCatalogStore {

    private(set) var catalog: RulesCatalog?
    private(set) var isLoading = false

    /// The CLI version `catalog` was fetched for — `nil` until the first
    /// successful fetch. Compared against the handshake's current version
    /// on every `refresh()` so a CLI upgraded (or an override pointed
    /// somewhere else) in place is noticed instead of the stale in-memory
    /// catalog being trusted forever.
    private var loadedForVersion: String?
    private var refreshTask: Task<Void, Never>?

    private let log = Logger(subsystem: "com.godigi.hopwatch", category: "rulescatalog")

    /// Cheap to call from every consumer's `.task` / `.onAppear` — a no-op
    /// once a fetch for the current version is in flight or already done.
    /// The version comparison itself still happens inside `refresh()`, not
    /// here, so calling this again later (a new `RuleChip` appearing after
    /// the first one already resolved) stays a no-op right up until the
    /// resolved CLI's version actually changes.
    func ensureLoaded() {
        guard refreshTask == nil else { return }
        Task { [weak self] in
            await self?.refresh()
        }
    }

    /// Re-probes the handshake and, if the version it reports differs from
    /// `loadedForVersion` (or nothing has loaded yet), fetches that
    /// version's catalog. Safe to call repeatedly: `CapabilityStore` itself
    /// only re-probes when the resolved binary path changed, and concurrent
    /// callers coalesce onto the single in-flight `refreshTask`.
    func refresh() async {
        if let existing = refreshTask {
            await existing.value
            return
        }
        let task = Task<Void, Never> { [weak self] in
            await self?.performRefresh()
        }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func performRefresh() async {
        guard await CapabilityStore.shared.supports(.rulesCatalog) else {
            catalog = nil
            loadedForVersion = nil
            return
        }
        guard case .modern(let caps) = await CapabilityStore.shared.current(),
              let version = caps.version, !version.isEmpty else {
            catalog = nil
            loadedForVersion = nil
            return
        }
        guard version != loadedForVersion || catalog == nil else { return }

        isLoading = true
        defer { isLoading = false }

        if let cached = Self.readFromDisk(version: version) {
            catalog = cached
            loadedForVersion = version
            log.debug("rules catalog v\(version, privacy: .public) loaded from disk cache")
            Self.pruneStaleCaches(keeping: version)
            return
        }

        guard let (out, _, status) = try? await NetdiagRunner.execute(
            arguments: ["--rules-catalog"]), status == 0,
            let data = out.data(using: .utf8),
            let decoded = try? JSONDecoder().decode(RulesCatalog.self, from: data) else {
            log.error("rules catalog probe failed or didn't decode for v\(version, privacy: .public)")
            return
        }
        catalog = decoded
        loadedForVersion = version
        Self.persist(rawJSON: out, version: version)
        Self.pruneStaleCaches(keeping: version)
        log.debug("rules catalog v\(version, privacy: .public) fetched from the CLI and cached")
    }

    // MARK: - Disk cache
    //
    // ~/Library/Application Support/<bundle id>/rules-catalog-<version>.json
    // — one file per CLI version, so a different version never collides
    // with this one's cache. Once the current version's file is on disk,
    // `CacheFilePruner` removes every other version's file (of both this
    // kind and SignalScaleStore's); a downgrade just re-fetches once.

    private static var cacheDirectory: URL? {
        guard let base = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask).first else { return nil }
        let dir = base.appendingPathComponent(
            Bundle.main.bundleIdentifier ?? "com.godigi.hopwatch", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Drops every other version's cache files, of both kinds, once the
    /// current version's own file is known to be on disk (just read or just
    /// written). Only ever touches this app's Application Support directory.
    private static func pruneStaleCaches(keeping version: String) {
        guard let dir = cacheDirectory else { return }
        CacheFilePruner.prune(in: dir, keeping: version)
    }

    private static func cacheFileURL(version: String) -> URL? {
        // Version strings come from the CLI's own `--capabilities`
        // (`major.minor.patch`), never user input, so no sanitizing beyond
        // what a semver string already satisfies as a filename.
        cacheDirectory?.appendingPathComponent("rules-catalog-\(version).json")
    }

    private static func readFromDisk(version: String) -> RulesCatalog? {
        guard let url = cacheFileURL(version: version),
              let data = try? Data(contentsOf: url) else { return nil }
        if let exeURL = Bundle.main.executableURL,
           let exeDate = (try? FileManager.default.attributesOfItem(atPath: exeURL.path))?[.modificationDate] as? Date,
           let cacheDate = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
           cacheDate < exeDate {
            return nil
        }
        return try? JSONDecoder().decode(RulesCatalog.self, from: data)
    }

    /// Written atomically and verbatim — the exact bytes `--rules-catalog`
    /// printed, not a re-encode of the decoded model, for the same reason
    /// `RunResult.rawJSON` keeps the CLI's own bytes: a future field this
    /// build doesn't parse yet still round-trips through the cache once a
    /// newer build reads the same file.
    private static func persist(rawJSON: String, version: String) {
        guard let url = cacheFileURL(version: version),
              let data = rawJSON.data(using: .utf8) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
