import Foundation
import Testing
@testable import HopwatchGUI

@Suite struct HighSeverityBugRegressionTests {

    // MARK: - Bug #2: Captive portal URL scheme validation

    @Test func validatedPortalURLAllowsOnlyHTTPAndHTTPS() {
        #expect(HopwatchCoordinator.validatedPortalURL(from: "http://portal.hotel.local/login") != nil)
        #expect(HopwatchCoordinator.validatedPortalURL(from: "https://wifi.example.com/auth?id=1") != nil)
        #expect(HopwatchCoordinator.validatedPortalURL(from: "HTTP://captive.example.net") != nil)

        #expect(HopwatchCoordinator.validatedPortalURL(from: "file:///Applications/Calculator.app") == nil)
        #expect(HopwatchCoordinator.validatedPortalURL(from: "smb://attacker.local/share") == nil)
        #expect(HopwatchCoordinator.validatedPortalURL(from: "javascript:alert(1)") == nil)
        #expect(HopwatchCoordinator.validatedPortalURL(from: "tel:123456") == nil)
        #expect(HopwatchCoordinator.validatedPortalURL(from: "http://") == nil)
        #expect(HopwatchCoordinator.validatedPortalURL(from: "") == nil)
        #expect(HopwatchCoordinator.validatedPortalURL(from: nil) == nil)
    }

    // MARK: - Bug #4: SupportSummaryFormatter PII / redaction defense in depth

