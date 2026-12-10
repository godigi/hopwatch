import Foundation
import Testing
@testable import HopwatchGUI

@Suite struct ResolutionFeedbackTests {

    @Test func stageResolverResolvesResolutionWhenHealthy() {
        let res = StageResolver.ResolutionSnapshot(
            title: "Wi-Fi Improved",
            message: "Moved from 2.4 GHz to 5 GHz (Ch 52). Negotiated higher throughput.",
            icon: "wifi"
        )
        let inputs = StageResolver.Inputs(
            isScanning: false,
            isArrivalCheck: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            pauseReason: nil,
            lastError: nil,
            monitorRunning: true,
            activeAlert: nil,
            severity: "ok",
            linkUp: true,
            measurementState: "measured",
            activeResolution: res
        )
        let stage = StageResolver.resolve(inputs)
        #expect(stage == .resolved(res))
    }

    @Test func faultsPrecedeResolution() {
        let res = StageResolver.ResolutionSnapshot(
            title: "Network Stabilized",
            message: "Packet loss resolved (0% loss, 18ms ping)."
        )
        let alert = StageResolver.AlertSnapshot(
            title: "Packet loss",
            body: "Losing packets",
            raisedAt: Date(),
            rules: ["L1"]
        )

        // 1. Critical severity precedes resolved
        let critInputs = StageResolver.Inputs(
            isScanning: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            pauseReason: nil,
            lastError: nil,
            monitorRunning: true,
            activeAlert: nil,
            severity: "critical",
            linkUp: true,
            measurementState: "measured",
            activeResolution: res
        )
        #expect(StageResolver.resolve(critInputs) == .watching(severity: .critical))

        // 2. Warn severity precedes resolved
        let warnInputs = StageResolver.Inputs(
            isScanning: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            pauseReason: nil,
            lastError: nil,
            monitorRunning: true,
            activeAlert: nil,
            severity: "warn",
            linkUp: true,
            measurementState: "measured",
            activeResolution: res
        )
        #expect(StageResolver.resolve(warnInputs) == .watching(severity: .warn))

        // 3. Active alert precedes resolved
        let alertInputs = StageResolver.Inputs(
            isScanning: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            pauseReason: nil,
            lastError: nil,
            monitorRunning: true,
            activeAlert: alert,
            severity: "ok",
            linkUp: true,
            measurementState: "measured",
            activeResolution: res
        )
        #expect(StageResolver.resolve(alertInputs) == .alerted(alert))

        // 4. Link down precedes resolved
        let downInputs = StageResolver.Inputs(
            isScanning: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            pauseReason: nil,
            lastError: nil,
            monitorRunning: true,
            activeAlert: nil,
            severity: "ok",
            linkUp: false,
            measurementState: "measured",
            activeResolution: res
        )
        #expect(StageResolver.resolve(downInputs) == .noLink)
    }

    @Test func resolutionEventLifecycleAndExpiration() {
        let event = NetdiagCoordinator.ResolutionEvent(
            title: "Online",
            message: "Captive portal authentication succeeded. Internet access active."
        )
        #expect(event.isCurrent)
        #expect(!event.dismissed)

        var dismissedEvent = event
        dismissedEvent.dismissed = true
        #expect(!dismissedEvent.isCurrent)

        let expiredDate = Date().addingTimeInterval(-50)
        let expiredEvent = NetdiagCoordinator.ResolutionEvent(
            title: "Signal Restored",
            message: "Wi-Fi signal jumped from -78 dBm to -46 dBm.",
            timestamp: expiredDate
        )
        #expect(!expiredEvent.isCurrent)
    }

    @Test func snapshotPreservesFields() {
        let date = Date()
        let event = NetdiagCoordinator.ResolutionEvent(
            title: "Wi-Fi Improved",
            message: "Moved from 2.4 GHz to 5 GHz (Ch 52).",
            timestamp: date,
            icon: "wifi"
        )
        let snap = event.snapshot
        #expect(snap.title == "Wi-Fi Improved")
        #expect(snap.message == "Moved from 2.4 GHz to 5 GHz (Ch 52).")
        #expect(snap.timestamp == date)
        #expect(snap.icon == "wifi")
        #expect(snap.id.contains("Wi-Fi Improved"))
    }

