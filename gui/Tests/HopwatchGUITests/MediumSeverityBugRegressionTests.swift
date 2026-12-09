import Foundation
import Testing
@testable import HopwatchGUI

@Suite struct MediumSeverityBugRegressionTests {

    // MARK: - HistoryDocument lenient decoding

    @Test func historyDocumentDecodesLenientlyWithMissingOrNullFields() throws {
        let minimalJSON = """
        {
          "schema": null,
          "counts": {"runs": null, "unparseable_dropped": "bad"},
          "metrics": [{"key": "gateway_rtt_ms", "samples": null}],
          "networks": [{"id": "mac:aa:bb:cc:dd:ee:ff", "label": "Home", "synthesized": null, "bridged_from": null}]
        }
        """.data(using: .utf8)!
        let doc = try JSONDecoder().decode(HistoryDocument.self, from: minimalJSON)
        #expect(doc.schema == 1)
        #expect(doc.counts.runs == 0)
        #expect(doc.counts.unparseableDropped == 0)
        #expect(doc.networks.count == 1)
        #expect(doc.networks[0].id == "mac:aa:bb:cc:dd:ee:ff")
        #expect(doc.networks[0].bridgedFrom.isEmpty)
        #expect(doc.networks[0].synthesized == false)
    }

    // MARK: - PingHeartbeat pause ref-counting & filtered pause

    @Test @MainActor func pingHeartbeatReferenceCountsPauseHoldersAndRespectsFilteredPause() {
        let hb = PingHeartbeat()
        hb.start()

        hb.pause(reason: "scan")
        hb.pause(reason: "sleep")
        #expect(hb.isPaused)

        // Resuming only one holder must keep heartbeat paused.
        hb.resume(reason: "scan")
        #expect(hb.isPaused)

        hb.resume(reason: "sleep")
        #expect(!hb.isPaused)

        // Pausing while filtered must stay paused after filtering clears.
        hb.setFiltered(true)
        hb.pause(reason: "low-battery")
        hb.setFiltered(false)
        #expect(hb.isPaused)
        hb.resume(reason: "low-battery")
        #expect(!hb.isPaused)
    }

    // MARK: - AlertEngine pause cleanup & canonical network keys

    @Test @MainActor func alertEngineClearsLiveAlertsOnPauseAndCanonicalizesFiredKeys() throws {
        var now = Date(timeIntervalSince1970: 1_700_000_000)
        let engine = AlertEngine()
        engine.now = { now }

        let sampleJSON = """
        {
          "schema": 2,
          "ts": "2026-10-18T13:20:00Z",
          "network": {"id": "wifi:ssid=Cafe,mac=aa:bb:cc:dd:ee:ff", "label": "Cafe"},
          "link": {"up": true, "type": "wifi", "ssid": "Cafe", "gateway": "192.168.1.1", "gateway_mac": "aa:bb:cc:dd:ee:ff"},
          "public": {"captive_portal": true},
          "status": {"severity": "critical", "rules": ["CP-1"]}
        }
        """.data(using: .utf8)!
        let sample = try JSONDecoder().decode(MonitorSample.self, from: sampleJSON)

        engine.evaluate(sample: sample)
        let dwell = AlertDefinition.byID("captive-portal")?.dwell ?? 0
        now.addTimeInterval(dwell + 5)
        engine.evaluate(sample: sample)
        #expect(engine.active["captive-portal"] != nil)

        // Pausing monitoring must immediately clear live alerts even with no further samples.
        engine.monitoringPaused = true
        #expect(engine.active["captive-portal"] == nil)

        // Canonical key match: notifying networkChanged with canonical mac: must not clear Cafe's oncePerNetwork memory.
        engine.monitoringPaused = false
        engine.networkChanged(to: "mac:aa:bb:cc:dd:ee:ff")
        now.addTimeInterval(5)
        engine.evaluate(sample: sample)
        // Because captive-portal is oncePerNetwork and already fired on mac:aa:bb:cc:dd:ee:ff, it stays suppressed.
        #expect(engine.active["captive-portal"] == nil)
    }

    // MARK: - SupportSummaryFormatter strong Wi-Fi not labeled Weak

