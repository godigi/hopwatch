import Foundation
import Testing
@testable import HopwatchGUI

@Suite struct AlertEngineTests {

    @Test @MainActor func browserDesyncAlertDefinitionExists() {
        let def = AlertDefinition.byID("browser-desync")
        #expect(def != nil)
        #expect(def?.rules == ["BR-1"])
        #expect(def?.title == "Browser needs relaunch")
        #expect(def?.dwell == 0)
        #expect(def?.resolves == true)
        #expect(def?.scanOnly == false)
    }

    @Test @MainActor func browserDesyncAlertFiresAndResolvesFromLiveSample() {
        let notifMgr = NotificationManager()
        notifMgr.setAuthorizedForTesting(true)
        notifMgr.notificationsEnabled = true

        var delivered: [(id: String, title: String, body: String)] = []

        notifMgr.onPostNotification = { id, title, body, _ in
            delivered.append((id, title, body))
        }
        notifMgr.onRemoveNotification = { _ in }

        let engine = AlertEngine(notificationManager: notifMgr)

        // 1. Initial healthy sample - no alert
        var healthySample = MonitorSample()
        healthySample.status.rules = []
        healthySample.status.severity = "ok"

        engine.evaluate(sample: healthySample)
        #expect(engine.active["browser-desync"] == nil)
        #expect(delivered.isEmpty)

        // 2. Sample with BR-1 (browser background update desync)
        var desyncSample = MonitorSample()
        desyncSample.status.rules = ["BR-1"]
        desyncSample.status.severity = "warn"

        engine.evaluate(sample: desyncSample)

        // Alert should be active immediately (dwell: 0)
        #expect(engine.active["browser-desync"] != nil)
        #expect(engine.active["browser-desync"]?.title == "Browser needs relaunch")
        #expect(delivered.contains { $0.id.contains("browser-desync") && $0.title == "Browser needs relaunch" })

        // 3. User relaunches browser - BR-1 clears
        var recoveredSample = MonitorSample()
        recoveredSample.status.rules = []
        recoveredSample.status.severity = "ok"

        engine.evaluate(sample: recoveredSample)

        #expect(engine.active["browser-desync"] == nil)
        #expect(delivered.contains { $0.id.contains("browser-desync") && $0.title.contains("resolved") })
    }

    @Test @MainActor func captivePortalAlertDoesNotFireOnHealthyLearnedPortal() {
        let notifMgr = NotificationManager()
        let engine = AlertEngine(notificationManager: notifMgr)

        let testSSID = "TestCafe"
        Defaults.recordPortalNetwork("ssid:\(testSSID)")
        defer { Defaults.removePortalNetwork("ssid:\(testSSID)") }

        var sample = MonitorSample()
        sample.link.ssid = testSSID
        sample.publicInfo.captivePortal = false
        sample.publicInfo.ip = "203.0.113.1"
        sample.internet.lossPct = 0
        sample.internet.rttAvgMs = 20.0
        sample.status.severity = "ok"

        var currentTime = Date()
        engine.now = { currentTime }

        engine.evaluate(sample: sample)
        currentTime = currentTime.addingTimeInterval(30)
        engine.evaluate(sample: sample)

        #expect(engine.active["captive-portal"] == nil)
    }

    @Test @MainActor func n1cDoesNotFireCaptivePortalAlert() {
        let notifMgr = NotificationManager()
        let engine = AlertEngine(notificationManager: notifMgr)

        var sample = MonitorSample()
        sample.status.rules = ["N1c"]
        sample.status.severity = "critical"

        var currentTime = Date()
        engine.now = { currentTime }

        engine.evaluate(sample: sample)
        currentTime = currentTime.addingTimeInterval(30)
        engine.evaluate(sample: sample)

        #expect(engine.active["captive-portal"] == nil)
    }

    @Test @MainActor func cp1FiresCaptivePortalAlert() {
        let notifMgr = NotificationManager()
        let engine = AlertEngine(notificationManager: notifMgr)

        var sample = MonitorSample()
        sample.status.rules = ["CP-1"]
        sample.publicInfo.captivePortal = true
        sample.status.severity = "critical"

        var currentTime = Date()
        engine.now = { currentTime }

        engine.evaluate(sample: sample)
        // Def dwell is 15s
        currentTime = currentTime.addingTimeInterval(20)
        engine.evaluate(sample: sample)

        #expect(engine.active["captive-portal"] != nil)
    }