    @Test func supportSummaryScrubsPathsSecondaryPublicIPsCaseMismatchedMACsAndEUI64() throws {
        let json = """
        {
          "network": {"id": "wifi:ssid=CafeNet", "label": "CafeNet"},
          "wifi": {"ssid": "CafeNet", "bssid": "aa:bb:cc:dd:ee:ff", "rssi": -60, "snr": 30, "channel": "36"},
          "interface": {"name": "en0", "ip": "192.168.1.50", "gateway_mac": "11:22:33:44:55:66"},
          "gateway": {"ip": "192.168.1.1", "loss_pct": 0.0, "rtt_avg_ms": 3.0},
          "public": {"ip": "203.0.113.10", "isp": "ExampleISP", "city": "Denver", "country": "United States"},
          "diagnosis": [
            {"severity": "warn", "rule": "ND-1", "summary": "Watcher at /Users/alice/Documents/hopwatch/bin/hopwatch is blocked."},
            {"severity": "info", "rule": "WAN-1b", "summary": "Load balancing seen across 203.0.113.10 and 198.51.100.77 via AA:BB:CC:DD:EE:FF and fe80::aabb:ccff:fedd:eeff (router fe80::1, 1.1.1.1)."}
          ]
        }
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(RunSnapshot.self, from: json)
        let summary = SupportSummaryFormatter.format(snapshot: snapshot, catalog: nil, networkIsOwned: false)

        for secret in ["alice", "198.51.100.77", "203.0.113.10", "AA:BB:CC:DD:EE:FF", "aa:bb:cc:dd:ee:ff", "fe80::aabb:ccff:fedd:eeff", "CafeNet", "Denver"] {
            #expect(!summary.contains(secret), "Support summary leaked: \(secret)")
        }
        // Safe non-identifying values stay intact
        #expect(summary.contains("192.168.1.1"))
        #expect(summary.contains("1.1.1.1"))
        #expect(summary.contains("fe80::1"))
        #expect(summary.contains("ExampleISP"))
    }

    // MARK: - Bug #7: different-network survives connection invalidation on gateway MAC swap

    @Test @MainActor func differentNetworkAlertFiresAcrossGatewayMACSwapUnderSameSSID() throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        var inGrace = false
        let engine = AlertEngine()
        engine.now = { now }
        engine.inNetworkGracePeriod = { inGrace }
        engine.liveSSID = { "HomeWiFi" }

        func makeSample(mac: String) throws -> MonitorSample {
            let json = """
            {
              "schema": 2,
              "ts": "2026-10-18T13:20:00Z",
              "network": {"id": "wifi:ssid=HomeWiFi,mac=\(mac)", "label": "HomeWiFi"},
              "link": {"up": true, "type": "wifi", "ssid": "HomeWiFi", "gateway": "192.168.1.1", "gateway_mac": "\(mac)"},
              "gateway": {"loss_pct": 0.0, "rtt_avg_ms": 2.0},
              "internet": {"loss_pct": 0.0, "rtt_avg_ms": 15.0},
              "status": {"severity": "ok", "rules": []}
            }
            """.data(using: .utf8)!
            return try JSONDecoder().decode(MonitorSample.self, from: json)
        }

        let s1 = try makeSample(mac: "aa:aa:aa:aa:aa:aa")
        engine.evaluate(sample: s1)
        #expect(engine.active["different-network"] == nil)

        // Gateway MAC swaps under the same SSID -> coordinator invalidates connection and opens grace period.
        let s2 = try makeSample(mac: "bb:bb:bb:bb:bb:bb")
        engine.invalidateConnection(preservingGatewayTransitionTo: s2)
        inGrace = true
        now.addTimeInterval(5)
        engine.evaluate(sample: s2)
        #expect(engine.active["different-network"] == nil, "Still inside network grace period")

        // Grace period lifts; dwell starts on next sample and fires after dwell passes.
        inGrace = false
        now.addTimeInterval(35)
        engine.evaluate(sample: s2)
        let dwell = AlertDefinition.byID("different-network")?.dwell ?? 30
        now.addTimeInterval(dwell + 5)
        engine.evaluate(sample: s2)
        #expect(engine.active["different-network"] != nil, "different-network alert must fire after gateway MAC swap under same SSID")
    }

    // MARK: - Bug #8: networkMatches does not tautologically accept unrelated scans

    @Test @MainActor func networkMatchesRejectsUnrelatedSSIDOrPublicGatewayScans() throws {
        let coordinator = HopwatchCoordinator()
        let snapJSON = """
        {
          "network": {"id": "wifi:ssid=OtherCafe", "label": "OtherCafe"},
          "wifi": {"ssid": "OtherCafe", "rssi": -55},
          "gateway": {"ip": "203.0.113.1", "loss_pct": 0.0, "rtt_avg_ms": 5.0},
          "diagnosis": []
        }
        """.data(using: .utf8)!
        let snapshot = try JSONDecoder().decode(RunSnapshot.self, from: snapJSON)

        #expect(!coordinator.networkMatches(
            scanNetwork: "mac:11:11:11:11:11:11",
            measured: "ssid:OtherCafe",
            snapshot: snapshot
        ))
        #expect(!coordinator.networkMatches(
            scanNetwork: "mac:11:11:11:11:11:11",
            measured: "gw:203.0.113.1",
            snapshot: snapshot
        ))
    }

    // MARK: - Bug #9: SuitabilityEngine.evaluateStreaming respects catalog impacts with speed test present

    @Test func streamingRespectsCatalogBrokenAndDegradedImpactsEvenWithFastSpeedTest() throws {
        let catalogJSON = """
        {"schema": 5, "rules": [
          {"id": "CP-1", "title": "Captive portal", "severity": "critical",
           "impacts": {"streaming": "broken", "browsing": "broken"}},
          {"id": "D1", "title": "Flaky DNS", "severity": "warn",
           "impacts": {"streaming": "degraded", "browsing": "degraded"}}
        ]}
        """.data(using: .utf8)!
        let catalog = try JSONDecoder().decode(RulesCatalog.self, from: catalogJSON)

        let speed = RunSnapshot.Speedtest(downMbps: 150.0, upMbps: 50.0)

        let brokenInputs = SuitabilityEngine.Inputs(
            speedTest: speed,
            catalog: catalog,
            firedRules: ["CP-1"],
            isLinkUp: true,
            effectiveLoss: 0
        )
        let brokenItem = SuitabilityEngine.evaluateStreaming(brokenInputs)
        #expect(brokenItem.verdict == .broken)
        #expect(brokenItem.status == "Buffering")

        let degradedInputs = SuitabilityEngine.Inputs(
            speedTest: speed,
            catalog: catalog,
            firedRules: ["D1"],
            isLinkUp: true,
            effectiveLoss: 0
        )
        let degradedItem = SuitabilityEngine.evaluateStreaming(degradedInputs)
        #expect(degradedItem.verdict == .degraded)
        #expect(degradedItem.status == "SD only")
    }

    // MARK: - Bug #10: PlainEnglishTranslator N1c is not a captive portal

    @Test func n1cTranslationDescribesNoRouteNotCaptivePortal() {
        let exp = PlainEnglishTranslator.translate(ruleId: "N1c")
        #expect(!exp.explanation.lowercased().contains("splash page"))
        #expect(!exp.explanation.lowercased().contains("signing in through a browser"))
        #expect(exp.explanation.lowercased().contains("router") || exp.explanation.lowercased().contains("route"))
    }

    // MARK: - Bug #11: AvailabilityEngine excludes ND-1, uses longest single outage, avoids false 24h claim

    @Test func availabilityExcludesND1ReportsSingleLongestOutageAndAvoidsFalse24hClaim() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)

        // ND-1 (watcher stopped) must not count as a hard network outage
        let nd1Events = [
            NetworkEvent(date: now.addingTimeInterval(-300), kind: "rule-fired", summary: "Watcher stopped", ruleID: "ND-1", network: "mac:aa:aa:aa:aa:aa:aa"),
            NetworkEvent(date: now.addingTimeInterval(-200), kind: "rule-cleared", summary: "Resolved", ruleID: "ND-1", network: "mac:aa:aa:aa:aa:aa:aa"),
        ]
        let nd1Result = AvailabilityEngine.evaluate(networkEvents: nd1Events, now: now)
        #expect(nd1Result.outages == 0)
        #expect(nd1Result.downtimeSeconds == 0)

        // Five separate 10s P1 drops today -> total 50s, longest single outage 10s (not 50s)
        var drops: [NetworkEvent] = []
        for i in 0..<5 {
            let start = now.addingTimeInterval(Double(-600 + i * 60))
            drops.append(NetworkEvent(date: start, kind: "rule-fired", summary: "Internet outage", ruleID: "P1", network: "mac:aa:aa:aa:aa:aa:aa"))
            drops.append(NetworkEvent(date: start.addingTimeInterval(10), kind: "rule-cleared", summary: "Resolved", ruleID: "P1", network: "mac:aa:aa:aa:aa:aa:aa"))
        }
        let dropsResult = AvailabilityEngine.evaluate(networkEvents: drops, now: now)
        #expect(dropsResult.outages == 5)
        #expect(dropsResult.downtimeSeconds == 50)
        #expect(dropsResult.longestOutageSeconds == 10)

        // Unpaired P1 from before the current connection session does not inflate ongoing downtime
        let staleUnpaired = [
            NetworkEvent(date: now.addingTimeInterval(-28_800), kind: "rule-fired", summary: "Internet outage", ruleID: "P1", network: "mac:aa:aa:aa:aa:aa:aa"),
        ]
        let staleResult = AvailabilityEngine.evaluate(
            networkEvents: staleUnpaired,
            networkConnectedAt: now.addingTimeInterval(-600),
            now: now
        )
        #expect(staleResult.downtimeSeconds == 0)

        // Fresh launch with 40s of heartbeat and no networkConnectedAt must not claim 24h continuous monitoring
        let freshLaunch = AvailabilityEngine.evaluate(
            networkEvents: [],
            heartbeatMisses: 0,
            heartbeatTotal: 40,
            networkConnectedAt: nil,
            now: now
        )
        #expect(freshLaunch.observationSummary != "Last 24 hours · Continuously monitored")
    }

    // MARK: - Bug #12: PowerSourceHelper.evaluateLowBattery honors Low Power Mode on battery

    @Test func lowBatteryHonorsLowPowerModeOnBattery() {
        #expect(PowerSourceHelper.evaluateLowBattery(onBattery: true, percentage: 85, lowPowerMode: true) == true)
        #expect(PowerSourceHelper.evaluateLowBattery(onBattery: true, percentage: 85, lowPowerMode: false) == false)
        #expect(PowerSourceHelper.evaluateLowBattery(onBattery: true, percentage: 15, lowPowerMode: false) == true)
        #expect(PowerSourceHelper.evaluateLowBattery(onBattery: false, percentage: 10, lowPowerMode: true) == false)
    }

    // MARK: - Bug #13: UpdateChecker version-checks preloaded bundles and invalidates on skip

    @Test @MainActor func updateCheckerRejectsPreloadedBundleForDifferentVersionAndClearsOnSkip() {
        let checker = UpdateChecker()
        #expect(!checker.canUsePreloadedBundle(for: "1.25.0"))

        checker.isPreloaded = true
        #expect(!checker.canUsePreloadedBundle(for: "1.25.0"))

        checker.skipVersion("1.25.0")
        #expect(checker.isPreloaded == false)
        #expect(checker.preloadedVersion == nil)
    }
}