    @Test func supportSummaryDoesNotLabelStrongWiFiAsWeakUnderW6OrAWDL() throws {
        let json = """
        {
          "schema": 2,
          "ts": "2026-10-18T14:00:00Z",
          "link": {"up": true, "type": "wifi", "ssid": "Home5G", "gateway": "192.168.1.1"},
          "wifi": {"rssi": -45, "snr": 40, "channel": "6"},
          "gateway": {"loss_pct": 0.0, "rtt_avg_ms": 2.0},
          "internet": {"loss_pct": 0.0, "rtt_avg_ms": 15.0},
          "status": {"severity": "warn", "rules": ["W6"]}
        }
        """.data(using: .utf8)!
        let sample = try JSONDecoder().decode(MonitorSample.self, from: json)
        let summary = SupportSummaryFormatter.format(sample: sample, alert: nil, catalog: nil, networkIsOwned: true)
        #expect(!summary.contains("Weak (-45 dBm"))
        #expect(!summary.contains("below the -75 dBm threshold"))
    }

    // MARK: - HopAttributionResolver uses effectiveGatewayLoss under TCP-1

    @Test func hopAttributionRespectsTCP1FilteringForBR1RoamW6AndISPLoss() {
        let br1 = HopAttributionResolver.resolve(
            rules: ["TCP-1", "BR-1"],
            isWifi: true,
            wifiRSSI: -55,
            gatewayLoss: 100.0,
            inetLoss: 0.0
        )
        #expect(br1.culprit == .mac)
        #expect(br1.headline == "Browser Needs Relaunch")

        let roamed = HopAttributionResolver.resolve(
            rules: ["TCP-1"],
            isWifi: true,
            wifiRSSI: -55,
            gatewayLoss: 100.0,
            inetLoss: 0.0,
            recentRoamed: true
        )
        #expect(roamed.headline == "Switched Wi-Fi Access Point")

        let w6 = HopAttributionResolver.resolve(
            rules: ["TCP-1", "W6"],
            isWifi: true,
            wifiRSSI: -55,
            gatewayLoss: 100.0,
            inetLoss: 0.0
        )
        #expect(w6.badgeTitle == "Advisory: 2.4 GHz Band")

        let ispLoss = HopAttributionResolver.resolve(
            rules: ["TCP-1"],
            isWifi: true,
            wifiRSSI: -55,
            gatewayLoss: 100.0,
            inetLoss: 5.0
        )
        #expect(ispLoss.ispHealth == .warning)
    }

    // MARK: - EffectiveLoss.effectiveLastProbeLoss does not leak filtered gateway loss

    @Test func effectiveLastProbeLossReturnsNilWhenOnlyFilteredGatewayPresent() throws {
        let json = """
        {
          "schema": 2,
          "ts": "2026-10-18T14:00:00Z",
          "link": {"up": true, "type": "wifi", "gateway": "192.168.1.1"},
          "gateway": {"loss_pct": 100.0, "last_probe_loss_pct": 100.0},
          "internet": {"loss_pct": 100.0, "last_probe_loss_pct": 100.0},
          "status": {"severity": "ok", "rules": ["TCP-1", "ICMP-1"], "icmp_filtered": true}
        }
        """.data(using: .utf8)!
        let sample = try JSONDecoder().decode(MonitorSample.self, from: json)
        let filtering = EffectiveLoss.filtering(sample: sample)
        let lastProbe = EffectiveLoss.effectiveLastProbeLoss(sample: sample, filtering: filtering, hasRecentRoam: false)
        #expect(lastProbe == nil)
    }

    // MARK: - MonitorSeries.movingJitter never diffs internet RTT against gateway RTT

    @Test func movingJitterDoesNotMixInternetAndGatewayRTTLegs() throws {
        func sample(seq: Int, inet: Double?, gw: Double?) throws -> MonitorSample {
            let inetStr = inet.map { "\($0)" } ?? "null"
            let gwStr = gw.map { "\($0)" } ?? "null"
            let json = """
            {
              "schema": 2,
              "seq": \(seq),
              "ts": "2026-10-18T14:00:0\(seq)Z",
              "network": {"id": "mac:aa:aa:aa:aa:aa:aa"},
              "link": {"up": true, "type": "wifi", "gateway": "192.168.1.1"},
              "gateway": {"rtt_avg_ms": \(gwStr)},
              "internet": {"rtt_avg_ms": \(inetStr)},
              "status": {"severity": "ok", "rules": []}
            }
            """.data(using: .utf8)!
            return try JSONDecoder().decode(MonitorSample.self, from: json)
        }
        let samples = try [
            sample(seq: 1, inet: 40.0, gw: 2.0),
            sample(seq: 2, inet: nil, gw: 2.0),
            sample(seq: 3, inet: 41.0, gw: 2.0),
        ]
        let jitter = MonitorSeries.movingJitter(samples: samples)
        // Never computes |2.0 - 40.0| = 38.0 ms across legs.
        #expect(jitter == nil || jitter! < 5.0)
    }

    // MARK: - NetworkHistoryStore.compare honors TCP-1 filtering

