import Foundation
import Testing
@testable import HopwatchGUI

@Suite struct LowSeverityBugRegressionTests {

    // MARK: - FastISO8601 calendar validation

    @Test func fastISO8601RejectsOutOfRangeCalendarFields() {
        #expect(FastISO8601.parse("2026-13-45T99:99:99Z") == nil)
        #expect(FastISO8601.parse("2026-00-10T12:00:00Z") == nil)
        #expect(FastISO8601.parse("2026-02-29T12:00:00Z") == nil) // 2026 is not a leap year
        #expect(FastISO8601.parse("2026-04-31T12:00:00Z") == nil)
        #expect(FastISO8601.parse("2026-06-15T24:00:00Z") == nil)
        #expect(FastISO8601.parse("2026-06-15T12:60:00Z") == nil)
        #expect(FastISO8601.parse("2026-06-15T12:00:61Z") == nil)
        // Valid dates including leap day still parse cleanly
        #expect(FastISO8601.parse("2024-02-29T12:34:56Z") != nil)
        #expect(FastISO8601.parse("2026-10-18T13:20:00.500Z") != nil)
    }

    // MARK: - SuitabilityEngine gaming TCP-1 filtering & gateway jitter formatting

    @Test func gamingDoesNotTreatGatewayOnlyFilterAsInternetPingFiltered() throws {
        let sampleJSON = """
        {
          "schema": 2,
          "ts": "2026-10-18T13:20:00Z",
          "link": {"up": true, "type": "wifi", "ssid": "Office", "gateway": "192.168.1.1"},
          "gateway": {"loss_pct": 100.0},
          "internet": {"loss_pct": 0.0},
          "status": {"severity": "ok", "rules": ["TCP-1"]}
        }
        """.data(using: .utf8)!
        let sample = try JSONDecoder().decode(MonitorSample.self, from: sampleJSON)
        let filtering = EffectiveLoss.Filtering(gatewayLeg: true, internetLeg: false)
        let item = SuitabilityEngine.evaluateGaming(.init(
            monitorSample: sample,
            speedTest: nil,
            savedSuitability: nil,
            catalog: nil,
            firedRules: ["TCP-1"],
            isLinkUp: true,
            isDoubleNat: false,
            mtu: 1500,
            vpnActive: false,
            vpnName: nil,
            currentJitter: nil,
            effectiveLoss: 0.0,
            lossFiltering: filtering
        ))
        // Gateway-only filtering with no internet RTT must stay awaiting, not claim "TCP 443 ok" / "Unmeasured"
        #expect(item.metric != "TCP 443 ok")
        #expect(item.status != "Unmeasured")
    }

    @Test func degradedExperienceFormatsGatewayJitterWhenLabelingWiFiJitter() throws {
        let sampleJSON = """
        {
          "schema": 2,
          "ts": "2026-10-18T13:20:00Z",
          "link": {"up": true, "type": "wifi", "ssid": "Home", "gateway": "192.168.1.1"},
          "gateway": {"loss_pct": 1.0, "rtt_avg_ms": 12.0, "rtt_jitter_ms": 48.0},
          "internet": {"loss_pct": 10.0, "rtt_avg_ms": 25.0, "rtt_jitter_ms": 7.0},
          "status": {"severity": "warn", "rules": []}
        }
        """.data(using: .utf8)!
        let sample = try JSONDecoder().decode(MonitorSample.self, from: sampleJSON)
        let items = SuitabilityEngine.evaluateAll(.init(
            monitorSample: sample,
            speedTest: nil,
            savedSuitability: nil,
            catalog: nil,
            firedRules: [],
            isLinkUp: true,
            isDoubleNat: false,
            mtu: 1500,
            vpnActive: false,
            vpnName: nil,
            currentJitter: 7.0,
            effectiveLoss: 10.0,
            lossFiltering: EffectiveLoss.Filtering(gatewayLeg: false, internetLeg: false)
        ))
        let degraded = SuitabilityEngine.synthesizeDegradedExperience(
            items: items,
            monitorSample: sample,
            currentJitter: 7.0,
            effectiveLoss: 10.0,
            lossFiltering: EffectiveLoss.Filtering(gatewayLeg: false, internetLeg: false)
        )
        #expect(degraded != nil)
        #expect(degraded?.subtitle.contains("48ms Wi-Fi jitter") == true)
    }