    @Test func nonUrgentAlertDefinitionsAreExcludedFromMiniMenu() {
        // Double NAT alert definition is removed so chained routers never alert
        #expect(AlertDefinition.byID("double-nat") == nil)

        // Non-urgent advisories that must not reach the mini menu taskbar dropdown
        let nonUrgentIDs = ["lease-expiring", "clock-drift", "slower-than-usual"]
        for id in nonUrgentIDs {
            let def = AlertDefinition.byID(id)
            #expect(def != nil, "AlertDefinition \(id) must exist")
            #expect(def?.isUrgent == false, "\(id) must have isUrgent == false")
            #expect(def?.reachesMiniMenu == false, "\(id) must have reachesMiniMenu == false")
        }

        // Urgent connection health issues that must reach the mini menu
        let urgentIDs = ["connection-lost", "wifi-unstable", "internet-degraded", "dns-failing", "captive-portal", "vpn-dropped", "ip-conflict", "different-network", "browser-desync"]
        for id in urgentIDs {
            let def = AlertDefinition.byID(id)
            #expect(def != nil, "AlertDefinition \(id) must exist")
            #expect(def?.isUrgent == true, "\(id) must have isUrgent == true")
            #expect(def?.reachesMiniMenu == true, "\(id) must have reachesMiniMenu == true")
        }
    }

    @Test @MainActor func doubleNATDoesNotFireAlertOrNotification() {
        #expect(AlertDefinition.byID("double-nat") == nil)

        let notifMgr = NotificationManager()
        notifMgr.setAuthorizedForTesting(true)
        notifMgr.notificationsEnabled = true
        var posted: [String] = []
        notifMgr.onPostNotification = { id, _, _, _ in posted.append(id) }

        let engine = AlertEngine(notificationManager: notifMgr)

        var run = RunSnapshot()
        run.network.id = "test-net"
        var diag = RunSnapshot.Diagnosis()
        diag.rule = "NAT-1"
        diag.summary = "Two routers connected (Double NAT)"
        diag.severity = "warn"
        run.diagnosis = [diag]

        engine.evaluate(run: run)

        #expect(engine.active.isEmpty)
        #expect(engine.urgentActiveSorted.isEmpty)
        #expect(posted.isEmpty)
    }

    @Test @MainActor func nonUrgentAdvisoryDoesNotReachMiniMenuStageOrDotHealth() {
        let notifMgr = NotificationManager()
        let engine = AlertEngine(notificationManager: notifMgr)

        var run = RunSnapshot()
        run.network.id = "test-net"
        var diag = RunSnapshot.Diagnosis()
        diag.rule = "NT-1"
        diag.summary = "Your Mac's clock is off"
        diag.severity = "warn"
        run.diagnosis = [diag]

        engine.evaluate(run: run)

        // 1. Non-urgent advisory is tracked in active alerts (accessible by dashboard findings and reports)
        #expect(engine.active["clock-drift"] != nil)

        // 2. But excluded from urgentActiveSorted (used by the mini menu dropdown and menu bar dot)
        #expect(!engine.urgentActiveSorted.contains { $0.id == "clock-drift" })

        let activeAlert = engine.active["clock-drift"]!
        #expect(activeAlert.isUrgent == false)
        #expect(activeAlert.reachesMiniMenu == false)

        let snapshot = StageResolver.AlertSnapshot(
            title: activeAlert.title,
            body: activeAlert.body,
            raisedAt: activeAlert.raisedAt,
            rules: activeAlert.rules,
            severityRank: 2,
            id: activeAlert.id,
            isUrgent: activeAlert.isUrgent
        )

        // 3. StageResolver must NEVER resolve to .alerted for non-urgent alert
        let stageInputs = StageResolver.Inputs(
            isScanning: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            pauseReason: nil,
            lastError: nil,
            monitorRunning: true,
            activeAlert: snapshot,
            severity: "ok",
            linkUp: true,
            measurementState: "measured"
        )
        let resolvedStage = StageResolver.resolve(stageInputs)
        #expect(resolvedStage == .healthy, "StageResolver must not resolve to .alerted for non-urgent alert")

        // 4. HealthResolver must NOT turn the menu bar dot amber when the connection is healthy
        let healthInputs = HealthResolver.Inputs(
            isScanning: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            monitorRunning: true,
            activeAlert: snapshot,
            sampleHealth: .healthy,
            runHealth: .warning
        )
        #expect(HealthResolver.resolve(healthInputs) == .healthy, "HealthResolver must remain healthy when live sample is healthy")
    }