    @Test func networkHistoryCompareIgnoresFilteredGatewayLossUnderTCP1() throws {
        let sampleJSON = """
        {
          "schema": 2,
          "ts": "2026-10-18T14:00:00Z",
          "link": {"up": true, "type": "wifi", "gateway": "192.168.1.1"},
          "gateway": {"loss_pct": 100.0},
          "internet": {"loss_pct": 0.0, "rtt_avg_ms": 20.0},
          "status": {"severity": "ok", "rules": ["TCP-1"], "icmp_filtered": true}
        }
        """.data(using: .utf8)!
        let sample = try JSONDecoder().decode(MonitorSample.self, from: sampleJSON)
        let baseline = NetworkMemory(
            id: "mac:aa:aa:aa:aa:aa:aa",
            displayName: "Hotel",
            checkCount: 15,
            incidentCount: 0,
            typicalGatewayLatencyMs: 5.0,
            typicalInternetLatencyMs: 20.0,
            typicalDownMbps: 50.0,
            typicalUpMbps: 10.0
        )
        let cmp = NetworkHistoryStore.compare(sample: sample, baseline: baseline)
        #expect(cmp.lossVerdict == .normal)
        #expect(cmp.currentLossPct == 0.0)
    }

    // MARK: - DashboardCheckEvidence.bufferbloat checks both legs, Grade C warning, no fake usual

    @Test func bufferbloatEvidenceUsesWorstGradeHonorsGradeCAndAvoidsHardcodedUsual() {
        var routerBad = RunSnapshot()
        routerBad.bufferbloat = .init(gwDeltaMs: 220, inetDeltaMs: 4, gwGrade: "F", inetGrade: "A")
        let rowF = DashboardCheckEvidence.bufferbloat(snapshot: routerBad)
        #expect(rowF.badge == .init(label: "Grade F", tone: .critical))
        #expect(rowF.isWarning)
        #expect(!rowF.isGood)
        #expect(rowF.usual == "—")

        var gradeC = RunSnapshot()
        gradeC.bufferbloat = .init(gwDeltaMs: 40, inetDeltaMs: 35, gwGrade: "C", inetGrade: "C")
        let rowC = DashboardCheckEvidence.bufferbloat(snapshot: gradeC)
        #expect(rowC.badge == .init(label: "Grade C", tone: .warn))
        #expect(rowC.isWarning)
        #expect(!rowC.isGood)
    }

    // MARK: - RunSnapshot.WiFi numeric tx_rate & HopAttributionResolver Wi-Fi detection

    @Test func runSnapshotWiFiDecodesNumericTxRateAndIdentifiesWiFiWithoutWiFiBlock() throws {
        let numericJSON = """
        {
          "interface": {"name": "en0", "type": "wifi", "ip": "192.168.1.42"},
          "wifi": {"ssid": "HomeWiFi", "rssi": -58, "channel": "44", "tx_rate": 866},
          "diagnosis": []
        }
        """.data(using: .utf8)!
        let snap1 = try JSONDecoder().decode(RunSnapshot.self, from: numericJSON)
        #expect(snap1.wifi?.txRate == "866")
        #expect(!HopAttributionResolver.resolve(snapshot: snap1).isWired)

        let minimalWiFiJSON = """
        {
          "interface": {"name": "en0", "type": "wifi", "ip": "192.168.1.42"},
          "network": {"id": "wifi:mac=aa:bb:cc:dd:ee:ff"},
          "diagnosis": []
        }
        """.data(using: .utf8)!
        let snap2 = try JSONDecoder().decode(RunSnapshot.self, from: minimalWiFiJSON)
        #expect(snap2.wifi == nil)
        #expect(!HopAttributionResolver.resolve(snapshot: snap2).isWired)
    }

    // MARK: - Coordinator linkIsWiFi honors wifi-off offline reason

    @Test @MainActor func coordinatorLinkIsWiFiRemainsTrueWhenOfflineReasonIsWiFiOff() throws {
        let coordinator = HopwatchCoordinator()
        let freshTS = ISO8601DateFormatter().string(from: Date())
        let sampleJSON = """
        {
          "schema": 2,
          "ts": "\(freshTS)",
          "link": {"up": false, "type": "wired", "offline": {"reason": "wifi-off"}},
          "status": {"severity": "critical", "rules": ["N1", "WF-1"]}
        }
        """.data(using: .utf8)!
        let sample = try JSONDecoder().decode(MonitorSample.self, from: sampleJSON)
        coordinator.monitor.adoptGallerySample(sample)
        #expect(coordinator.linkIsDown)
        #expect(coordinator.linkIsWiFi)
    }
}