    // MARK: - HistoryStore observable setOwned & order-independent merge

    @Test @MainActor func historyStoreSetOwnedRemovesCanonicalKeyAndUpdatesObservableState() {
        let store = HistoryStore()
        let rawKey = "wifi:ssid=TestNet,mac=aa:bb:cc:dd:ee:01"
        let canonical = "mac:aa:bb:cc:dd:ee:01"
        let previous = Defaults.networkOwned
        defer { Defaults.networkOwned = previous }

        store.setOwned(true, for: canonical)
        #expect(store.ownedNetworks.contains(canonical))
        #expect(store.isOwned(networkID: rawKey))

        // Clearing via raw key must also remove the canonical key stored under mac:.
        store.setOwned(false, for: rawKey)
        #expect(!store.ownedNetworks.contains(canonical))
        #expect(!store.isOwned(networkID: rawKey))
        #expect(!store.isOwned(networkID: canonical))
    }

    @Test @MainActor func historyStoreMergedNetworksPrefersCanonicalDestinationRegardlessOfOrder() throws {
        let json = """
        {
          "schema": 1,
          "counts": {"runs": 5},
          "networks": [
            {"id": "gw:192.168.1.1", "label": "Generic Router", "run_count": 2, "gateways": ["192.168.1.1"]},
            {"id": "mac:aa:bb:cc:dd:ee:02", "label": "Home Fiber", "run_count": 3, "gateways": ["192.168.1.1"]}
          ]
        }
        """.data(using: .utf8)!
        let doc = try JSONDecoder().decode(HistoryDocument.self, from: json)
        let store = HistoryStore()
        let prevMerges = Defaults.networkMerges
        defer { Defaults.networkMerges = prevMerges }

        store.adoptDocumentForTesting(doc)
        store.merge("gw:192.168.1.1", into: "mac:aa:bb:cc:dd:ee:02")

        let merged = store.mergedNetworks
        #expect(merged.count == 1)
        #expect(merged[0].id == "mac:aa:bb:cc:dd:ee:02")
        #expect(merged[0].label == "Home Fiber")
        #expect(merged[0].runCount == 5)
        #expect(merged[0].bridgedFrom.contains("gw:192.168.1.1"))
        #expect(!merged[0].bridgedFrom.contains("mac:aa:bb:cc:dd:ee:02"))
    }

    // MARK: - EventStore custom directory isolation

    @Test @MainActor func eventStoreWithExplicitDirectoryDoesNotMigrateHostEvents() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hopwatch-eventstore-isolation-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let store = EventStore(directory: tmpDir)
        #expect(store.events.isEmpty)
    }

    // MARK: - UpdateChecker findApp subdirectory search & GitHubAsset archive filter

    @Test @MainActor func updateCheckerFindAppSearchesImmediateSubdirectoriesAndRejectsTarGz() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("hopwatch-findapp-\(UUID().uuidString)", isDirectory: true)
        let nested = tmpDir.appendingPathComponent("Hopwatch-1.0/Hopwatch.app", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let checker = UpdateChecker()
        #expect(checker.findApp(in: tmpDir) == nested.path)

        let tarAsset = GitHubAsset(
            id: 1,
            name: "Hopwatch-1.0.tar.gz",
            browserDownloadUrl: URL(string: "https://example.com/Hopwatch-1.0.tar.gz")!
        )
        let zipAsset = GitHubAsset(
            id: 2,
            name: "Hopwatch-1.0.zip",
            browserDownloadUrl: URL(string: "https://example.com/Hopwatch-1.0.zip")!
        )
        #expect(!tarAsset.isInstallableArchive)
        #expect(zipAsset.isInstallableArchive)
    }
}