    @Test @MainActor func reRaisingAlertInsideCooldownClearsResolvedBanner() {
        let notifMgr = NotificationManager()
        notifMgr.setAuthorizedForTesting(true)
        notifMgr.notificationsEnabled = true

        var removedIDs: [String] = []
        notifMgr.onPostNotification = { _, _, _, _ in }
        notifMgr.onRemoveNotification = { id in removedIDs.append(id) }

        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        let engine = AlertEngine(notificationManager: notifMgr)
        engine.now = { clock }

        var failingSample = MonitorSample()
        failingSample.link.up = true
        failingSample.status.rules = ["L1"]

        var healthySample = MonitorSample()
        healthySample.link.up = true
        healthySample.status.rules = []

        // 1. Fire internet-degraded after its 25s dwell
        engine.evaluate(sample: failingSample)
        clock = clock.addingTimeInterval(30)
        engine.evaluate(sample: failingSample)
        #expect(engine.active["internet-degraded"] != nil)

        // 2. Clear -> posts netdiag.internet-degraded.resolved
        clock = clock.addingTimeInterval(5)
        engine.evaluate(sample: healthySample)
        #expect(engine.active["internet-degraded"] == nil)
        #expect(notifMgr.announcedResolutions.contains("internet-degraded"))

        // 3. Re-fire inside the 600s cooldown -> clears the resolved banner
        clock = clock.addingTimeInterval(5)
        engine.evaluate(sample: failingSample)
        clock = clock.addingTimeInterval(30)
        engine.evaluate(sample: failingSample)
        #expect(engine.active["internet-degraded"] != nil)
        #expect(removedIDs.contains("netdiag.internet-degraded.resolved"))
        #expect(!notifMgr.announcedResolutions.contains("internet-degraded"))
    }

    @Test func outageScopeIsJudgedPerRuleNotPerDefinition() {
        // dns-failing listens for D1 and CONN-1, which are warnings: the
        // "Complete outages only" scope must not let them through just
        // because the same definition could also have fired for an outage.
        let dns = AlertDefinition.byID("dns-failing")!
        #expect(!dns.isOutage(firing: ["D1"]))
        #expect(!dns.isOutage(firing: ["CONN-1"]))
        #expect(dns.isOutage(firing: ["P1"]))
        #expect(AlertDefinition.byID("connection-lost")!.isOutage(firing: ["N1"]))
        #expect(!AlertDefinition.byID("wifi-unstable")!.isOutage(firing: ["G3"]))
        #expect(!AlertDefinition.byID("internet-degraded")!.isOutage(firing: ["L2"]))
    }

    @Test @MainActor func p1RaisesOneAlertNotTwo() {
        let engine = AlertEngine(notificationManager: NotificationManager())
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        engine.now = { clock }

        var sample = MonitorSample()
        sample.link.up = true
        sample.status.rules = ["P1"]
        engine.evaluate(sample: sample)
        clock = clock.addingTimeInterval(40)
        engine.evaluate(sample: sample)

        #expect(engine.active["connection-lost"] != nil)
        #expect(engine.active["dns-failing"] == nil)
    }

    @Test @MainActor func scanOnlyAlertsAreNotSwallowedByPausedMonitoringOrNetworkGrace() {
        let engine = AlertEngine(notificationManager: NotificationManager())
        engine.monitoringPaused = true
        engine.inNetworkGracePeriod = { true }

        var run = RunSnapshot()
        run.network.id = "test-net"
        var diag = RunSnapshot.Diagnosis()
        diag.rule = "NT-1"
        diag.summary = "Your Mac's clock is wrong"
        diag.severity = "warn"
        run.diagnosis = [diag]

        engine.evaluate(run: run)
        #expect(engine.active["clock-drift"] != nil)
    }

    @Test @MainActor func differentNetworkBannerSurvivesOneUnreadableGatewayMAC() {
        let engine = AlertEngine(notificationManager: NotificationManager())
        var clock = Date(timeIntervalSince1970: 1_700_000_000)
        engine.now = { clock }

        func sample(mac: String?) -> MonitorSample {
            var s = MonitorSample()
            s.link.up = true
            s.link.type = "wifi"
            s.link.ssid = "HomeNet"
            s.link.gatewayMAC = mac
            s.network.id = "ssid:HomeNet"
            return s
        }

        engine.evaluate(sample: sample(mac: "aa:aa:aa:aa:aa:01"))
        engine.evaluate(sample: sample(mac: "bb:bb:bb:bb:bb:02"))
        clock = clock.addingTimeInterval(40)
        engine.evaluate(sample: sample(mac: "bb:bb:bb:bb:bb:02"))
        #expect(engine.active["different-network"] != nil)

        // One cycle where the MAC could not be read must not take the banner
        // away: once-per-network would never raise it again.
        clock = clock.addingTimeInterval(5)
        engine.evaluate(sample: sample(mac: nil))
        #expect(engine.active["different-network"] != nil)

        clock = clock.addingTimeInterval(5)
        engine.evaluate(sample: sample(mac: "bb:bb:bb:bb:bb:02"))
        #expect(engine.active["different-network"] != nil)
    }
}