    @MainActor
    @Test func activeResolutionDismissedWhenSeverityDegrades() {
        let coord = HopwatchCoordinator()
        coord.start()
        coord.recordResolution(
            title: "Network Stabilized",
            message: "Packet loss cleared (80 ms ping)."
        )
        #expect(coord.activeResolution != nil)

        // Raw 3% loss while the CLI still says severity == "ok" must not
        // dismiss the resolution over a Swift-only threshold.
        var okSample = MonitorSample()
        okSample.link.up = true
        okSample.status.measurement = "measured"
        okSample.status.severity = "ok"
        okSample.gateway.lossPct = 3.0
        okSample.internet.lossPct = 3.0

        coord.monitor.onSample?(okSample)
        #expect(coord.activeResolution != nil)

        // When the CLI reports degraded severity (e.g. L2/G3), dismiss immediately.
        var warnSample = MonitorSample()
        warnSample.link.up = true
        warnSample.status.measurement = "measured"
        warnSample.status.severity = "warn"
        warnSample.status.rules = ["L2"]
        warnSample.internet.lossPct = 12.0

        coord.monitor.onSample?(warnSample)
        #expect(coord.activeResolution == nil)
    }

    @Test func healthResolverRespectsActiveAlertAndFaultedRuns() {
        let alert = StageResolver.AlertSnapshot(
            title: "Internet Degraded",
            body: "Loss observed",
            raisedAt: Date(),
            rules: ["L2"],
            severityRank: 2
        )
        let alertInputs = HealthResolver.Inputs(
            isScanning: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            monitorRunning: true,
            activeAlert: alert,
            sampleHealth: .healthy,
            runHealth: nil
        )
        #expect(HealthResolver.resolve(alertInputs) == .warning)

        // When monitoring is active with no alerts, live sample health is the source of truth
        let liveHealthyInputs = HealthResolver.Inputs(
            isScanning: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            monitorRunning: true,
            activeAlert: nil,
            sampleHealth: .healthy,
            runHealth: .warning
        )
        #expect(HealthResolver.resolve(liveHealthyInputs) == .healthy)

        // When no live sample has been received yet, the newest run's severity provides fallback
        let fallbackInputs = HealthResolver.Inputs(
            isScanning: false,
            monitoringEnabled: true,
            isPausedForAnyReason: false,
            monitorRunning: true,
            activeAlert: nil,
            sampleHealth: nil,
            runHealth: .warning
        )
        #expect(HealthResolver.resolve(fallbackInputs) == .warning)
    }

    @Test func monitorSampleHealthFollowsTheCLISeverityNotRawLoss() {
        var sample = MonitorSample()
        sample.link.up = true
        sample.status.measurement = "measured"
        sample.status.severity = "ok"

        // The GUI holds no thresholds: whatever the raw loss figures say,
        // `status.severity == "ok"` is healthy (the CLI already applied
        // its cutoffs and its ICMP-filtering exemptions).
        sample.gateway.lossPct = 0.0
        sample.internet.lossPct = 3.0
        #expect(sample.health == .healthy)

        sample.gateway.lossPct = 25.0
        sample.internet.lossPct = 0.0
        #expect(sample.health == .healthy)

        // An unmeasured figure is not a loss either.
        sample.gateway.lossPct = nil
        sample.internet.lossPct = nil
        #expect(sample.health == .healthy)

        // The CLI's own warn / critical verdicts are what move the dot.
        sample.status.severity = "warn"
        #expect(sample.health == .warning)
        sample.status.severity = "critical"
        #expect(sample.health == .critical)
    }

    // MARK: - Guided Post-Action Recovery Verification (F3)

    @MainActor
    @Test func captivePortalRecoveryTransitionsFromProbingToRecoveredOnCleanSample() async {
        let coord = HopwatchCoordinator()
        coord.recoveryProbeInterval = .milliseconds(100)
        coord.recoveryMaxAttempts = 5
        coord.recoveryRecoveredDisplayDuration = .seconds(30)

        coord.beginRecoveryVerification(kind: .captivePortal)
        #expect(coord.recoveryVerification?.isProbing == true)
        #expect(coord.recoveryVerification?.title == "Checking if sign-in completed…")

        // A sample still behind the captive portal must keep probing.
        var portalSample = MonitorSample()
        portalSample.link.up = true
        portalSample.publicInfo.captivePortal = true
        portalSample.status.rules = ["CP-1"]
        portalSample.status.severity = "warn"
        coord.handleSample(portalSample)
        #expect(coord.recoveryVerification?.isProbing == true)

        // Once sign-in succeeds and internet replies arrive, recovery confirms immediately.
        var cleanSample = MonitorSample()
        cleanSample.link.up = true
        cleanSample.publicInfo.captivePortal = false
        cleanSample.internet.rttAvgMs = 19.2
        cleanSample.status.severity = "ok"
        coord.handleSample(cleanSample)

        #expect(coord.recoveryVerification?.isRecovered == true)
        #expect(coord.recoveryVerification?.title == "Back online")
        #expect(coord.activeResolution?.title == "Back online")
        coord.dismissRecoveryVerification()
    }

