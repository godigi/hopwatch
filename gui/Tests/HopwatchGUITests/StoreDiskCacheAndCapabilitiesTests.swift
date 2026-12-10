import Foundation
import Testing
@testable import HopwatchGUI

@Suite struct StoreDiskCacheAndCapabilitiesTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("HopwatchStoreTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func capabilityProbeDistinguishesMissingBash5FromLegacyCLI() {
        let bash5 = CapabilityStore.classifyCapabilitiesResult(
            stdout: "",
            stderr: "hopwatch: requires bash 5+. Install with: brew install bash\n",
            status: 3
        )
        if case .missingBash5 = bash5 {
            // Expected
        } else {
            Issue.record("Expected .missingBash5, got \(String(describing: bash5))")
        }

        let legacy = CapabilityStore.classifyCapabilitiesResult(
            stdout: "",
            stderr: "hopwatch: unknown flag --capabilities\n",
            status: 3
        )
        #expect(legacy == nil, "Unknown flag exit 3 should fall back to legacy --progress probe")
    }

    @Test func bash5ErrorMessageGuidesBrewInstall() {
        let msg = HopwatchError.bash5Required.localizedDescription
        #expect(msg.contains("Bash 5"))
        #expect(msg.contains("brew install bash"))
    }

    @Test func historyAndRunDetailDiskCacheRespectStoreFingerprint() throws {
        let dir = try makeTempDir()
        let logDir = try makeTempDir()
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: logDir)
        }

        let liveFile = logDir.appendingPathComponent("baseline.jsonl")
        try Data("{\"id\":\"run-1\"}\n".utf8).write(to: liveFile)

        let fp1 = StoreDiskCache.currentFingerprint(
            logDirectory: logDir,
            cliVersion: "1.23.1",
            binaryPath: "/Applications/Hopwatch.app/Contents/Resources/cli/bin/hopwatch"
        )
        let unwrapped1 = try #require(fp1)

        let historyBytes = Data("{\"schema\":2}".utf8)
        StoreDiskCache.writeHistory(historyBytes, fingerprint: unwrapped1, in: dir)
        #expect(StoreDiskCache.readHistory(in: dir, expectedFingerprint: unwrapped1) == historyBytes)

        let detailJSON = "{\"schema\":1,\"id\":\"run-1\"}"
        StoreDiskCache.writeRunDetail(detailJSON, id: "run-1", fingerprint: unwrapped1, in: dir)
        #expect(StoreDiskCache.readRunDetail(id: "run-1", in: dir, expectedFingerprint: unwrapped1) == detailJSON)

        // Appending a new record to baseline.jsonl changes size and invalidates both caches.
        try Data("{\"id\":\"run-1\"}\n{\"id\":\"run-2\"}\n".utf8).write(to: liveFile)
        let fp2 = try #require(StoreDiskCache.currentFingerprint(
            logDirectory: logDir,
            cliVersion: "1.23.1",
            binaryPath: "/Applications/Hopwatch.app/Contents/Resources/cli/bin/hopwatch"
        ))
        #expect(fp2 != unwrapped1)
        #expect(StoreDiskCache.readHistory(in: dir, expectedFingerprint: fp2) == nil)
        #expect(StoreDiskCache.readRunDetail(id: "run-1", in: dir, expectedFingerprint: fp2) == nil)
    }

    @Test func logDirectoryResolutionPrefersHopwatchOverLegacyNetDiag() throws {
        let home = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: home) }

        let legacy = home.appendingPathComponent("net-diag", isDirectory: true)
        try FileManager.default.createDirectory(at: legacy, withIntermediateDirectories: true)
        #expect(
            StoreDiskCache.resolveLogDirectory(environment: [:], homeDirectory: home.path).lastPathComponent
                == "net-diag"
        )

        let modern = home.appendingPathComponent("hopwatch", isDirectory: true)
        try FileManager.default.createDirectory(at: modern, withIntermediateDirectories: true)
        #expect(
            StoreDiskCache.resolveLogDirectory(environment: [:], homeDirectory: home.path).lastPathComponent
                == "hopwatch"
        )

        let overrideDir = home.appendingPathComponent("custom-dir", isDirectory: true)
        #expect(
            StoreDiskCache.resolveLogDirectory(
                environment: ["HOPWATCH_LOG_DIR": overrideDir.path],
                homeDirectory: home.path
            ).path == overrideDir.path
        )
    }

    @Test func diagnosticThresholdsSyncFromCapabilitiesAndMatchBundledCLI() throws {
        // Test apply()/reset() on an isolated instance so parallel tests reading
        // `DiagnosticThresholds.shared` are never racing on mutated global state.
        let isolated = DiagnosticThresholds()

        let customJSON = """
        {
          "schema": 1,
          "version": "1.25.0",
          "features": ["capabilities", "monitor"],
          "thresholds": {
            "loss_warn_pct": 12.0,
            "loss_crit_pct": 25.0,
            "jitter_warn_ms": 40.0,
            "mtu_standard": 1380,
            "snr_low_db": 18,
            "wifi_rssi_weak_dbm": -78,
            "wifi_tx_collapse_mbps": 48,
            "bufferbloat_b_ms": 35,
            "bufferbloat_c_ms": 75
          }
        }
        """.data(using: .utf8)!

        let caps = try JSONDecoder().decode(CLICapabilities.self, from: customJSON)
        isolated.apply(caps.thresholds)

        #expect(isolated.lossWarnPct == 12.0)
        #expect(isolated.lossCritPct == 25.0)
        #expect(isolated.jitterWarnMs == 40.0)
        #expect(isolated.mtuStandard == 1380)
        #expect(isolated.snrLowDb == 18)
        #expect(isolated.wifiRssiWeakDbm == -78)
        #expect(isolated.wifiTxCollapseMbps == 48)
        #expect(isolated.bufferbloatBMs == 35)
        #expect(isolated.bufferbloatCMs == 75)

        isolated.reset()
        #expect(isolated.lossWarnPct == 10.0)
        #expect(isolated.wifiRssiWeakDbm == -75)

        // Parity against repo lib/thresholds.sh (always runs, even on stock macOS CI
        // runners that don't install Homebrew Bash 5 for the GUI job).
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let thresholdsFile = repoRoot.appendingPathComponent("lib/thresholds.sh")
        if let content = try? String(contentsOf: thresholdsFile, encoding: .utf8) {
            func parseThreshold(_ name: String) -> String? {
                for line in content.split(whereSeparator: \.isNewline) {
                    let trimmed = line.trimmingCharacters(in: .whitespaces)
                    if trimmed.hasPrefix("\(name)=") {
                        var raw = String(trimmed.dropFirst(name.count + 1))
                        if let hash = raw.firstIndex(of: "#") { raw = String(raw[..<hash]) }
                        return raw.trimmingCharacters(in: .whitespacesAndNewlines)
                            .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                    }
                }
                return nil
            }
            #expect(parseThreshold("LOSS_WARN_PCT").flatMap(Double.init) == SuitabilityEngine.Cutoff.lossWarnPct)
            #expect(parseThreshold("LOSS_CRIT_PCT").flatMap(Double.init) == SuitabilityEngine.Cutoff.lossCritPct)
            #expect(parseThreshold("THRESH_LATENCY_JITTER_WARN_MS").flatMap(Double.init) == SuitabilityEngine.Cutoff.jitterWarnMs)
            #expect(parseThreshold("THRESH_MTU_STANDARD").flatMap(Int.init) == SuitabilityEngine.Cutoff.mtuStandard)
            #expect(parseThreshold("THRESH_WIFI_SNR_LOW_DB").flatMap(Int.init) == SuitabilityEngine.Cutoff.snrLowDb)
            #expect(parseThreshold("THRESH_WIFI_RSSI_WEAK_DBM").flatMap(Int.init) == HopAttributionResolver.weakWifiSignalDBm)
        }

        // End-to-end parity against bin/hopwatch --capabilities whenever Bash 5+ is present
        let cli = repoRoot.appendingPathComponent("bin/hopwatch")
        if FileManager.default.isExecutableFile(atPath: cli.path) {
            let proc = Process()
            proc.executableURL = cli
            proc.arguments = ["--capabilities"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            // Exit 3 means Bash 5+ isn't installed on this CI runner; otherwise require clean JSON parity.
            if proc.terminationStatus != 3 {
                #expect(proc.terminationStatus == 0)
                let liveCaps = try JSONDecoder().decode(CLICapabilities.self, from: data)
                let t = try #require(liveCaps.thresholds)
                #expect(t.lossWarnPct == SuitabilityEngine.Cutoff.lossWarnPct)
                #expect(t.lossCritPct == SuitabilityEngine.Cutoff.lossCritPct)
                #expect(t.jitterWarnMs == SuitabilityEngine.Cutoff.jitterWarnMs)
                #expect(t.mtuStandard == SuitabilityEngine.Cutoff.mtuStandard)
                #expect(t.snrLowDb == SuitabilityEngine.Cutoff.snrLowDb)
                #expect(t.wifiRssiWeakDbm == HopAttributionResolver.weakWifiSignalDBm)
            }
        }
    }
}