    @MainActor
    @Test func repairRecoveryConfirmsWhenRuleClearsAndTimesOutOtherwise() async {
        let coord = HopwatchCoordinator()
        coord.recoveryProbeInterval = .milliseconds(15)
        coord.recoveryMaxAttempts = 2
        coord.recoveryRecoveredDisplayDuration = .seconds(30)

        coord.beginRecoveryVerification(kind: .repair(label: "Reconnect Wi-Fi", ruleID: "WJ-1"))
        #expect(coord.recoveryVerification?.isProbing == true)

        // Let the short probe budget exhaust with no healthy sample arriving.
        await coord.awaitRecoveryVerificationForTesting()
        if case .timedOut = coord.recoveryVerification?.phase {
            // expected
        } else {
            Issue.record("Expected timedOut phase, got \(String(describing: coord.recoveryVerification?.phase))")
        }

        // Even after timing out, if a clean sample arrives later while the banner is still visible,
        // it transitions straight to recovered.
        var cleanSample = MonitorSample()
        cleanSample.link.up = true
        cleanSample.internet.rttAvgMs = 14.0
        cleanSample.status.measurement = "measured"
        cleanSample.status.severity = "ok"
        cleanSample.status.rules = []
        coord.handleSample(cleanSample)
        #expect(coord.recoveryVerification?.isRecovered == true)
        coord.dismissRecoveryVerification()
    }

    @MainActor
    @Test func reconnectWiFiSuccessStartsGuidedRecoveryAndNetworkChangeCancelsIt() async {
        let coord = HopwatchCoordinator(repairRunner: { id, _ in
            NetdiagRunner.RepairResult(id: id, ok: true, dryRun: false, ran: [], message: "Reconnected Wi-Fi")
        })
        coord.recoveryProbeInterval = .seconds(5)
        coord.recoveryMaxAttempts = 5

        coord.reconnectWiFi(ruleID: "WJ-1")
        await coord.awaitRepairForTesting()

        #expect(coord.repairOutcome?.phase == .done)
        #expect(coord.recoveryVerification?.isProbing == true)
        #expect(coord.recoveryVerification?.kind == .repair(label: "Reconnect Wi-Fi", ruleID: "WJ-1"))

        // Switching networks cancels the pending verification cleanly.
        coord.invalidateCurrentConnection()
        #expect(coord.recoveryVerification == nil)
    }

    @MainActor
    @Test func repairRecoveryAcceptsHealthyVPNInfoSeverityAndIgnoresStalePreActionSample() async {
        let coord = HopwatchCoordinator()
        coord.recoveryProbeInterval = .milliseconds(15)
        coord.recoveryMaxAttempts = 2
        coord.recoveryRecoveredDisplayDuration = .seconds(30)

        // Pre-action healthy sample already in monitor before action starts
        var stalePreAction = MonitorSample()
        stalePreAction.seq = 10
        stalePreAction.link.up = true
        stalePreAction.status.measurement = "measured"
        stalePreAction.status.severity = "ok"
        stalePreAction.internet.rttAvgMs = 18.0
        coord.handleSample(stalePreAction)

        // Begin recovery; stale pre-action sample (seq=10) must NOT falsely confirm recovery!
        coord.beginRecoveryVerification(kind: .repair(label: "Reconnect Wi-Fi", ruleID: "WJ-1"))
        await coord.awaitRecoveryVerificationForTesting()
        if case .timedOut = coord.recoveryVerification?.phase {
            // expected — no new post-action sample arrived
        } else {
            Issue.record("Stale pre-action sample should not confirm recovery; got \(String(describing: coord.recoveryVerification?.phase))")
        }

        // Now a fresh post-action sample arrives with active VPN ("info" severity, healthy)
        var vpnHealthySample = MonitorSample()
        vpnHealthySample.seq = 11
        vpnHealthySample.link.up = true
        vpnHealthySample.status.measurement = "measured"
        vpnHealthySample.status.severity = "info"
        vpnHealthySample.status.rules = ["VPN-1"]
        vpnHealthySample.internet.rttAvgMs = 24.0
        coord.handleSample(vpnHealthySample)

        #expect(coord.recoveryVerification?.isRecovered == true)
        coord.dismissRecoveryVerification()
    }
}
