import SwiftUI
import AppKit
import Foundation
import ServiceManagement
import os

/// The app's runnable verification harness, reached with `--verify`.
///
/// `swift test` cannot *execute* on this CLT-only machine: Swift Testing's
/// runner needs the `xctest` host, which the Command Line Tools do not
/// ship, so a test target compiles here but `swift test` exits 0 having run
/// nothing. A separate executable target is no substitute either —
/// `NetdiagGUI` is an executable target, and SwiftPM does not export an
/// executable's public symbols to importers, so the linker fails. The only
/// place with access to the resolver *and* a runnable process on this
/// toolchain is the app itself, so the harness lives here as a launch mode.
///
/// `swift run NetdiagGUI --verify` (or the bundled binary with `--verify`)
/// runs it: AppDelegate calls `runVerifyIfNeeded()` early in launch, and if
/// it returns true the app terminates before starting the monitor or showing
/// UI. The harness prints PASS/FAIL per check and exits non-zero on any
/// failure, the way a test runner would.
///
/// Two checks live here, covering the two things that can break silently:
///
/// 1. **StageResolver logic** — the reactivity guarantee: the dropdown's
///    stage card reflects the CLI's current verdict the moment a rule fires,
///    not 15–25 s later when the alert's dwell elapses. That guarantee lives
///    in a pure function (`StageResolver.resolve`), so it is checked directly
///    with constructed inputs — every severity → stage mapping and every
///    precedence guard.
///
/// 2. **Stage-card visual contract** — a faithful stand-in of the dropdown's
///    stage card is rendered offscreen for each stage and written to PNG, so
///    the colour and wording per stage can be eyeballed without launching the
///    app or clicking the menu-bar item. This is not a pixel-identical
///    snapshot of `DropdownView` (that would need a real coordinator, which
///    spawns a monitor and reads history) — it is the visual *contract*
///    (green / amber / red card, icon, title, body) driven by the same
///    `StageResolver.Stage` the real view consumes. Combined with the logic
///    asserts above, it proves both the mapping and its rendering; a
///    screenshot of the running app confirms the real `DropdownView` wires
///    the resolver in.

/// If `--verify` is present in the launch arguments, run the harness and
/// return true so the caller can terminate without starting the monitor.
/// Otherwise return false and let the app launch normally.
@MainActor
func runVerifyIfNeeded() -> Bool {
    guard CommandLine.arguments.contains("--verify") else { return false }
    VerifyHarness.run()
    return true
}

@MainActor
private enum VerifyHarness {

    static var failures: [String] = []

    static func run() {
        // AppKit rendering needs an app instance present; the real app is
        // already up by the time AppDelegate calls us, so just keep the
        // policy consistent and run the checks.
        NSApp?.setActivationPolicy(.accessory)
        runStageTests()
        runHealthResolverTests()
        runNoLinkTests()
        runStaleDataTests()
        runAlertAttributionTests()
        runAlertSettleTests()
        runHistoryLoadOverlapTests()
        runEventAlertDwellTests()
        runAlertNotificationAuthorityTests()
        runPublicIPEventTests()
        runCaptivePortalActionTests()
        runFullCheckPolicyTests()
        runNetworkIdentityTests()
        runNetworkIdentityFixtureTests()
        runArrivalStateTests()
        runArrivalPolicyTests()
        runArrivalMigrationTests()
        runArrivalCopyTests()
        runArrivalStageTests()
        runHeadlineRuleTests()
        runPhaseWeightsTests()
        runActivityFoldTests()
        runActivityContinuityTests()
        runSuitabilityAndFixFieldTests()
        runSuitabilityPanelTests()
        runLossFilteringTests()
        runLegFilteringViewTests()
        runReportProvenanceTests()
        runTrendsClampTests()
        runRunGroupTests()
        runMonitorSeriesGapTests()
        runLaunchAtLoginTests()
        runMenuBarLatencyTests()
        runDiagnosticShareTests()
        runSpeedometerTests()
        runMetricGlossaryTests()
        runHopAttributionTests()
        runNetworkMemoryTests()
        runNotificationManagerTests()
        runConnectionStabilityTests()
        runResolutionFeedbackTests()
        runCacheFilePrunerTests()
        runSnapshots()
        renderArrivalCards()
        renderRepairPanels()
        renderDropdownSnapshots()
        print("")
        if failures.isEmpty {
            print("All checks passed.")
        } else {
            print("\(failures.count) check(s) failed: \(failures.joined(separator: ", "))")
        }
        exit(failures.isEmpty ? 0 : 1)
    }

    // MARK: - Menu-bar dot

    /// The dot is the app's single most consequential claim — one glyph
    /// asserting "your connection is fine" — and until `HealthResolver`
    /// existed it was unreachable from any check. The first case below is
    /// the regression that motivated it.
    static func runHealthResolverTests() {
        print("HealthResolver (menu-bar dot)")
        func at(_ h: HealthResolver.Inputs) -> Health { HealthResolver.resolve(h) }
        func inputs(isScanning: Bool = false, monitoringEnabled: Bool = true,
                    isPausedForAnyReason: Bool = false, monitorRunning: Bool = true,
                    sampleHealth: Health? = .healthy,
                    runHealth: Health? = nil) -> HealthResolver.Inputs {
            .init(isScanning: isScanning, monitoringEnabled: monitoringEnabled,
                  isPausedForAnyReason: isPausedForAnyReason,
                  monitorRunning: monitorRunning,
                  sampleHealth: sampleHealth, runHealth: runHealth)
        }

        // `MonitorStream.stop()` keeps its final sample on purpose, so
        // "monitoring off" used to fall straight through to it and leave a
        // green dot over a "Monitoring paused" card, indefinitely.
        equal(at(inputs(monitoringEnabled: false, monitorRunning: false)), .paused,
              "monitoring switched off → paused, not the stale sample's green")
        equal(at(inputs(isPausedForAnyReason: true)), .paused,
              "held by display sleep / battery → paused")
        equal(at(inputs(isScanning: true, isPausedForAnyReason: true,
                        sampleHealth: .critical)), .critical,
              "scanning holds the last reading rather than greying out")
        equal(at(inputs(monitorRunning: false)), .warning,
              "supposed to be monitoring but the child is dead → warning")
        equal(at(inputs(sampleHealth: .critical)), .critical,
              "a live sample's own severity wins")
        equal(at(inputs(sampleHealth: nil, runHealth: .warning)), .warning,
              "no sample yet → the newest run's severity")
        equal(at(inputs(sampleHealth: nil, runHealth: nil)), .warning,
              "nothing measured at all without checking flag → warning, never green")
        equal(at(inputs(sampleHealth: .checking)), .checking,
              "sample in checking measurement state → checking")
        equal(at(.init(isScanning: true, isArrivalCheck: true, monitoringEnabled: true,
                       isPausedForAnyReason: false, monitorRunning: true,
                       sampleHealth: nil, runHealth: nil, isChecking: true)), .checking,
              "arrival check on new network → checking, not warning")
        equal(at(.init(isScanning: false, monitoringEnabled: true,
                       isPausedForAnyReason: false, monitorRunning: true,
                       sampleHealth: nil, runHealth: nil, isChecking: true)), .checking,
              "determining baseline connection → checking, not warning")
        check(Health.paused.symbol != Health.healthy.symbol,
              "paused is distinguishable from healthy without colour")
        check(Health.checking.symbol != Health.warning.symbol,
              "checking is distinguishable from warning without colour")
        print("")
    }

    // MARK: - No link

    /// The Mac had no network, the newest monitor sample said so
    /// (`link.up == false`, rule N1), and the menu-bar dot was yellow with a
    /// card header reading "Monitoring off". Yellow is `HealthResolver`'s
    /// answer for "supposed to be monitoring and isn't"; it was checked
    /// *before* the sample, so a monitor that was between children (killed,
    /// restarting, backing off) hid a fresh "no link" sample behind a
    /// generic warning. A dead link is the app's loudest fact and does not
    /// depend on whether the process that reported it is still alive.
    static func runNoLinkTests() {
        print("No link")
        // The original failure, first: a critical (link-down) sample with the
        // monitor not running. Before the fix this case was written without
        // `linkDown:` — the only inputs the resolver had — and read
        // "got warning, want critical".
        equal(HealthResolver.resolve(.init(isScanning: false, monitoringEnabled: true,
                                           isPausedForAnyReason: false, monitorRunning: false,
                                           sampleHealth: .critical, runHealth: nil,
                                           linkDown: true)),
              .critical, "link-down sample + monitor not running → critical, not the generic warning")
        runForceRefreshTests()
        runMonitorCarryTests()

        // ── HealthResolver: link-down precedence ──────────────────────────
        func dot(monitorRunning: Bool = true, alertRank: Int? = nil, scanning: Bool = false,
                 paused: Bool = false, enabled: Bool = true,
                 sampleHealth: Health? = .critical, linkDown: Bool = true) -> Health {
            HealthResolver.resolve(.init(
                isScanning: scanning, monitoringEnabled: enabled,
                isPausedForAnyReason: paused, monitorRunning: monitorRunning,
                activeAlert: alertRank.map {
                    StageResolver.AlertSnapshot(title: "t", body: "b", raisedAt: Date(),
                                                rules: ["X"], severityRank: $0)
                },
                sampleHealth: sampleHealth, runHealth: .healthy, linkDown: linkDown))
        }
        equal(dot(monitorRunning: false), .critical, "no link + monitor not running → critical")
        equal(dot(monitorRunning: false, sampleHealth: .healthy), .critical,
              "no link wins over whatever the sample's own health says")
        equal(dot(alertRank: 2), .critical, "no link + a warn-ranked alert → critical, not amber")
        equal(dot(alertRank: 0), .critical, "no link + an unranked alert (catalog not loaded) → critical")
        equal(dot(alertRank: 2, scanning: true), .critical, "no link while scanning → critical")
        equal(dot(paused: true), .paused, "paused still wins over no link: nobody is looking")
        equal(dot(monitorRunning: false, enabled: false), .paused, "switched off still wins over no link")
        equal(dot(monitorRunning: false, linkDown: false), .warning,
              "a dead monitor with no fresh no-link sample stays the generic warning")

        // ── LinkState: only a fresh sample's word counts ──────────────────
        check(LinkState.isDown(linkUp: false, sampleAge: 3), "link.up == false, 3 s old → down")
        check(!LinkState.isDown(linkUp: true, sampleAge: 3), "link.up == true → not down")
        check(!LinkState.isDown(linkUp: nil, sampleAge: nil), "no sample yet → not down (don't know)")
        check(LinkState.isDown(linkUp: false, sampleAge: 100),
              "link.up == false, 100 s old → still down (outlasts a 60 s restart backoff)")
        check(!LinkState.isDown(linkUp: false, sampleAge: 600),
              "link.up == false, 10 min old → not believed (the monitor never came back)")
        check(LinkState.isDown(linkUp: false, sampleAge: 400, cadenceS: 120),
              "a slow configured cadence widens the window (4 cadences)")
        if let down = try? JSONDecoder().decode(MonitorSample.self, from: Data(linkDownLine.utf8)) {
            check(LinkState.isDown(sample: down, now: down.timestamp.addingTimeInterval(5)),
                  "the real link-down line is down 5 s after its timestamp")
            check(!LinkState.isDown(sample: down, now: down.timestamp.addingTimeInterval(3600)),
                  "…and not an hour later")
            check(down.gateway.rttAvgMs == nil && down.internet.lossPct == nil && down.liveJitterMs == nil,
                  "the real link-down line carries null measurements")
            equal(down.health, .critical, "the real link-down line is critical on its own")
            equal(down.status.rules, ["N1"], "…and names rule N1")
            equal(down.link.type, "wired", "…and its link.type is the CLI's default 'wired' with no interface")
        } else {
            check(false, "the real link-down line decodes")
        }

        // ── link.offline: declared, then never decoded ────────────────────
        // Lines generated by helpers/monitor_sample.py. A restarted monitor
        // whose hand-over was refused has no `last_network`, so that line must
        // degrade to a duration alone; one whose hand-over worked reads like
        // the original.
        if let full = try? JSONDecoder().decode(MonitorSample.self, from: Data(offlineLine.utf8)),
           let restarted = try? JSONDecoder().decode(MonitorSample.self, from: Data(offlineRestartedLine.utf8)),
           let kept = try? JSONDecoder().decode(MonitorSample.self, from: Data(offlineRestartedKeptLine.utf8)),
           let dh3 = try? JSONDecoder().decode(MonitorSample.self, from: Data(offlineDH3Line.utf8)),
           let inet = try? JSONDecoder().decode(MonitorSample.self, from: Data(offlineInternetLine.utf8)) {
            equal(full.link.offline?.reason, "wifi-not-joined", "link.offline is decoded (reason)")
            equal(full.link.offline?.precursor, "router-unreachable", "link.offline is decoded (precursor)")
            equal(full.link.offline?.statusLine, "Offline for 1m · last on Home",
                  "the offline card line reads duration and last network")
            equal(restarted.link.offline?.statusLine, "Offline for 10s",
                  "a restarted monitor (no last_network) shows the duration alone, never a blank network")
            equal(kept.link.offline?.statusLine, "Offline for 1m · last on Home",
                  "a restart whose hand-over worked still says which network was lost")
            // The precursor sentence is the CLI's: rendered verbatim, absent
            // means nothing is shown, and the app holds no copy of it.
            equal(full.link.offline?.precursorSummary, HopwatchCoordinator.galleryPrecursorSummary,
                  "the CLI's precursor sentence is decoded verbatim (and the gallery fixture matches it)")
            // A monitor that restarted mid-outage no longer knows the link type,
            // so the CLI words the sentence for either; the app only renders it.
            check(kept.link.offline?.precursorSummary?.contains("right before your connection dropped") == true,
                  "the sentence survives a restart with the precursor, worded for an unknown link")
            equal(full.link.offline?.reasonLabel, HopwatchCoordinator.galleryReasonLabel,
                  "link.offline.reason_label decodes (and the gallery fixture matches it)")
            equal(full.link.offline?.knownReasonLabel, "Not connected", "…and is what the offline card shows for the reason")
            if let wired = try? JSONDecoder().decode(MonitorSample.self, from: Data(offlineWiredLine.utf8)) {
                check(wired.link.offline?.precursorSummary?.contains("the wired connection") == true,
                      "a lost wired link gets the sentence worded for it")
                equal(wired.link.offline?.knownReasonLabel, nil, "…no reason caption")
                equal(wired.link.offline?.knownLastNetwork, nil, "…and no 'last on' clause (a wired label is not a name)")
            } else {
                check(false, "the wired link.offline line decodes")
            }
            equal(restarted.link.offline?.precursorSummary, nil, "no precursor, no sentence")
            equal(dh3.link.offline?.precursor, "router-unreachable", "DH-3 line: the precursor is still reported")
            equal(dh3.link.offline?.precursorSummary, nil, "…but the CLI withholds the sentence while DH-3 fires")
            equal(inet.link.offline?.precursorSummary, nil, "internet-unreachable has no sentence")
            equal(full.status.carryNetwork, "Home", "status.carry_network decodes")
            equal(restarted.status.carryNetwork, nil, "and is nil when the monitor has none")
            check(full.liveJitterMs == nil, "an offline sample has no live jitter")
        } else {
            check(false, "the real link.offline lines decode")
        }

        // ── StageResolver: the no-link stage ──────────────────────────────
        let alert = StageResolver.AlertSnapshot(title: "Slow", body: "", raisedAt: Date(),
                                                rules: ["BL-1"], severityRank: 2)
        equal(StageResolver.resolve(inputs(severity: "critical", linkUp: false)), .noLink,
              "link down + critical severity → noLink, not 'Connection is unstable'")
        equal(StageResolver.resolve(inputs(severity: "critical", linkUp: false, measurementState: "link-down")), .noLink,
              "link down + measurement 'link-down' → noLink (not .checking)")
        equal(StageResolver.resolve(inputs(severity: "warn", linkUp: false, activeAlert: alert)), .noLink,
              "link down precedes an older active alert")
        equal(StageResolver.resolve(inputs(severity: "critical", linkUp: false, monitorRunning: false)), .noLink,
              "link down + monitor between children → noLink, not .checking")
        equal(StageResolver.resolve(inputs(severity: "critical", linkUp: false, isScanning: true)), .testing,
              "scanning still precedes noLink")
        equal(StageResolver.resolve(inputs(severity: "critical", linkUp: false, isPausedForAnyReason: true,
                                           pauseReason: "display sleeping")),
              .paused("display sleeping"), "paused still precedes noLink")
        equal(StageResolver.resolve(inputs(severity: "critical", linkUp: false,
                                           lastError: "cli too old", monitorRunning: false)),
              .skewed("cli too old"), "a skewed CLI still precedes noLink")

        // ── The readings that went stale ──────────────────────────────────
        check(ConnectionStability.noLink.label == "No link"
              && ConnectionStability.noLink.label != "Stable"
              && ConnectionStability.noLink.level == .unstable,
              "stability reads 'No link', never a stable rating")
        check(NoLinkCopy.unknownValue == "—" && NoLinkCopy.nodeDetail == "No link",
              "unknown readings are a dash and 'No link'")
        runNoLinkCoordinatorTests()
        print("")
    }

    /// The coordinator-level figures that used to fall back to older
    /// samples and to the last scan. Built from the real link-down line
    /// plus a run of healthy samples before it, which is exactly what is in
    /// `monitor.recent` the moment a link drops. Constructing a coordinator
    /// starts nothing (`start()` does that), as the gallery relies on.
    static func runNoLinkCoordinatorTests() {
        guard let down = try? JSONDecoder().decode(MonitorSample.self, from: Data(linkDownLine.utf8)) else {
            check(false, "link-down fixture decodes"); return
        }
        func healthy(_ i: Int) -> MonitorSample {
            var s = down
            s.link = .init(up: true, interface: "en0", type: "wifi", ip: "192.168.1.9",
                           gateway: "192.168.1.1", gatewayMAC: nil, ssid: "Home", bssid: nil)
            s.gateway = .init(lossPct: 10, rttAvgMs: 3 + Double(i % 3), rttJitterMs: 1)
            s.internet = .init(lossPct: 0, rttAvgMs: 20 + Double(i % 5), rttJitterMs: 2)
            s.publicInfo = .init(ok: true, ip: "198.51.100.7", isp: "ISP", asn: nil, city: "Rio",
                                 country: "Brazil", countryISO: "BR", captivePortal: false)
            s.status = .init(severity: "ok", measurement: "measured", rules: [], icmpFiltered: false,
                             degraded: false, paused: false, cadenceS: 10)
            return s
        }
        var latest = down
        latest.ts = ISO8601DateFormatter().string(from: Date())   // fresh
        let coordinator = HopwatchCoordinator()
        coordinator.monitor.adoptGallerySample(latest, historical: (0..<30).map(healthy) + [latest])
        check(coordinator.linkIsDown, "coordinator: newest sample link.up == false → linkIsDown")
        check(coordinator.currentJitter == nil,
              "coordinator: jitter is nil with no link (was the moving average of the healthy samples before it)")
        check(coordinator.effectiveLoss == nil, "coordinator: loss is nil with no link")
        equal(coordinator.currentStability, ConnectionStability.noLink, "coordinator: stability is 'No link'")
        coordinator.monitor.stop()   // keeps `latest`, as a dead monitor does
        equal(coordinator.currentHealth == .critical || !Defaults.monitoringEnabled, true,
              "coordinator: dot is critical with the monitor stopped (unless monitoring is switched off in prefs)")
        check(!coordinator.monitor.isRunning, "coordinator: monitor reads as not running")
        check(coordinator.linkIsDown, "coordinator: still down after the monitor stops")
        // And a recovered link goes back to normal.
        var up = healthy(1)
        up.ts = ISO8601DateFormatter().string(from: Date())
        coordinator.monitor.adoptGallerySample(up, historical: [up])
        check(!coordinator.linkIsDown, "coordinator: link back up → not down")
        check(coordinator.currentJitter != nil, "coordinator: jitter returns with the link")
    }

    // MARK: - Stale / misleading displays (docs/design/2026-10-08-stale-data-audit.md)

    private static let homeID = "ssid:home"
    private static let cafeID = "ssid:corner-cafe"

    /// A healthy, fresh, link-up sample on `network`, `ageS` seconds old.
    /// Built from the real link-down line, like `runNoLinkCoordinatorTests`.
    private static func liveSample(network: String?, ageS: TimeInterval = 0,
                                   rtt: Double? = 20, jitter: Double? = nil, loss: Double? = nil,
                                   cadenceS: Int? = 5, linkUp: Bool = true,
                                   paused: Bool = false, ip: String? = "198.51.100.7") -> MonitorSample? {
        guard var s = try? JSONDecoder().decode(MonitorSample.self, from: Data(linkDownLine.utf8)) else { return nil }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        s.ts = f.string(from: Date().addingTimeInterval(-ageS))
        s.network = .init(id: network.map { "wifi:ssid=\($0)" }, label: network, groupId: network)
        s.link = .init(up: linkUp, interface: linkUp ? "en0" : nil, type: "wifi", ip: "192.168.1.9",
                       gateway: "192.168.1.1", gatewayMAC: nil, ssid: nil, bssid: nil)
        s.jitterMs = jitter
        s.gateway = .init(lossPct: loss, rttAvgMs: rtt, rttJitterMs: nil)
        s.internet = .init(lossPct: loss, rttAvgMs: rtt, rttJitterMs: nil)
        s.publicInfo = ip.map { .init(ok: true, ip: $0, isp: "Live ISP", asn: nil, city: nil,
                                      country: "Brazil", countryISO: "BR", captivePortal: false) } ?? .init()
        s.status = .init(severity: "ok", measurement: "measured", rules: [], icmpFiltered: false,
                         degraded: false, paused: paused, cadenceS: cadenceS)
        return s
    }

    /// A scan result for `network`, finished `agoS` seconds ago, carrying
    /// loss and RTT figures and a public IP that are distinctly *its own*.
    private static func scanResult(network: String, agoS: TimeInterval) -> RunResult? {
        let json = """
        {"network":{"id":"wifi:ssid=\(network)","group_id":"\(network)"},
         "gateway":{"ip":"10.9.9.1","loss_pct":10,"rtt_avg_ms":3},
         "internet_latency":{"loss_pct":7,"rtt_avg_ms":6},
         "public":{"ip":"203.0.113.77","country":"Iceland","country_iso":"IS","isp":"Scan ISP"},
         "speedtest":{"down_mbps":480,"up_mbps":40}}
        """
        guard let snap = try? JSONDecoder().decode(RunSnapshot.self, from: Data(json.utf8)) else { return nil }
        let end = Date().addingTimeInterval(-agoS)
        return RunResult(snapshot: snap, rawJSON: json, exitCode: 0,
                         startedAt: end.addingTimeInterval(-60), finishedAt: end)
    }

    private static func storedDetail(network: String) -> RunDetail? {
        guard let r = scanResult(network: network, agoS: 3600),
              let data = """
              {"id":"stored-1","run":\(r.rawJSON),"context":{"network_id":"\(network)"}}
              """.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(RunDetail.self, from: data)
    }

    /// The audit's critical findings (#2b, #3, #4, #6, #13, #5), asserted on
    /// the coordinator the views read. Every case here describes a state the
    /// pre-fix code rendered wrongly: another network's run, speed test, flag,
    /// loss or RTT; an hour of cross-network jitter; a frozen monitor read as
    /// live; a sample from before a pause read as live.
    static func runStaleDataTests() {
        print("Stale data (scoping, freshness, jitter window)")

        // -- RunScope: the one predicate
        let plain: (String) -> String = { $0 }
        check(RunScope.isSameNetwork(run: homeID, live: homeID, canonical: plain), "same id → same network")
        check(!RunScope.isSameNetwork(run: homeID, live: cafeID, canonical: plain), "different ids → another network")
        check(RunScope.isSameNetwork(run: homeID, live: nil, canonical: plain),
              "no live network yet → the run is not provably wrong (cold launch keeps working)")
        check(RunScope.isSameNetwork(run: nil, live: cafeID, canonical: plain),
              "a run with no recorded network is not provably wrong")
        check(RunScope.isSameNetwork(run: homeID, live: cafeID, canonical: { _ in "merged" }),
              "ids the user has merged are one network")

        guard let homeRun5s = scanResult(network: homeID, agoS: 5),
              let homeRunOld = scanResult(network: homeID, agoS: 600),
              let homeStored = storedDetail(network: homeID),
              let atCafe = liveSample(network: cafeID),
              let atHome = liveSample(network: homeID),
              let atCafeNoRTT = liveSample(network: cafeID, rtt: nil, ip: nil) else {
            check(false, "stale-data fixtures decode"); return
        }

        // -- A: the one accessor
        let c = HopwatchCoordinator()
        c.monitor.adoptGallerySample(atCafeNoRTT, historical: [atCafeNoRTT])
        c.adoptSessionStateForTesting(latestRun: homeRun5s)
        check(c.currentNetworkRun == nil, "A: a scan from home is not offered while the monitor is on the café")
        check(c.currentRunResult == nil, "A: …so Home's check table, panels and findings get no run")
        check(c.reportSource == nil, "A: …and Home's report source is empty (\"Awaiting check\"), not the living room's report")
        check(c.currentNetworkRun?.snapshot.publicInfo.ip == nil && c.currentNetworkRun?.snapshot.publicInfo.countryISO == nil,
              "A: the public IP, flag and ISP chains get nothing from another network's run")
        check(c.effectiveLoss == nil,
              "A: effectiveLoss does not fall back to another network's scan (was 10%)")
        equal(c.currentStability, ConnectionStability.evaluate(rtt: nil, jitter: c.currentJitter, loss: c.effectiveLoss),
              "A: stability does not borrow another network's RTT")

        c.monitor.adoptGallerySample(atHome, historical: [atHome])
        c.adoptSessionStateForTesting(latestRun: homeRun5s)
        if let run = c.currentNetworkRun {
            check(run.isLive && run.age() >= 5 && run.age() < 15, "A: the same network's scan is offered, with its age (~5 s)")
        } else { check(false, "A: the same network's scan is offered") }
        var homeNoLoss = atHome; homeNoLoss.internet.lossPct = nil; homeNoLoss.gateway.lossPct = nil
        c.monitor.adoptGallerySample(homeNoLoss, historical: [homeNoLoss])
        check(c.effectiveLoss != nil, "A: a scan of this network from seconds ago may stand in for a missing live loss")
        c.adoptSessionStateForTesting(latestRun: homeRunOld)
        check(c.currentNetworkRun != nil && (c.currentNetworkRun?.age() ?? 0) >= 600,
              "A: a 10-minute-old scan of this network is still its report, with its age")
        check(c.effectiveLoss == nil,
              "A: …but is older than the staleness window, so it is not a measurement of the link now")

        c.adoptSessionStateForTesting(hydrated: homeStored)
        c.monitor.adoptGallerySample(atCafe, historical: [atCafe])
        check(c.currentNetworkRun == nil && c.currentRunResult == nil,
              "A: a hydrated report of home is not offered at the café")
        let cold = HopwatchCoordinator()
        cold.adoptSessionStateForTesting(hydrated: homeStored)
        check(cold.currentNetworkRun == nil,
              "A: an unconfirmed cold launch does not label a saved report current")

        // -- B: speed test
        let speed = RunSnapshot.Speedtest(downMbps: 480, upMbps: 40)
        c.adoptSessionStateForTesting(speed: speed, speedAt: Date(), speedNetwork: homeID)
        c.monitor.adoptGallerySample(atCafe, historical: [atCafe])
        check(c.currentSpeedTest == nil, "B: home's 480/40 is not shown at the café")
        c.monitor.adoptGallerySample(atHome, historical: [atHome])
        check(c.currentSpeedTest?.speed.downMbps == 480, "B: …and is shown at home")
        let fresh = HopwatchCoordinator()
        fresh.adoptSessionStateForTesting(speed: speed, speedAt: Date(), speedNetwork: homeID)
        check(fresh.currentSpeedTest == nil, "B: speed is withheld until the current network is confirmed")

        // Hydration reads the store scoped to a network, never "newest anywhere".
        let storedSpeedRuns = [
            HistoryDocument.Run(ts: "2026-10-01T10:00:00Z", networkID: homeID, runMode: "full",
                                metrics: ["speed_down_mbps": 480, "speed_up_mbps": 40])]
        func hydrate(_ id: String?, at network: String) -> HopwatchCoordinator {
            let co = HopwatchCoordinator()
            co.history.adoptRunsForTesting(storedSpeedRuns)
            // A run in memory keeps hydration from opening the CLI.
            co.adoptSessionStateForTesting(latestRun: scanResult(network: network, agoS: 1))
            var done = false
            Task { @MainActor in await co.hydrateFromHistoryIfNeeded(explicitNetworkID: id); done = true }
            spin(2.0, until: { done })
            return co
        }
        check(hydrate(cafeID, at: cafeID).latestSpeedTest == nil,
              "B: cold-launch hydration at the café does not adopt home's stored speed test")
        check(hydrate(homeID, at: homeID).latestSpeedTest?.downMbps == 480, "B: …but does adopt it at home")
        check(hydrate(nil, at: homeID).latestSpeedTest == nil,
              "B: with no network identified, hydration adopts no speed test at all")

        // -- C: jitter window
        let ramp = (0..<30).compactMap { i in
            liveSample(network: homeID, ageS: 400 - Double(i) * 10, rtt: 20 + Double((i * 37) % 23))
        }
        guard let cafeNow = liveSample(network: cafeID, ageS: 0, rtt: 30),
              let a = liveSample(network: cafeID, ageS: 200, rtt: 20),
              let b = liveSample(network: cafeID, ageS: 190, rtt: 90),
              let d1 = liveSample(network: cafeID, ageS: 1, rtt: 40),
              let d2 = liveSample(network: cafeID, ageS: 0, rtt: 43),
              let down = liveSample(network: cafeID, ageS: 3, rtt: 500, linkUp: false),
              let pausedS = liveSample(network: cafeID, ageS: 2, rtt: 500, paused: true) else {
            check(false, "jitter fixtures"); return
        }
        check(MonitorSeries.movingJitter(samples: ramp + [cafeNow]) == nil,
              "C: jitter ignores samples from another network (one sample left → nothing to average)")
        let windowed = MonitorSeries.movingJitter(samples: [a, b, d1, d2])
        check(windowed != nil && abs((windowed ?? 0) - 3.0) < 0.01,
              "C: jitter uses only samples within the window of the newest (3.0, not the 20→90 swing)")
        let j = MonitorSeries.movingJitter(samples: [down, pausedS, d1, d2])
        check(j != nil && abs((j ?? 0) - 3.0) < 0.01, "C: link-down and paused samples are not averaged in")
        let jc = HopwatchCoordinator()
        jc.monitor.adoptGallerySample(cafeNow, historical: ramp + [cafeNow])
        check(jc.currentJitter == nil, "C: coordinator.currentJitter is not the moving average of another network's hour")

        // -- D: the sample-age watchdog
        equal(SampleFreshness.window(cadenceS: 5), 25.0, "D: window is 3 cadences + 10 s margin (25 s at a 5 s cadence)")
        equal(SampleFreshness.window(cadenceS: nil), 25.0, "D: a sample with no cadence assumes the named default")
        check(!SampleFreshness.isStale(sampleAge: 24, cadenceS: 5, observing: true), "D: 24 s old is live")
        check(SampleFreshness.isStale(sampleAge: 26, cadenceS: 5, observing: true), "D: 26 s old is stale")
        check(!SampleFreshness.isStale(sampleAge: 600, cadenceS: 5, observing: false), "D: monitoring off/paused is never 'stale'")
        check(!SampleFreshness.isStale(sampleAge: 600, cadenceS: 5, observing: true, samplePaused: true),
              "D: a paused sample is not 'stale'")
        check(!SampleFreshness.isStale(sampleAge: nil, cadenceS: 5, observing: true), "D: no sample is 'not measured', not 'late'")
        check(!SampleFreshness.isStale(sampleAge: 100, cadenceS: 30, observing: true), "D: a slow cadence widens the window")

        func dot(stale: Bool, linkDown: Bool = false, paused: Bool = false, enabled: Bool = true,
                 running: Bool = true) -> Health {
            HealthResolver.resolve(.init(isScanning: false, monitoringEnabled: enabled,
                                         isPausedForAnyReason: paused, monitorRunning: running,
                                         sampleHealth: .healthy, runHealth: .healthy,
                                         linkDown: linkDown, sampleStale: stale))
        }
        equal(dot(stale: true), .warning, "D: a stale sample never reads green")
        equal(dot(stale: false), .healthy, "D: …and a fresh one still does")
        equal(dot(stale: true, linkDown: true), .critical, "D: a stale-looking no-link sample is still red")
        equal(dot(stale: true, paused: true), .paused, "D: paused still wins over stale")
        equal(dot(stale: true, enabled: false), .paused, "D: switched off still wins over stale")
        equal(StageResolver.resolve(inputs(sampleStale: true)), .notReporting, "D: stale → the card says the monitor is not reporting")
        equal(StageResolver.resolve(inputs(linkUp: false, sampleStale: true)), .noLink, "D: …but never masks no-link")
        equal(StageResolver.resolve(inputs(sampleStale: true, isPausedForAnyReason: true)), .paused(nil), "D: …nor the paused card")
        equal(StageResolver.resolve(inputs(sampleStale: true, isScanning: true)), .testing, "D: …nor a scan in progress")
        equal(StageResolver.resolve(inputs(sampleStale: false)), .healthy, "D: a fresh sample is unchanged")

        guard let old = liveSample(network: homeID, ageS: 120) else { check(false, "stale fixture"); return }
        let sc = HopwatchCoordinator()
        sc.monitor.adoptGallerySample(old, historical: [old])
        // These read the "monitoring is on" preference; the app default is on.
        let monitoring = Defaults.monitoringEnabled
        check(!monitoring || sc.latestSampleIsStale, "D: coordinator: a 2-minute-old sample is stale")
        check(!monitoring || sc.liveSample == nil, "D: coordinator: …and is not a live sample (ping/route cells read '—')")
        check(!monitoring || sc.currentHealth == .warning, "D: coordinator: …and the menu-bar dot is amber, not green")
        check(!monitoring || sc.currentJitter == nil, "D: coordinator: …and reports no jitter")
        check(!monitoring || sc.headline == StaleSampleCopy.subtitle, "D: coordinator: …and the headline says so")
        check(!sc.computeSampleIsStale(now: Date().addingTimeInterval(-120 + 5)),
              "D: coordinator: the same sample was live when it was 5 s old")
        if let downOld = liveSample(network: homeID, ageS: 60, linkUp: false) {
            sc.monitor.adoptGallerySample(downOld, historical: [downOld])
            check(sc.linkIsDown, "D: a minute-old link-down sample is still believed down")
            check(!monitoring || sc.currentHealth == .critical, "D: …and the stale watchdog does not mask it (dot stays red)")
        }
        sc.monitor.adoptGallerySample(old, historical: [old])
        sc.monitor.pause(reason: "verify")
        check(!sc.latestSampleIsStale, "D: a paused monitor is not 'stale' (it is meant to be quiet)")
        sc.monitor.resume(reason: "verify")

        // -- E: actual connection boundaries invalidate all old readings
        let ec = HopwatchCoordinator()
        ec.monitor.adoptGallerySample(atHome, historical: [atHome])
        check(ec.liveSample != nil || !monitoring, "E: a fresh sample is live")
        ec.monitor.pause(reason: "verify")
        ec.monitor.resume(reason: "verify")
        check(!ec.monitor.isAwaitingFirstSample && ec.liveSample != nil,
              "E: releasing a scan pause without a child does not invent a later boundary")
        ec.invalidateCurrentConnection()
        check(ec.monitor.isAwaitingFirstSample && ec.monitor.latest == nil,
              "E: a wake/network boundary discards the old connection sample")
        check(ec.liveSample == nil, "E: …so its readings are not live until a fresh sample arrives")
        check(!monitoring || ec.currentHealth != .healthy, "E: …and the dot is not green on a sample from before the boundary")
        check(ec.currentJitter == nil && ec.effectiveLoss == nil, "E: …and no jitter or loss is read from it")
        ec.monitor.adoptGallerySample(atHome, historical: [atHome])
        check(!ec.monitor.isAwaitingFirstSample && (ec.liveSample != nil || !monitoring), "E: a fresh sample clears the wait")
        ec.monitor.stop()
        check(ec.monitor.latest != nil && ec.liveSample == nil,
              "E: stop() keeps `latest` (no-link survives restarts) but it is no longer live")
        if let ancient = liveSample(network: homeID, ageS: 3600) {
            ec.monitor.adoptGallerySample(ancient, historical: [ancient])
            ec.monitor.stop()
            check(!ec.computeSampleIsStale(now: Date()), "E: a monitor that has only just restarted has not had time to be late")
        }
        print("")
    }

    /// A real `--monitor` line captured with no default route: every
    /// measurement null, `status.measurement` "link-down", rule N1, and
    /// `link.type` still "wired" (the CLI's default when there is no
    /// interface to ask).
    /// `helpers/monitor_sample.py` output for a link-down cycle with `link.offline` populated.
    static let offlineLine = #"{"schema":2,"version":"1.15.1","ts":"2026-10-12T10:01:00Z","seq":3,"gap_s":null,"refreshed":[],"link":{"up":false,"interface":null,"type":"wifi","ip":null,"gateway":null,"gateway_mac":null,"ssid":null,"bssid":null,"offline":{"reason":"wifi-not-joined","reason_label":"Not connected","down_since":"2026-10-12T10:00:00Z","down_duration_s":60,"last_network":"Home","precursor":"router-unreachable","precursor_summary":"Your router stopped responding right before Wi-Fi dropped, which usually means it restarted."}},"network":{"id":null,"label":null,"group_id":null},"vpn":{"active":false,"type":null,"name":null},"gateway":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"internet":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"jitter_ms":null,"wifi":{"rssi":null,"noise":null,"snr":null,"channel":null},"dns":{"ok":null,"resolver":null,"elapsed_ms":null,"local_fail":null,"local":null},"tcp":{"any_ok":null,"targets":[]},"public":{"ok":null,"ip":null,"isp":null,"asn":null,"city":null,"country":null,"country_iso":null,"captive_portal":null},"status":{"severity":"ok","rules":["N1","WJ-1"],"measurement":"unknown","icmp_filtered":false,"degraded":false,"paused":false,"cadence_s":null,"auto_reconnect":null,"carry":null,"carry_network":"Home"}}"#
    /// The same, as a restarted monitor emits it when the hand-over was refused: its own
    /// duration, no `last_network`, no precursor, no summary.
    static let offlineRestartedLine = #"{"schema":2,"version":"1.15.1","ts":"2026-10-12T10:01:00Z","seq":1,"gap_s":null,"refreshed":[],"link":{"up":false,"interface":null,"type":null,"ip":null,"gateway":null,"gateway_mac":null,"ssid":null,"bssid":null,"offline":{"reason":"wifi-not-joined","reason_label":"Not connected","down_since":"2026-10-12T10:00:50Z","down_duration_s":10,"last_network":null,"precursor":null,"precursor_summary":null}},"network":{"id":null,"label":null,"group_id":null},"vpn":{"active":false,"type":null,"name":null},"gateway":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"internet":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"jitter_ms":null,"wifi":null,"dns":{"ok":null,"resolver":null,"elapsed_ms":null,"local_fail":null,"local":null},"tcp":{"any_ok":null,"targets":[]},"public":{"ok":null,"ip":null,"isp":null,"asn":null,"city":null,"country":null,"country_iso":null,"captive_portal":null},"status":{"severity":"ok","rules":["N1"],"measurement":"unknown","icmp_filtered":false,"degraded":false,"paused":false,"cadence_s":null,"auto_reconnect":null,"carry":null,"carry_network":null}}"#
    /// The same outage as a restarted monitor emits it when the hand-over worked: the original
    /// `down_since`, the carried precursor and its sentence, and the name the app handed back.
    static let offlineRestartedKeptLine = #"{"schema":2,"version":"1.15.1","ts":"2026-10-12T10:01:00Z","seq":2,"gap_s":null,"refreshed":[],"link":{"up":false,"interface":null,"type":null,"ip":null,"gateway":null,"gateway_mac":null,"ssid":null,"bssid":null,"offline":{"reason":"wifi-not-joined","reason_label":"Not connected","down_since":"2026-10-12T10:00:00Z","down_duration_s":60,"last_network":"Home","precursor":"router-unreachable","precursor_summary":"Your router stopped responding right before your connection dropped, which usually means it restarted."}},"network":{"id":null,"label":null,"group_id":null},"vpn":{"active":false,"type":null,"name":null},"gateway":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"internet":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"jitter_ms":null,"wifi":null,"dns":{"ok":null,"resolver":null,"elapsed_ms":null,"local_fail":null,"local":null},"tcp":{"any_ok":null,"targets":[]},"public":{"ok":null,"ip":null,"isp":null,"asn":null,"city":null,"country":null,"country_iso":null,"captive_portal":null},"status":{"severity":"ok","rules":["N1","WJ-1"],"measurement":"unknown","icmp_filtered":false,"degraded":false,"paused":false,"cadence_s":null,"auto_reconnect":null,"carry":null,"carry_network":"Home"}}"#
    /// A router-unreachable precursor while DH-3 fires: the CLI withholds the sentence.
    static let offlineDH3Line = #"{"schema":2,"version":"1.15.1","ts":"2026-10-12T10:01:00Z","seq":4,"gap_s":null,"refreshed":[],"link":{"up":false,"interface":null,"type":"wifi","ip":null,"gateway":null,"gateway_mac":null,"ssid":null,"bssid":null,"offline":{"reason":"wifi-not-joined","reason_label":"Not connected","down_since":"2026-10-12T10:00:00Z","down_duration_s":75,"last_network":"Home","precursor":"router-unreachable","precursor_summary":null}},"network":{"id":null,"label":null,"group_id":null},"vpn":{"active":false,"type":null,"name":null},"gateway":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"internet":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"jitter_ms":null,"wifi":{"rssi":null,"noise":null,"snr":null,"channel":null},"dns":{"ok":null,"resolver":null,"elapsed_ms":null,"local_fail":null,"local":null},"tcp":{"any_ok":null,"targets":[]},"public":{"ok":null,"ip":null,"isp":null,"asn":null,"city":null,"country":null,"country_iso":null,"captive_portal":null},"status":{"severity":"ok","rules":["N1","DH-3"],"measurement":"unknown","icmp_filtered":false,"degraded":false,"paused":false,"cadence_s":null,"auto_reconnect":null,"carry":null,"carry_network":"Home"}}"#
    /// The internet-unreachable precursor: the CLI has no sentence for it.
    static let offlineInternetLine = #"{"schema":2,"version":"1.15.1","ts":"2026-10-12T10:01:00Z","seq":5,"gap_s":null,"refreshed":[],"link":{"up":false,"interface":null,"type":"wifi","ip":null,"gateway":null,"gateway_mac":null,"ssid":null,"bssid":null,"offline":{"reason":"wifi-not-joined","reason_label":"Not connected","down_since":"2026-10-12T10:00:00Z","down_duration_s":60,"last_network":"Home","precursor":"internet-unreachable","precursor_summary":null}},"network":{"id":null,"label":null,"group_id":null},"vpn":{"active":false,"type":null,"name":null},"gateway":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"internet":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"jitter_ms":null,"wifi":{"rssi":null,"noise":null,"snr":null,"channel":null},"dns":{"ok":null,"resolver":null,"elapsed_ms":null,"local_fail":null,"local":null},"tcp":{"any_ok":null,"targets":[]},"public":{"ok":null,"ip":null,"isp":null,"asn":null,"city":null,"country":null,"country_iso":null,"captive_portal":null},"status":{"severity":"ok","rules":["N1","WJ-1"],"measurement":"unknown","icmp_filtered":false,"degraded":false,"paused":false,"cadence_s":null,"auto_reconnect":null,"carry":null,"carry_network":"Home"}}"#
    /// A wired link lost with the router quiet just before: the sentence names the wired
    /// connection, there is no reason caption, and no `last_network` (a wired label is not a name).
    static let offlineWiredLine = #"{"schema":2,"version":"1.15.1","ts":"2026-10-12T10:01:00Z","seq":6,"gap_s":null,"refreshed":[],"link":{"up":false,"interface":null,"type":"wired","ip":null,"gateway":null,"gateway_mac":null,"ssid":null,"bssid":null,"offline":{"reason":"wifi-not-joined","reason_label":null,"down_since":"2026-10-12T10:00:00Z","down_duration_s":60,"last_network":null,"precursor":"router-unreachable","precursor_summary":"Your router stopped responding right before the wired connection dropped, which usually means it restarted."}},"network":{"id":null,"label":null,"group_id":null},"vpn":{"active":false,"type":null,"name":null},"gateway":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"internet":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"jitter_ms":null,"wifi":null,"dns":{"ok":null,"resolver":null,"elapsed_ms":null,"local_fail":null,"local":null},"tcp":{"any_ok":null,"targets":[]},"public":{"ok":null,"ip":null,"isp":null,"asn":null,"city":null,"country":null,"country_iso":null,"captive_portal":null},"status":{"severity":"ok","rules":["N1"],"measurement":"unknown","icmp_filtered":false,"degraded":false,"paused":false,"cadence_s":null,"auto_reconnect":null,"carry":null,"carry_network":null}}"#

    static let linkDownLine = #"{"schema":2,"version":"1.13.0","ts":"2026-10-08T17:43:46Z","seq":1,"gap_s":null,"refreshed":["fast"],"link":{"up":false,"interface":null,"type":"wired","ip":null,"gateway":null,"gateway_mac":null,"ssid":null,"bssid":null},"network":{"id":null,"label":"unknown network","group_id":null},"vpn":{"active":false,"type":null,"name":null},"gateway":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"internet":{"loss_pct":null,"rtt_avg_ms":null,"rtt_jitter_ms":null},"jitter_ms":null,"wifi":null,"dns":{"ok":null,"resolver":null,"elapsed_ms":null,"local_fail":null,"local":null},"tcp":{"any_ok":null,"targets":[]},"public":{"ok":null,"ip":null,"isp":null,"asn":null,"city":null,"country":null,"country_iso":null,"captive_portal":null},"status":{"severity":"critical","rules":["N1"],"measurement":"link-down","icmp_filtered":false,"degraded":true,"paused":false,"cadence_s":5}}"#

    private static func spin(_ seconds: Double, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end && !done() {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
    }

    /// The mechanism that leaves `isRunning` false after a link drop.
    ///
    /// The real monitor installs its SIGALRM trap only inside `monitor_run`,
    /// after the bash 5 re-exec and sourcing lib/; until then SIGALRM's
    /// default disposition kills it (measured against bin/hopwatch: exit 142
    /// when signalled within ~30 ms of spawn). `forceRefresh()` — called from
    /// every CoreWLAN callback — used to signal unconditionally. The stand-in
    /// child below has the same shape: no trap for 0.6 s, then a trap that
    /// records delivery, then link-down samples.
    static func runForceRefreshTests() {
        let dir = NSTemporaryDirectory() + "hopwatch-verify-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let script = dir + "/fake-monitor"
        let flag = dir + "/alrm-seen"
        let body = """
        #!/bin/bash
        parent=$PPID
        sleep 0.6
        trap 'echo seen > "\(flag)"' ALRM
        while kill -0 "$parent" 2>/dev/null; do
          printf '%s\\n' '\(linkDownLine)'
          sleep 0.25 & wait $!
        done
        """
        try? body.write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)
        defer { try? FileManager.default.removeItem(atPath: dir) }

        let stream = MonitorStream()
        stream.useBinaryForTesting(script)
        stream.start()
        spin(1.0, until: { stream.isRunning })
        check(stream.isRunning, "stand-in monitor child started")
        // A link drop: CoreWLAN callbacks land while the child is still
        // starting (here: well inside its 0.6 s trap-less window).
        stream.forceRefresh()
        stream.forceRefresh()
        // Watched continuously, not read once at the end: a killed child is
        // restarted by `scheduleRestart` after its backoff, so a single
        // late read of `isRunning` can see the replacement and miss the
        // stretch where the dot read "monitor dead".
        var sawStopped = false
        spin(2.5, until: {
            if !stream.isRunning { sawStopped = true }
            return FileManager.default.fileExists(atPath: flag)
        })
        check(!sawStopped,
              "forceRefresh during child start-up does not kill the monitor (isRunning never drops)")
        check(!stream.isAwaitingFirstSample, "a real sample from the child ends the wait for a first sample")
        check(stream.latest != nil, "the link-down line decodes into a sample")
        check(stream.latest?.link.up == false, "decoded sample says link.up == false")
        equal(stream.latest?.health ?? .healthy, .critical, "a link-down sample's own health is critical")
        check(FileManager.default.fileExists(atPath: flag),
              "the refresh was deferred, not dropped: delivered once the child proved its traps")
        stream.stop()
        check(stream.isAwaitingFirstSample && stream.latest != nil,
              "stop() keeps the last sample but marks it as awaiting a fresh one")
    }

    // MARK: - Monitor carry across restarts

    /// The app restarts the monitor on every network event, and a Wi-Fi drop
    /// is one. What the monitor knew (`status.carry`) has to cross that
    /// restart or its automatic-reconnect decision can never see the router
    /// go quiet before the drop. The app's whole part is to keep the newest
    /// record verbatim and hand it to the next process, so that is all this
    /// asserts — what the monitor does with it is pinned in
    /// tests/test_monitor.bats. The stand-in child records the environment
    /// it was started with.
    static func runMonitorCarryTests() {
        print("Monitor carry across restarts")
        let dir = NSTemporaryDirectory() + "hopwatch-verify-carry-\(getpid())"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let script = dir + "/fake-monitor"
        let seen = dir + "/seen"
        let carry = "v2:1700000000:0:0:1699999990:0:0:0:0:0:0:0:0:0:0:0"
        // A name with the characters a shell or a JSON string would object
        // to: it must cross unchanged.
        let lastNet = "Cafe \"Bob\": 5G é"
        let line = linkDownLine.replacingOccurrences(
            of: #""cadence_s":5}"#,
            with: #""cadence_s":5,"carry":"\#(carry)","carry_network":"Cafe \"Bob\": 5G é"}"#)
        let body = """
        #!/bin/bash
        parent=$PPID
        printf '%s|%s\\n' "${HOPWATCH_MONITOR_CARRY-unset}" "${HOPWATCH_MONITOR_LAST_NETWORK-unset}" >> "\(seen)"
        while kill -0 "$parent" 2>/dev/null; do
          printf '%s\\n' '\(line)'
          sleep 0.25 & wait $!
        done
        """
        try? body.write(toFile: script, atomically: true, encoding: .utf8)
        chmod(script, 0o755)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        func starts() -> [String] {
            ((try? String(contentsOfFile: seen, encoding: .utf8)) ?? "")
                .split(separator: "\n").map(String.init)
        }

        let stream = MonitorStream()
        stream.useBinaryForTesting(script)
        stream.start()
        spin(3.0, until: { stream.monitorCarry != nil })
        equal(starts(), ["unset|unset"], "a first start has nothing to carry")
        equal(stream.monitorCarry, carry, "the newest sample's record is kept verbatim")
        check(stream.latest?.status.carry == carry, "and decodes from status.carry")
        equal(stream.monitorLastNetwork, lastNet, "the newest sample's last-network name is kept verbatim")

        stream.restart()
        spin(3.0, until: { starts().count >= 2 })
        equal(starts(), ["unset|unset", "\(carry)|\(lastNet)"],
              "restart() hands the record and the name, unread and unchanged, to the next process")
        equal(stream.monitorCarry, carry, "and keeps the record while the new process starts up")
        equal(stream.monitorLastNetwork, lastNet, "and the name")

        stream.stop()
        equal(stream.monitorCarry, nil, "stopping monitoring is a clean slate")
        equal(stream.monitorLastNetwork, nil, "…for the name too")
        stream.start()
        spin(3.0, until: { starts().count >= 3 })
        equal(starts().last, "unset|unset", "a start after a stop carries nothing")
        stream.stop()
        print("")
    }

    // MARK: - Alert attribution

    /// An alert stores the rules that *fired*, not the whole set it listens
    /// for. Getting this wrong is invisible in the UI right up until it
    /// isn't: `internet-degraded` listens for L1 (critical) and L2 (warn),
    /// so storing the listen-set made every moderate-loss episode rank and
    /// read as a severe one.
    static func runAlertAttributionTests() {
        print("Alert attribution")
        guard let degraded = AlertDefinition.byID("internet-degraded") else {
            check(false, "internet-degraded definition exists"); return
        }
        check(degraded.rules.isSuperset(of: ["L1", "L2"]),
              "internet-degraded listens for both L1 and L2")

        // What `AlertEngine.evaluate(sample:)` now computes.
        let firing = degraded.rules.intersection(Set(["L2"]))
        equal(firing, ["L2"], "an L2-only sample fires L2, not the listen-set")
        equal(firing.sorted().first, "L2",
              "the timeline records the rule that fired, not Set.first of the listen-set")

        let snapshot = StageResolver.AlertSnapshot(
            title: degraded.title, body: "", raisedAt: Date(), rules: firing,
            severityRank: NetdiagCoordinator.severityRank("warn"))
        equal(snapshot.severityRank, 2, "an L2-only alert ranks warn, not critical")

        // The duplicate the dropdown's timeline now filters: the event an
        // alert writes carries the alert's own title verbatim, which is
        // also what the stage card renders.
        equal(degraded.title, snapshot.title,
              "the alert event's summary is the very string the stage card shows")
        print("")
    }

    // MARK: - Alert body settling

    /// Test double for what `NetdiagCoordinator` is to the engine: a clock,
    /// a scan that either starts or does not, and a record of both.
    @MainActor
    private final class AlertRig {
        let engine: AlertEngine
        var t = Date(timeIntervalSince1970: 1_700_000_000)
        var scanStarts: Bool
        var scansRequested = 0
        /// The definitions `onAlertFired` was called for. That callback is
        /// where the coordinator writes the event log's "alert" entry, so
        /// one call is one entry.
        var firedAlerts: [String] = []
        var posts: [String] = []
        /// Every post in full, for the checks that care what was said and
        /// whether it was allowed to make a sound.
        var details: [(id: String, title: String, body: String, silent: Bool)] = []
        var catalog: RulesCatalog?

        init(catalog: RulesCatalog?, scanStarts: Bool) {
            self.catalog = catalog
            self.scanStarts = scanStarts
            let manager = NotificationManager()
            manager.setAuthorizedForTesting(true)
            engine = AlertEngine(notificationManager: manager)
            manager.onPostNotification = { [unowned self] id, title, body, silent in
                posts.append(id)
                details.append((id, title, body, silent))
            }
            manager.onRemoveNotification = { _ in }
            engine.now = { [unowned self] in t }
            engine.severityRank = { [unowned self] id in
                NetdiagCoordinator.severityRank(self.catalog?[id]?.severity)
            }
            engine.ruleText = { [unowned self] id in self.catalog?[id]?.blurb }
            engine.onAlertFired = { [unowned self] def, _ in
                firedAlerts.append(def.id)
                scansRequested += 1
                return scanStarts
            }
        }

        /// Hold `rules` on the monitor long enough to clear the alert's
        /// dwell (the longest of the live alerts' is 30 s).
        func raise(_ rules: [String]) {
            var s = MonitorSample()
            s.status.rules = rules
            engine.evaluate(sample: s)
            t = t.addingTimeInterval(40)
            engine.evaluate(sample: s)
        }

        func clear() {
            engine.evaluate(sample: MonitorSample())
            t = t.addingTimeInterval(40)
        }

        func land(_ diagnosis: [(rule: String, severity: String, summary: String)]) {
            var run = RunSnapshot()
            run.diagnosis = diagnosis.map {
                RunSnapshot.Diagnosis(severity: $0.severity, rule: $0.rule, summary: $0.summary)
            }
            // As in production: a run lands while its own scan's flag is
            // still up (the coordinator clears it only in its task's tail).
            engine.scanInProgress = true
            engine.evaluate(run: run)
            engine.scanInProgress = false
        }

        func body(_ id: String = "wifi-unstable") -> String? { engine.active[id]?.body }
    }

    /// `HistoryStore.load()` against a stand-in CLI that answers `--history`
    /// after a second. The launch load is still in flight when the dropdown
    /// opens a second load and then closes (cancelling it): the first must
    /// still publish, with no error, or hydration runs on an empty document.
    private static func runHistoryLoadOverlapTests() {
        print("History load overlap")
        let dir = NSTemporaryDirectory() + "hopwatch-verify-\(UUID().uuidString)"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let shim = dir + "/hopwatch"
        let script = """
        #!/bin/sh
        case "$1" in
          --capabilities) echo '{"schema":1,"version":"0","features":["history","show","monitor","progress","share"]}' ;;
          --history*) sleep 1; echo '{"schema":2,"metrics":[],"counts":{"records_read":7,"duplicates_dropped":0,"redacted_dropped":0,"unparseable_dropped":0,"runs":0,"networks":0},"networks":[],"runs":[]}' ;;
          *) exit 3 ;;
        esac
        """
        guard (try? script.write(toFile: shim, atomically: true, encoding: .utf8)) != nil else {
            check(false, "history overlap: shim written"); return
        }
        _ = try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: shim)
        let saved = Defaults.binaryPath
        Defaults.binaryPath = shim
        defer { Defaults.binaryPath = saved }

        let store = HistoryStore()
        let a = Task { @MainActor in await store.load() }
        spin(0.4)
        let b = Task { @MainActor in await store.load() }
        spin(0.3)
        b.cancel()
        spin(6.0, until: { store.document.counts.recordsRead == 7 && !store.isLoading })
        _ = a
        equal(store.document.counts.recordsRead, 7,
              "the earlier load still publishes when a later load is cancelled")
        check(store.lastError == nil,
              "a cancelled load is not reported as an error (\(store.lastError ?? "none"))")
        check(!store.isLoading, "isLoading settles once every load has ended")
        print("")
    }

    /// A banner may say it is checking only while a check is. Every path by
    /// which the check stops being pending — landing without a matching
    /// rule, never starting, failing — must replace the holding line with
    /// the CLI's own text for the rule that fired, and a later scan that
    /// does carry a matching sentence must still beat it.
    static func runAlertSettleTests() {
        print("Alert banner settling")
        guard let def = AlertDefinition.byID("wifi-unstable") else {
            check(false, "wifi-unstable definition exists"); return
        }
        let interim = def.interimBody
        let catalog = stubCatalog([
            ("G1", "critical", "BLURB-G1"), ("G2", "warn", "BLURB-G2"),
            ("G3", "info", "BLURB-G3"), ("W5", "warn", "BLURB-W5"),
        ])

        // (e) A scan that is genuinely pending keeps the holding line.
        let pending = AlertRig(catalog: catalog, scanStarts: true)
        pending.raise(["G2"])
        equal(pending.scansRequested, 1, "a live alert asks for a scan once")
        equal(pending.body(), interim, "while its scan is pending the banner says it is checking")
        pending.t = pending.t.addingTimeInterval(600)
        pending.engine.evaluate(sample: { var s = MonitorSample(); s.status.rules = ["G2"]; return s }())
        equal(pending.body(), interim, "and a fresh sample alone does not settle it")

        // (a) The scan lands and reports a rule this alert does not
        // listen for — the observed W5-instead-of-G2 case.
        pending.land([("W5", "warn", "SUMMARY-W5")])
        equal(pending.body(), "BLURB-G2",
              "a scan landing with no matching rule settles to the catalog's text for the rule that fired")
        check(pending.body() != interim, "the holding line is gone once the scan has landed")

        // (d) A later scan that carries a matching sentence still upgrades it.
        pending.land([("G2", "warn", "SUMMARY-G2")])
        equal(pending.body(), "SUMMARY-G2", "a later matching scan upgrades the settled alert to the CLI's summary")
        pending.land([("G2", "warn", "SUMMARY-G2-AGAIN")])
        equal(pending.body(), "SUMMARY-G2", "an already-enriched alert is not rewritten by every later scan")

        // Several rules fired: the worst by the catalog's severity wins,
        // whatever order the Set happens to iterate in.
        let multi = AlertRig(catalog: catalog, scanStarts: true)
        multi.raise(["G3", "G1"])
        multi.land([("W5", "warn", "SUMMARY-W5")])
        equal(multi.body(), "BLURB-G1", "with several rules fired the most severe one's text is used")

        // (c) The scan never started (auto-scan off, loop guard).
        let declined = AlertRig(catalog: catalog, scanStarts: false)
        declined.raise(["G2"])
        equal(declined.body(), "BLURB-G2", "a declined scan never shows the holding line")

        // (c) The scan started and then failed or was cancelled.
        let failed = AlertRig(catalog: catalog, scanStarts: true)
        failed.raise(["G2"])
        equal(failed.body(), interim, "before the failure the banner is still checking")
        failed.engine.scanEnded()
        equal(failed.body(), "BLURB-G2", "a failed or cancelled scan settles the banner")
        failed.land([("G2", "warn", "SUMMARY-G2")])
        equal(failed.body(), "SUMMARY-G2", "and a later matching scan still upgrades it")

        // (b) Raised again inside the cooldown: no notification, no scan —
        // and so nothing for a holding line to wait for.
        let cooled = AlertRig(catalog: catalog, scanStarts: true)
        cooled.raise(["G2"])
        cooled.land([("W5", "warn", "SUMMARY-W5")])
        cooled.clear()
        cooled.raise(["G2"])
        check(cooled.engine.active["wifi-unstable"] != nil, "the alert is raised again inside its cooldown")
        equal(cooled.scansRequested, 1, "the cooldown raise starts no scan")
        equal(cooled.body(), "BLURB-G2", "a cooldown raise never shows the holding line")

        // The catalog not having loaded yet: settle on something that is
        // not the holding line, then take the catalog's text once it lands.
        let early = AlertRig(catalog: nil, scanStarts: false)
        early.raise(["G2"])
        check(early.body() != interim && early.body()?.isEmpty == false,
              "with no catalog yet the settled banner is neither the holding line nor empty")
        early.catalog = catalog
        early.engine.evaluate(sample: { var s = MonitorSample(); s.status.rules = ["G2"]; return s }())
        equal(early.body(), "BLURB-G2", "the catalog arriving upgrades a settled banner on the next sample")

        // Event-driven alerts have no rule to look up, and their text was
        // never a promise of a check: settling must leave it alone.
        guard let captive = AlertDefinition.byID("captive-portal") else {
            check(false, "captive-portal definition exists"); return
        }
        let event = AlertRig(catalog: catalog, scanStarts: true)
        var portal = MonitorSample()
        portal.publicInfo.captivePortal = true
        event.engine.evaluate(sample: portal)
        event.t = event.t.addingTimeInterval(40)
        event.engine.evaluate(sample: portal)
        equal(event.body("captive-portal"), captive.interimBody, "an event-driven alert shows its own line")
        event.engine.scanEnded()
        event.land([("W5", "warn", "SUMMARY-W5")])
        equal(event.body("captive-portal"), captive.interimBody,
              "and neither a landed nor an ended scan rewrites it")

        // A scan-only alert is raised from the run, which lands while the
        // scan's own flag is still set; that flag must not swallow it.
        let scanOnly = AlertRig(catalog: catalog, scanStarts: true)
        scanOnly.land([("NT-1", "warn", "SUMMARY-NT1")])
        check(scanOnly.engine.active["clock-drift"] != nil,
              "a scan-only alert (clock-drift) is raised by the run that lands mid-scan")
        print("")
    }

    // MARK: - Event-driven alerts and dwell

    /// `vpn-dropped` and `different-network` are raised by a *transition*
    /// (VPN up→down, gateway MAC changing under one SSID), which is visible
    /// in exactly one monitor sample. Their dwell asks for the condition to
    /// hold continuously, so a dwell measured against the transition alone
    /// restarts on the very next sample and never elapses: the alerts could
    /// not fire at all. The rule is that a transition *starts* a wait, and
    /// the alert fires if the new state is still the state after the dwell
    /// and is dropped if it reverted first.
    ///
    /// Samples arrive every `every` seconds here, which is the monitor's
    /// slow tier. The clock is the rig's, so none of this waits for real.
    static func runEventAlertDwellTests() {
        print("Event-driven alerts (dwell on a transition)")
        guard let vpnDef = AlertDefinition.byID("vpn-dropped"),
              let netDef = AlertDefinition.byID("different-network"),
              let ipDef = AlertDefinition.byID("public-ip-changed") else {
            check(false, "event-driven definitions exist"); return
        }
        let every: TimeInterval = 5

        func vpn(_ up: Bool) -> MonitorSample {
            var s = MonitorSample(); s.vpn.active = up; return s
        }
        func gateway(_ mac: String?, ssid: String? = "HomeWiFi") -> MonitorSample {
            var s = MonitorSample(); s.link.ssid = ssid; s.link.gatewayMAC = mac; return s
        }
        func addr(_ ip: String) -> MonitorSample {
            var s = MonitorSample(); s.publicInfo.ip = ip; return s
        }
        /// One monitor cycle: evaluate at the rig's clock, then let it advance.
        func tick(_ rig: AlertRig, _ s: MonitorSample, times n: Int = 1) {
            for _ in 0..<n { rig.engine.evaluate(sample: s); rig.t = rig.t.addingTimeInterval(every) }
        }
        func fired(_ rig: AlertRig, _ id: String) -> Int { rig.posts.filter { $0 == "netdiag.\(id)" }.count }
        func resolved(_ rig: AlertRig, _ id: String) -> Int { rig.posts.filter { $0 == "netdiag.\(id).resolved" }.count }
        func isActive(_ rig: AlertRig, _ id: String) -> Bool { rig.engine.active[id] != nil }

        // ── vpn-dropped ──────────────────────────────────────────────
        // The new state persists: down seen at t0, still down at t0+dwell.
        let drop = AlertRig(catalog: nil, scanStarts: true)
        tick(drop, vpn(true), times: 3)
        tick(drop, vpn(false))                       // t0: the transition sample
        check(!isActive(drop, "vpn-dropped"), "a VPN drop does not fire on the transition sample alone")
        tick(drop, vpn(false))                       // t0 + 5 s
        check(!isActive(drop, "vpn-dropped"), "still inside the \(Int(vpnDef.dwell)) s dwell, nothing yet")
        tick(drop, vpn(false))                       // t0 + 10 s
        check(isActive(drop, "vpn-dropped"), "a VPN that stays down for the dwell raises the alert")
        equal(fired(drop, "vpn-dropped"), 1, "and notifies exactly once")
        equal(drop.scansRequested, 1, "and asks for one scan")
        tick(drop, vpn(false), times: 12)
        equal(fired(drop, "vpn-dropped"), 1, "a VPN that stays down does not notify again on later samples")
        equal(drop.scansRequested, 1, "or scan again")
        check(isActive(drop, "vpn-dropped"), "the alert stays raised while the VPN is still down")

        // It clears when the VPN returns, and says so.
        tick(drop, vpn(true))
        check(!isActive(drop, "vpn-dropped"), "the alert clears when the VPN comes back")
        equal(resolved(drop, "vpn-dropped"), 1, "and a resolved notice is posted, since the drop was announced")

        // Dropped again inside the cooldown: raised, but no second
        // notification and no second scan.
        tick(drop, vpn(false), times: 3)
        check(isActive(drop, "vpn-dropped"), "a second drop that persists is raised again")
        equal(drop.scansRequested, 1, "inside the cooldown it starts no scan")
        // And once the cooldown has passed, it is a fresh notification.
        tick(drop, vpn(true))
        drop.t = drop.t.addingTimeInterval(vpnDef.cooldown)
        tick(drop, vpn(false), times: 3)
        equal(drop.scansRequested, 2, "after the cooldown a persisting drop is announced afresh")

        // The state reverts inside the dwell: a blip, not an alert.
        let blip = AlertRig(catalog: nil, scanStarts: true)
        tick(blip, vpn(true), times: 3)
        tick(blip, vpn(false))                       // t0
        tick(blip, vpn(true))                        // t0 + 5 s: back before the dwell
        tick(blip, vpn(true), times: 6)
        check(!isActive(blip, "vpn-dropped"), "a VPN that reconnects inside the dwell never raises the alert")
        equal(fired(blip, "vpn-dropped"), 0, "and posts nothing")
        equal(resolved(blip, "vpn-dropped"), 0, "not even a resolved notice for something never announced")
        // The wait is dropped, not remembered: a later, real drop starts a
        // fresh dwell instead of inheriting the blip's elapsed time.
        tick(blip, vpn(false))
        tick(blip, vpn(false))
        check(!isActive(blip, "vpn-dropped"), "a later drop starts its own dwell rather than inheriting the blip's")
        tick(blip, vpn(false))
        check(isActive(blip, "vpn-dropped"), "and fires when that one persists")

        // A VPN that was never up has nothing to drop.
        let never = AlertRig(catalog: nil, scanStarts: true)
        tick(never, vpn(false), times: 10)
        check(!isActive(never, "vpn-dropped"), "no VPN ever seen up means no VPN-dropped alert")

        // The network-just-changed grace period holds the alert rather
        // than swallowing it: NWPathMonitor reports a VPN coming or going
        // as a path change, which opens that window at the same moment.
        let held = AlertRig(catalog: nil, scanStarts: true)
        var inGrace = true
        held.engine.inNetworkGracePeriod = { inGrace }
        tick(held, vpn(true), times: 3)
        tick(held, vpn(false), times: 8)             // 40 s, all inside the grace window
        check(!isActive(held, "vpn-dropped"), "nothing fires while the grace period is open")
        inGrace = false
        tick(held, vpn(false))
        check(!isActive(held, "vpn-dropped"), "the dwell starts when the grace period lifts, not before")
        tick(held, vpn(false), times: 2)
        check(isActive(held, "vpn-dropped"), "a drop that outlasts the grace period and the dwell is still raised")
        equal(fired(held, "vpn-dropped"), 1, "once")

        // ── different-network ────────────────────────────────────────
        let swap = AlertRig(catalog: nil, scanStarts: true)
        tick(swap, gateway("aa:aa"), times: 3)
        tick(swap, gateway("bb:bb"))                 // t0: a different router, same name
        check(!isActive(swap, "different-network"), "a changed gateway does not fire on the transition sample alone")
        tick(swap, gateway("bb:bb"), times: 5)       // t0 + 25 s
        check(!isActive(swap, "different-network"), "still inside the \(Int(netDef.dwell)) s dwell, nothing yet")
        tick(swap, gateway("bb:bb"))                 // t0 + 30 s
        check(isActive(swap, "different-network"), "a gateway that stays changed for the dwell raises the alert")
        equal(fired(swap, "different-network"), 1, "and notifies exactly once")
        tick(swap, gateway("bb:bb"), times: 12)
        equal(fired(swap, "different-network"), 1, "later samples on the new router do not notify again")
        check(isActive(swap, "different-network"), "the alert stays raised while the new router is still the one in use")
        tick(swap, gateway("aa:aa"))
        check(!isActive(swap, "different-network"), "the alert clears when the familiar router is back")
        equal(resolved(swap, "different-network"), 0, "with no resolved notice, because the definition says it does not resolve")

        let flip = AlertRig(catalog: nil, scanStarts: true)
        tick(flip, gateway("aa:aa"), times: 3)
        tick(flip, gateway("bb:bb"), times: 3)       // 10 s on the other router
        tick(flip, gateway("aa:aa"), times: 10)      // and back, inside the dwell
        check(!isActive(flip, "different-network"), "a gateway that flips back inside the dwell never raises the alert")
        equal(fired(flip, "different-network"), 0, "and posts nothing")

        let moved = AlertRig(catalog: nil, scanStarts: true)
        tick(moved, gateway("aa:aa"), times: 3)
        tick(moved, gateway("bb:bb"), times: 3)
        tick(moved, gateway("cc:cc", ssid: "CoffeeShop"), times: 10)
        check(!isActive(moved, "different-network"), "moving to a different Wi-Fi name is not the same name behind a different router")
        equal(fired(moved, "different-network"), 0, "and posts nothing")

        let hidden = AlertRig(catalog: nil, scanStarts: true)
        tick(hidden, gateway("aa:aa", ssid: nil), times: 3)
        tick(hidden, gateway("bb:bb", ssid: nil), times: 12)
        check(!isActive(hidden, "different-network"), "with the SSID hidden there is no name to be the same, so no alert")

        // Same grace-period behaviour as the VPN one: held, then dwell.
        let graced = AlertRig(catalog: nil, scanStarts: true)
        var settling = true
        graced.engine.inNetworkGracePeriod = { settling }
        tick(graced, gateway("aa:aa"), times: 3)
        tick(graced, gateway("bb:bb"), times: 8)
        check(!isActive(graced, "different-network"), "nothing fires while the grace period is open")
        settling = false
        tick(graced, gateway("bb:bb"), times: 6)
        check(!isActive(graced, "different-network"), "the dwell starts when the grace period lifts")
        tick(graced, gateway("bb:bb"))
        check(isActive(graced, "different-network"), "a router change that outlasts the grace period and the dwell is still raised")

        // ── unchanged behaviour ──────────────────────────────────────
        // public-ip-changed has no dwell: the transition sample is enough.
        let ip = AlertRig(catalog: nil, scanStarts: true)
        tick(ip, addr("203.0.113.1"), times: 3)
        tick(ip, addr("203.0.113.2"))
        equal(fired(ip, "public-ip-changed"), 1, "a changed public IP notifies on the sample that shows it (dwell \(Int(ipDef.dwell)))")
        tick(ip, addr("203.0.113.2"), times: 6)
        equal(fired(ip, "public-ip-changed"), 1, "and not again while it stays changed")

        // A rule-driven alert still has to hold continuously: one sample
        // of a rule is a blip, and a gap restarts the dwell.
        let rule = AlertRig(catalog: nil, scanStarts: true)
        var g2 = MonitorSample(); g2.status.rules = ["G2"]
        tick(rule, g2, times: 2)
        tick(rule, MonitorSample())
        tick(rule, g2, times: 4)
        check(!isActive(rule, "wifi-unstable"), "a rule that lapses restarts its dwell")
        tick(rule, g2, times: 2)
        check(isActive(rule, "wifi-unstable"), "and fires once it has held for the whole dwell")
        equal(rule.scansRequested, 1, "with a single scan")
        print("")
    }

    // MARK: - One authority for how often an alert notifies

    /// How often an alert may notify is the definition's `cooldown`, which
    /// `AlertEngine` enforces before it calls the notification layer. The
    /// layer used to keep a second, fixed 30-minute cooldown on the real
    /// clock under the same alert id, which silently overrode the first: an
    /// alert defined to repeat after five minutes repeated after thirty, and
    /// the in-place update that swaps the holding line for the CLI's
    /// sentence was dropped as if it were a new interruption. These checks
    /// run the whole path (engine, then manager) so a second authority
    /// cannot come back unnoticed, and they count *posts*, not scans.
    static func runAlertNotificationAuthorityTests() {
        print("Alert notifications (one cooldown authority)")
        guard let lost = AlertDefinition.byID("connection-lost"),
              let wifi = AlertDefinition.byID("wifi-unstable") else {
            check(false, "connection-lost and wifi-unstable definitions exist"); return
        }
        let catalog = stubCatalog([("G2", "warn", "BLURB-G2"), ("N1", "critical", "BLURB-N1")])
        func count(_ rig: AlertRig, _ id: String) -> Int { rig.posts.filter { $0 == id }.count }

        // The in-place update reaches the notification, silently.
        let enrich = AlertRig(catalog: catalog, scanStarts: true)
        enrich.raise(["G2"])
        equal(count(enrich, "netdiag.wifi-unstable"), 1, "an alert notifies when it fires")
        enrich.land([("G2", "warn", "SUMMARY-G2")])
        equal(count(enrich, "netdiag.wifi-unstable"), 2,
              "the landed scan re-delivers the notification in place")
        let update = enrich.details.last
        equal(update?.body ?? "", "SUMMARY-G2", "and carries the CLI's sentence, not the holding line")
        check(update?.silent == true, "and is delivered silently rather than as a fresh interruption")
        check(enrich.details.first?.silent == false, "while the first delivery is not silent")

        // An alert defined to repeat after its cooldown does, as a notification.
        let repeating = AlertRig(catalog: catalog, scanStarts: true)
        repeating.raise(["N1"])
        repeating.clear()
        equal(count(repeating, "netdiag.connection-lost.resolved"), 1,
              "a fault that was announced is announced resolved")
        repeating.t = repeating.t.addingTimeInterval(lost.cooldown)
        repeating.raise(["N1"])
        equal(count(repeating, "netdiag.connection-lost"), 2,
              "an outage is notified again once its own \(Int(lost.cooldown)) s cooldown has passed")
        repeating.clear()
        equal(count(repeating, "netdiag.connection-lost.resolved"), 2,
              "and that second outage is announced resolved too")

        // The definition's cooldown still binds, and an alert raised inside
        // it does not conjure a notification when its scan lands: there is
        // no delivered notification for the update to replace.
        let cooled = AlertRig(catalog: catalog, scanStarts: true)
        cooled.raise(["G2"])
        cooled.clear()
        cooled.raise(["G2"])
        equal(count(cooled, "netdiag.wifi-unstable"), 1,
              "inside its \(Int(wifi.cooldown)) s cooldown a re-raised alert does not notify")
        let before = cooled.posts.count
        cooled.land([("G2", "warn", "SUMMARY-G2")])
        equal(cooled.posts.count, before, "and its scan landing posts nothing for a notification that was never delivered")
        equal(cooled.body(), "SUMMARY-G2", "though the dropdown still gets the CLI's sentence")
        print("")
    }

    // MARK: - Public IP change is an event

    /// A public IP changing is something that happened, not a condition that
    /// persists, and the monitor reports it in exactly one sample. Modelled
    /// as an alert it was raised, shown in the dropdown for one cycle with
    /// an empty body, cleared on the next sample, and then announced by the
    /// resolution feedback as "back to normal". As an event (`isEvent`) it
    /// notifies and is logged, and is never active at all.
    static func runPublicIPEventTests() {
        print("Public IP change (an event, never an active alert)")
        guard let def = AlertDefinition.byID("public-ip-changed") else {
            check(false, "public-ip-changed definition exists"); return
        }
        check(def.isEvent, "public-ip-changed is an event")
        check(def.rules.isEmpty && !def.resolves,
              "an event has no rule to look up and nothing to resolve")
        equal(AlertDefinition.all.filter(\.isEvent).map(\.id), ["public-ip-changed"],
              "it is the only event: captive-portal, vpn-dropped and different-network persist, so they stay alerts")

        let every: TimeInterval = 5
        func addr(_ ip: String) -> MonitorSample {
            var s = MonitorSample(); s.publicInfo.ip = ip; return s
        }
        let rig = AlertRig(catalog: nil, scanStarts: true)
        var everActive = false
        var everRanked = false
        func tick(_ s: MonitorSample, times n: Int = 1) {
            for _ in 0..<n {
                rig.engine.evaluate(sample: s)
                if rig.engine.active["public-ip-changed"] != nil { everActive = true }
                if !rig.engine.activeSorted.isEmpty { everRanked = true }
                rig.t = rig.t.addingTimeInterval(every)
            }
        }
        func notified() -> Int { rig.posts.filter { $0 == "netdiag.public-ip-changed" }.count }

        tick(addr("203.0.113.1"), times: 3)
        tick(addr("203.0.113.2"))                               // the transition sample
        equal(notified(), 1, "the transition notifies")
        equal(rig.firedAlerts, ["public-ip-changed"], "and is recorded to the event log once")
        check(!everActive, "it is not in the active alerts on the transition sample")
        tick(addr("203.0.113.2"), times: 6)
        check(!everActive, "nor on any sample after")
        check(!everRanked, "so the headline, the Activity badge and the banner never see it")
        equal(rig.posts.filter { $0.hasSuffix(".resolved") }.count, 0,
              "and a later healthy sample produces no resolved notice")
        equal(notified(), 1, "and no second notification")

        // The definition's own cooldown, not the notification layer's.
        tick(addr("203.0.113.3"))                               // 35 s after the first change: inside 60 s
        equal(notified(), 1, "a second change inside its 60 s cooldown does not notify")
        equal(rig.firedAlerts.count, 1, "and is not logged as a second alert")
        check(!everActive, "and does not appear as an active alert while it waits")
        tick(addr("203.0.113.3"), times: 6)
        tick(addr("203.0.113.4"))                               // well past 60 s
        equal(notified(), 2, "a change after the cooldown notifies again")
        equal(rig.firedAlerts.count, 2, "and is logged again")
        check(!everActive && !everRanked, "and still never becomes active")
        print("")
    }

    static func runCaptivePortalActionTests() {
        print("Captive portal action (CP-1)")
        guard let captiveDef = AlertDefinition.byID("captive-portal") else {
            check(false, "captive-portal alert definition exists"); return
        }
        check(captiveDef.id == "captive-portal", "captive-portal definition id is captive-portal")
        check(captiveDef.title == "This network needs you to sign in", "title is 'This network needs you to sign in'")

        let snapshot = StageResolver.AlertSnapshot(
            title: captiveDef.title,
            body: captiveDef.interimBody,
            raisedAt: Date(),
            rules: ["CP-1"],
            severityRank: 1,
            id: "captive-portal"
        )
        equal(snapshot.id, "captive-portal", "snapshot carries alert ID")
        check(snapshot.rules.contains("CP-1"), "snapshot contains CP-1")

        let url = URL(string: "http://captive.apple.com/hotspot-detect.html")
        equal(url?.host, "captive.apple.com", "hotspot detect host is captive.apple.com")
        equal(url?.path, "/hotspot-detect.html", "hotspot detect path is /hotspot-detect.html")

        // Verify AlertStageCard renders with captive portal action
        let card = AlertStageCard(alert: snapshot, moreCount: 0, onOpen: {})
        let rendered = renderImage(card.frame(width: 340).padding(4), size: NSSize(width: 348, height: 110))
        check(rendered != nil, "AlertStageCard with captive portal renders successfully")
        print("")
    }

    // MARK: - Activity fold

    /// The transition-log → episode fold behind the Activity screen.
    ///
    /// Worth asserting rather than eyeballing because every interesting
    /// case is a *missing* event — a fault whose clear never arrived, a
    /// clear whose fire predates the store's cap — and each one has a
    /// plausible wrong answer that looks fine in a screenshot: a duration
    /// invented across an unobserved gap, or an episode silently dropped.
    static func runActivityFoldTests() {
        print("Activity fold (episodes, not transitions)")
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        func event(_ kind: String, _ rule: String?, _ offset: TimeInterval,
                   _ summary: String = "Minor packet loss to router",
                   _ network: String? = nil) -> NetworkEvent {
            NetworkEvent(date: day.addingTimeInterval(offset), kind: kind,
                         summary: summary, ruleID: rule, network: network)
        }

        // One fired, one cleared → one row carrying the duration the two
        // transitions imply and neither of them states.
        let paired = ActivityEntry.fold([
            event("rule-cleared", "G3", 120, "Resolved: Minor packet loss to router"),
            event("rule-fired", "G3", 0),
        ])
        equal(paired.count, 1, "a fired/cleared pair folds to one row")
        equal(paired.first?.occurrences, 1, "and counts as one occurrence")
        equal(paired.first?.totalDuration, 120, "carrying the 2-minute duration")
        equal(paired.first?.detail, "lasted 2m", "rendered as a duration, not a count")

        // Three pairs in a day → one row. This is the whole point: six
        // stored rows, one line of history.
        var flapping: [NetworkEvent] = []
        for i in 0..<3 {
            flapping.append(event("rule-fired", "G3", Double(i) * 600))
            flapping.append(event("rule-cleared", "G3", Double(i) * 600 + 60,
                                  "Resolved: Minor packet loss to router"))
        }
        let folded = ActivityEntry.fold(flapping)
        equal(folded.count, 1, "three pairs in one day fold to one row")
        equal(folded.first?.occurrences, 3, "counting all three")
        equal(folded.first?.totalDuration, 180, "and summing their durations")
        equal(folded.first?.detail, "3 times · 3m total", "read as count plus total")

        // A second fire with no clear between: the monitor emits only on
        // transition, so this means it restarted and the span in between
        // went unobserved. The duration must be a floor, not a guess.
        let restarted = ActivityEntry.fold([
            event("rule-fired", "G3", 3600),
            event("rule-cleared", "G3", 300, "Resolved: Minor packet loss to router"),
            event("rule-fired", "G3", 0),
        ])
        equal(restarted.count, 1, "a re-fire after a restart stays one row")
        equal(restarted.first?.occurrences, 2, "as two observed occurrences")
        check(restarted.first?.isOngoing == true,
              "the unpaired last fire is marked open")
        equal(restarted.first?.totalDuration, 300,
              "only the observed span counts — the unobserved gap is not invented")

        // ...and an open episode never claims the fault is still running,
        // because the usual reason a clear is missing is that the monitor
        // stopped, not that the condition persisted.
        check(!(restarted.first?.detail?.contains("still active") ?? false),
              "an open episode does not assert the fault is ongoing")

        // Two fires with *no clear between* — the case above never reaches,
        // because its clear closes the first episode before the second fire
        // arrives. This is the real restart: the monitor died at some point
        // during an hour-long fault and re-observed it on the way back up.
        //
        // The hour between the two fires is not a guess. The rule was firing
        // at the start of it and firing at the end of it, so the fault is
        // known to have held for at least that long, and `helpers/events.py`
        // says so by keeping the earlier start (`episodes()`, the `continue`
        // on a second `rule-fired`). What went unobserved is only whether it
        // held *continuously*, which is what the `+` is for.
        let refired = ActivityEntry.fold([
            event("rule-fired", "G3", 3600),
            event("rule-fired", "G3", 0),
        ])
        equal(refired.count, 1, "a fire-on-fire stays one row")
        equal(refired.first?.occurrences, 1,
              "as one episode — the second fire re-observed a fault already open")
        equal(refired.first?.totalDuration, 3600,
              "carrying the span from the first fire to the last sighting")
        check(refired.first?.durationIsLowerBound == true,
              "marked a floor, because the gap between the two was unobserved")
        equal(refired.first?.detail, "lasted 1h+",
              "and the floor actually renders — a `+` needs a duration to sit on")
        check(refired.first?.isOngoing == true,
              "still open: no clear was ever seen for it")

        // An explicit monitor-started row closes open episodes as a lower bound,
        // matching helpers/events.py:217.
        let restartCloses = ActivityEntry.fold([
            event("monitor-started", nil, 3000, "Monitoring started"),
            event("rule-fired", "G3", 0),
        ])
        equal(restartCloses.count, 1, "an open episode closed by monitor-started")
        equal(restartCloses.first?.occurrences, 1, "counts as one occurrence")
        equal(restartCloses.first?.totalDuration, 3000, "duration measured to restart")
        check(restartCloses.first?.durationIsLowerBound == true, "marked as a lower bound")
        check(restartCloses.first?.isOngoing == false, "closed by the restart, not ongoing")

        // Monitor restarted mid-fault: first episode closed at restart,
        // second episode opened by the new fire.
        let restartAndRefire = ActivityEntry.fold([
            event("rule-fired", "G3", 3001),
            event("monitor-started", nil, 3000, "Monitoring started"),
            event("rule-fired", "G3", 0),
        ])
        equal(restartAndRefire.count, 1, "folded into the day's rule row")
        equal(restartAndRefire.first?.occurrences, 2, "as two distinct episodes")
        check(restartAndRefire.first?.isOngoing == true, "second episode is still open")
        equal(restartAndRefire.first?.totalDuration, 3000, "total duration from first episode")
        check(restartAndRefire.first?.durationIsLowerBound == true, "first episode was a lower bound")

        // Keyed on (network, rule). A clear on network B must not close
        // network A's open episode when a laptop moves mid-fault.
        let twoNetworks = ActivityEntry.fold([
            event("rule-cleared", "G3", 300, "Resolved: Minor packet loss to router", "wifi:mac=bb"),
            event("rule-fired", "G3", 0, "Minor packet loss to router", "wifi:mac=aa"),
        ])
        equal(twoNetworks.count, 1, "same day and rule merges into one row")
        equal(twoNetworks.first?.occurrences, 2, "two distinct episodes")
        check(twoNetworks.first?.isOngoing == true, "network A's episode is still open")
        equal(twoNetworks.first?.totalDuration, nil,
              "neither has an observed duration (net A is open, net B is an orphan clear)")

        // And matching clears close only the matching network's episode.
        let netACleared = ActivityEntry.fold([
            event("rule-cleared", "G3", 300, "Resolved: Minor packet loss to router", "wifi:mac=aa"),
            event("rule-fired", "G3", 100, "Minor packet loss to router", "wifi:mac=bb"),
            event("rule-fired", "G3", 0, "Minor packet loss to router", "wifi:mac=aa"),
        ])
        equal(netACleared.first?.occurrences, 2, "two distinct episodes")
        equal(netACleared.first?.totalDuration, 300, "only network A has a closed duration")
        check(netACleared.first?.isOngoing == true, "network B is still open")

        // A clear whose fire is not in the slice being folded describes an
        // end with no beginning. There is no duration to state — but there
        // is still an ending, and the CLI's own "Resolved: …" states it.
        //
        // Dropping the row entirely was defensible against the store's
        // 500-entry cap and wrong against the dropdown, which folds a
        // rolling `eventLog.within(hours: 24)` and so manufactures orphans
        // routinely: a fault that fired 20:00 yesterday and cleared 09:00
        // today is a lone `rule-cleared` by 10:00, and a long fault that
        // just ended is precisely what someone opening the menu bar is
        // looking for.
        let orphan = ActivityEntry.fold([
            event("rule-cleared", "G3", 0, "Resolved: Minor packet loss to router"),
        ])
        equal(orphan.count, 1, "an orphan clear still reports that the fault ended")
        equal(orphan.first?.summary, "Resolved: Minor packet loss to router",
              "in the CLI's own words")
        equal(orphan.first?.kind, "rule-cleared",
              "styled as a resolution — the green check EventRow used to give it")
        equal(orphan.first?.totalDuration, nil,
              "carrying no duration, because no start was ever observed")
        check(orphan.first?.isOngoing == false, "and not marked still open")
        equal(orphan.first?.detail, nil,
              "so the row adds nothing beyond the summary")

        // ...and where the rule fired again later the same day, the orphan
        // merges into that row rather than doubling it — and the row reads
        // as the fault, not as its resolution, whichever merged first.
        let orphanThenFlap = ActivityEntry.fold([
            event("rule-cleared", "G3", 0, "Resolved: Minor packet loss to router"),
            event("rule-fired", "G3", 600),
            event("rule-cleared", "G3", 900, "Resolved: Minor packet loss to router"),
        ])
        equal(orphanThenFlap.count, 1, "an orphan merges into the rule's day row")
        equal(orphanThenFlap.first?.occurrences, 2, "counting both endings")
        equal(orphanThenFlap.first?.kind, "rule-fired",
              "a day the rule was seen to fire reads as the fault")
        equal(orphanThenFlap.first?.summary, "Minor packet loss to router",
              "keeping the fault's words, not the resolution's")
        equal(orphanThenFlap.first?.totalDuration, 300,
              "and only the span that was actually observed")

        // Discrete facts have no duration and must never be paired.
        let discrete = ActivityEntry.fold([
            event("interface-changed", nil, 0, "Network interface changed: en7 → en0"),
            event("alert", "L1", 60, "Internet connection degraded"),
        ])
        equal(discrete.count, 2, "non-rule events stay one row each")
        check(discrete.allSatisfy { $0.totalDuration == nil },
              "and carry no duration")

        // Days are the grouping unit, so yesterday's flap and today's stay
        // apart — collapsing them would hide a recurrence pattern.
        let acrossDays = ActivityEntry.fold([
            event("rule-fired", "G3", 0),
            event("rule-cleared", "G3", 60, "Resolved: Minor packet loss to router"),
            event("rule-fired", "G3", 86_400 * 2),
            event("rule-cleared", "G3", 86_400 * 2 + 60, "Resolved: Minor packet loss to router"),
        ])
        equal(acrossDays.count, 2, "separate days stay separate rows")

        // ...and a fault that runs *through* midnight is filed once, under
        // the day it began.
        //
        // `group` keys per day on the episode's start, so a 23:50→00:10
        // fault and a 09:00 one the next morning are two entries — right,
        // they are two occurrences on two days. `ActivityView` then bucketed
        // both into sections by `latest`, which is Tuesday for both, and
        // Tuesday's section printed two identical "Minor packet loss to
        // router" rows: the one-row-per-rule-per-day promise this type's
        // header makes, broken by keying and bucketing on different fields.
        let cal = Calendar.current
        let midnightBase = cal.startOfDay(for: day)
        func moment(_ dayOffset: Int, _ hour: Int, _ minute: Int) -> Date {
            let shifted = cal.date(byAdding: .day, value: dayOffset,
                                   to: midnightBase)!
            return cal.date(bySettingHour: hour, minute: minute, second: 0,
                            of: shifted)!
        }
        func at(_ kind: String, _ when: Date, _ summary: String) -> NetworkEvent {
            NetworkEvent(date: when, kind: kind, summary: summary, ruleID: "G3")
        }
        let crossing = ActivityEntry.byDay(ActivityEntry.fold([
            at("rule-fired", moment(0, 23, 50), "Minor packet loss to router"),
            at("rule-cleared", moment(1, 0, 10),
               "Resolved: Minor packet loss to router"),
            at("rule-fired", moment(1, 9, 0), "Minor packet loss to router"),
            at("rule-cleared", moment(1, 9, 5),
               "Resolved: Minor packet loss to router"),
        ], calendar: cal), calendar: cal)
        equal(crossing.count, 2, "a midnight crossing spans two day sections")
        equal(crossing.first?.day, cal.startOfDay(for: moment(1, 0, 0)),
              "newest day first")
        equal(crossing.first?.entries.count, 1,
              "the second day lists G3 once, not twice")
        equal(crossing.last?.entries.count, 1,
              "and the crossing episode is filed under the day it began")
        equal(crossing.last?.entries.first?.totalDuration, 1200,
              "still carrying the 20 minutes it ran across midnight")

        // An alert is about a rule the CLI already reported, so listing both
        // printed one incident twice in different words. The alert is
        // absorbed as a flag, not deleted — being notified is the one thing
        // it knows that the rule row does not.
        let withAlert = ActivityEntry.fold([
            event("rule-fired", "G2", 0, "Router dropping packets"),
            event("rule-cleared", "G2", 90, "Resolved: Router dropping packets"),
            event("alert", "G2", 30, "Connection is unstable"),
        ])
        equal(withAlert.count, 1, "an alert merges into the rule row it is about")
        check(withAlert.first?.notified == true, "and marks it as having notified")
        equal(withAlert.first?.summary, "Router dropping packets",
              "keeping the CLI's words for the rule, not the alert's category label")

        // An alert with no rule — public IP changed, captive portal, VPN
        // dropped — has no row to merge into and must keep its own.
        let ruleless = ActivityEntry.fold([
            event("alert", nil, 0, "Your public IP address changed"),
        ])
        equal(ruleless.count, 1, "a rule-less alert keeps its own row")
        check(ruleless.first?.notified == false,
              "and is not marked as a merge target")

        equal(ActivityEntry.duration(45), "45s", "sub-minute durations read in seconds")
        equal(ActivityEntry.duration(240), "4m", "a whole number of minutes drops seconds")
        equal(ActivityEntry.duration(3600 * 2 + 720), "2h 12m", "hours keep minutes")
        print("")
    }

    // MARK: - Activity fold across monitor restarts

    /// The app restarts its own monitor for a cadence change and to start and
    /// end its 60-second investigation burst, which on a faulty link is about
    /// once a minute. Each restart records a "monitor-started" event, and the
    /// fold used to read every one as the end of whatever was open: one
    /// continuous fault came out as many short entries, "4 times · 48s+
    /// total" for a router that was dropping packets throughout.
    ///
    /// A restart the app caused is no evidence the fault ended, and the app
    /// knows it caused it, so those events carry `continuesPrevious` and the
    /// fold steps over them. Everything else — an app launch, monitoring
    /// switched off and on, a crash, a changed network — is still a boundary.
    /// No window and no cutoff: the fold never guesses whether a restart was
    /// "quick enough" to count.
    static func runActivityContinuityTests() {
        print("Activity fold across monitor restarts")
        let day = Date(timeIntervalSince1970: 1_700_000_000)
        let fired = "Router dropping packets"
        let cleared = "Resolved: Router dropping packets"
        func ev(_ kind: String, _ offset: TimeInterval, _ summary: String = fired,
                _ rule: String? = "G2", net: String? = "wifi:mac=aa") -> NetworkEvent {
            NetworkEvent(date: day.addingTimeInterval(offset), kind: kind,
                         summary: summary, ruleID: rule, network: net)
        }
        func restart(_ offset: TimeInterval, continued: Bool,
                     net: String? = "wifi:mac=aa") -> NetworkEvent {
            NetworkEvent(date: day.addingTimeInterval(offset),
                         kind: "monitor-started", summary: "Monitoring started",
                         network: net, continuesPrevious: continued)
        }

        // The case this exists for: one fault, three restarts the app made.
        let steady = ActivityEntry.fold([
            ev("rule-fired", 0),
            restart(60, continued: true),
            restart(120, continued: true),
            restart(180, continued: true),
            ev("rule-cleared", 300, cleared),
        ])
        equal(steady.count, 1, "a fault across three app restarts is one row")
        equal(steady.first?.occurrences, 1, "counted once, not four times")
        equal(steady.first?.totalDuration, 300, "carrying its full five minutes")
        check(steady.first?.durationIsLowerBound == false,
              "and no `+`: the clear was seen, so the span is a measurement")
        check(steady.first?.isOngoing == false, "closed by the clear it observed")
        equal(steady.first?.detail, "lasted 5m", "rendered as one duration")

        // The monitor often re-reports the fault a few samples after a
        // restart. That second fire is the same fault re-sighted.
        let refires = ActivityEntry.fold([
            ev("rule-fired", 0),
            restart(60, continued: true),
            ev("rule-fired", 78),
            restart(120, continued: true),
            ev("rule-fired", 138),
            ev("rule-cleared", 300, cleared),
        ])
        equal(refires.count, 1, "re-fires after the restarts stay one row")
        equal(refires.first?.occurrences, 1, "as the one episode")
        equal(refires.first?.totalDuration, 300, "from the first fire to the clear")

        // Still firing as far as anything knows: a continued restart must
        // not end it, and an unended episode still claims no duration.
        let open = ActivityEntry.fold([
            ev("rule-fired", 0),
            restart(60, continued: true),
        ])
        equal(open.count, 1, "an open fault with only a restart after it is one row")
        check(open.first?.isOngoing == true, "still open: the restart ended nothing")
        equal(open.first?.totalDuration, nil, "and no duration is invented for it")
        equal(open.first?.detail, nil, "so the row adds nothing to the summary")

        // Re-sighted after restarts while still open: a floor with its `+`.
        let resighted = ActivityEntry.fold([
            ev("rule-fired", 0),
            restart(60, continued: true),
            ev("rule-fired", 300),
        ])
        equal(resighted.first?.occurrences, 1, "re-sighting an open fault is not a second one")
        equal(resighted.first?.totalDuration, 300, "the span to the last sighting")
        check(resighted.first?.durationIsLowerBound == true, "marked a floor")
        check(resighted.first?.isOngoing == true, "still open")
        equal(resighted.first?.detail, "lasted 5m+", "and the `+` renders on it")

        // A fault that clears and comes back is two, restarts or not.
        let recurs = ActivityEntry.fold([
            ev("rule-fired", 0),
            restart(60, continued: true),
            ev("rule-cleared", 120, cleared),
            restart(180, continued: true),
            ev("rule-fired", 240),
            ev("rule-cleared", 300, cleared),
        ])
        equal(recurs.count, 1, "both episodes file under the day's one row")
        equal(recurs.first?.occurrences, 2, "as two occurrences, not one long one")
        equal(recurs.first?.totalDuration, 180, "summing 120s and 60s, not the 300s between")
        equal(recurs.first?.detail, "2 times · 3m total", "count and total render")

        // A restart the app did not make is a boundary, as before.
        let boundary = ActivityEntry.fold([
            ev("rule-fired", 0),
            restart(60, continued: false),
            ev("rule-fired", 90),
        ])
        equal(boundary.first?.occurrences, 2, "a restart that is not the app's still ends the entry")
        check(boundary.first?.durationIsLowerBound == true,
              "as a floor, because nobody watched the gap")

        // ...including one after continued restarts: the continued ones are
        // stepped over, the real one closes the whole span.
        let mixed = ActivityEntry.fold([
            ev("rule-fired", 0),
            restart(60, continued: true),
            restart(120, continued: false),
        ])
        equal(mixed.count, 1, "mixed restarts fold to one row")
        equal(mixed.first?.totalDuration, 120, "closed at the first real boundary")
        check(mixed.first?.isOngoing == false, "and no longer open")
        check(mixed.first?.durationIsLowerBound == true, "as a floor")

        // A network change across the restart is a boundary whatever caused
        // the restart. That is decided where the network identity is known
        // (`NetworkEvent.continuesPrevious`), and the fold reads the result.
        let moved = ActivityEntry.fold([
            ev("rule-fired", 0),
            restart(60, continued: NetworkEvent.continuesPrevious(
                appRestarted: true, previousNetwork: "mac:aa", currentNetwork: "mac:bb"),
                    net: "wifi:mac=bb"),
            ev("rule-fired", 90, net: "wifi:mac=bb"),
        ])
        equal(moved.first?.occurrences, 2, "a network change still ends the entry")
        check(moved.first?.isOngoing == true, "the new network's fault is its own, still open")
        equal(moved.first?.totalDuration, 60, "the old network's ran to the move")

        check(NetworkEvent.continuesPrevious(
            appRestarted: true, previousNetwork: "mac:aa", currentNetwork: "mac:aa"),
              "an app restart on the same network continues")
        check(!NetworkEvent.continuesPrevious(
            appRestarted: true, previousNetwork: "mac:aa", currentNetwork: "mac:bb"),
              "an app restart onto a different network does not")
        check(NetworkEvent.continuesPrevious(
            appRestarted: true, previousNetwork: "mac:aa", currentNetwork: nil),
              "a first sample before the network is identified is not a move")
        check(NetworkEvent.continuesPrevious(
            appRestarted: true, previousNetwork: nil, currentNetwork: "mac:aa"),
              "nor is one with nothing to compare against")
        check(NetworkEvent.continuesPrevious(
            appRestarted: true, previousNetwork: "mac:aa", currentNetwork: "gw:192.168.1.1"),
              "a MAC group and a bare gateway group are one network read twice")
        check(NetworkEvent.continuesPrevious(
            appRestarted: true, previousNetwork: "gw:192.168.1.1", currentNetwork: "mac:aa"),
              "in either order")
        check(NetworkEvent.continuesPrevious(
            appRestarted: true, previousNetwork: "wifi:mac=AA", currentNetwork: "mac:aa"),
              "and the record spelling of an id is the same network as its group")
        check(!NetworkEvent.continuesPrevious(
            appRestarted: true, previousNetwork: "gw:192.168.1.1", currentNetwork: "gw:10.0.0.1"),
              "two different gateways, with no MAC on either, are still a move")
        check(NetworkEvent.continuesPrevious(
            appRestarted: true, previousNetwork: "mac:aa", currentNetwork: "unknown"),
              "the CLI's unknown sentinel is not a move")
        check(!NetworkEvent.continuesPrevious(
            appRestarted: false, previousNetwork: "mac:aa", currentNetwork: "mac:aa"),
              "a launch, a switch-off and on, or a crash recovery is a boundary")

        // The marker is stored, so it has to survive a round trip, and events
        // stored before it existed must keep reading as boundaries.
        let encoded = try? JSONEncoder().encode(restart(0, continued: true))
        let decoded = encoded.flatMap { try? JSONDecoder().decode(NetworkEvent.self, from: $0) }
        check(decoded?.continuesPrevious == true, "the marker survives encoding")
        let legacy = Data(#"{"kind":"monitor-started","summary":"Monitoring started"}"#.utf8)
        check((try? JSONDecoder().decode(NetworkEvent.self, from: legacy))?.continuesPrevious == false,
              "an event stored without it decodes as a boundary")
        print("")
    }

    // MARK: - Tiny assert helpers (no XCTest available at runtime on CLT)

    private static func equal<T: Equatable>(_ got: T, _ want: T, _ name: String) {
        if got == want {
            print("  \u{2714} \(name)")
        } else {
            print("  \u{2718} \(name) — got \(got), want \(want)")
            failures.append(name)
        }
    }

    // MARK: - NetworkIdentity
    //
    // The three real keys below came out of a live install's defaults,
    // where one iPhone hotspot had accumulated all of gw:10.125.128.1,
    // wifi:gw=10.125.128.1 and mac:76:42:18:5c:40:64. That is the bug this
    // type exists to make unrepresentable.
    private static func runNetworkIdentityTests() {
        print("NetworkIdentity:")

        check(NetworkIdentity.canonical("wifi:mac=AA:BB:CC:DD:EE:FF") == "mac:aa:bb:cc:dd:ee:ff",
              "a record-form MAC canonicalises and lowercases")
        check(NetworkIdentity.canonical("mac:aa:bb:cc:dd:ee:ff") == "mac:aa:bb:cc:dd:ee:ff",
              "an already-canonical MAC is unchanged")
        check(NetworkIdentity.canonical("wifi:gw=10.125.128.1") == "gw:10.125.128.1",
              "a record-form gateway canonicalises")
        check(NetworkIdentity.canonical("lan:gw=192.168.60.1") == "gw:192.168.60.1",
              "the lan: record prefix canonicalises the same way")
        check(NetworkIdentity.canonical("wifi:ssid=SB Airbnb") == "ssid:SB Airbnb",
              "a record-form SSID canonicalises")

        // MAC wins over SSID wins over gateway, matching history.py.
        check(NetworkIdentity.canonical("wifi:mac=AA:BB:CC:DD:EE:FF,ssid=Home,gw=192.168.1.1")
                == "mac:aa:bb:cc:dd:ee:ff",
              "MAC outranks SSID and gateway")
        check(NetworkIdentity.canonical("wifi:ssid=Home,gw=192.168.1.1") == "ssid:Home",
              "SSID outranks gateway")

        check(NetworkIdentity.canonical("") == nil,
              "an empty id canonicalises to nothing")
        check(NetworkIdentity.canonical("unknown") == nil,
              "the CLI's unknown sentinel canonicalises to nothing")
        check(NetworkIdentity.canonical("wifi:mac=") == nil,
              "a present-but-empty field is not an identity")

        // fold: weak keys collapse onto the MAC group that shares their
        // gateway or SSID. The map is weak-key -> strong-key.
        let folded = NetworkIdentity.fold(
            [
                "mac:76:42:18:5c:40:64": ["gw:10.125.128.1", "ssid:Richard's iPhone"],
                "mac:64:d1:54:4a:93:7f": ["gw:172.20.10.1"],
            ],
            weak: ["gw:10.125.128.1", "gw:172.20.10.1", "ssid:Richard's iPhone", "gw:8.8.8.8"])
        check(folded["gw:10.125.128.1"] == "mac:76:42:18:5c:40:64",
              "a gateway folds onto the MAC group that used it")
        check(folded["ssid:Richard's iPhone"] == "mac:76:42:18:5c:40:64",
              "an SSID folds onto the MAC group that used it")
        check(folded["gw:172.20.10.1"] == "mac:64:d1:54:4a:93:7f",
              "a second gateway folds onto its own MAC group")
        check(folded["gw:8.8.8.8"] == nil,
              "a weak key with no MAC group folds nowhere, rather than guessing")
    }

    /// The Swift half of the fixture guard. `tests/test_network_identity
    /// .bats` drives the identical file through helpers/history.py; this
    /// drives it through NetworkIdentity. Both must agree, because two
    /// implementations of one rule drift and the drift is invisible until
    /// a network's arrival check is filed under a key it never presents
    /// under again.
    ///
    /// Skipped rather than failed when the fixture is not found: the
    /// harness runs from the built .app bundle too, where the repo's tests
    /// directory is not present. bats covers the file's existence.
    private static func runNetworkIdentityFixtureTests() {
        print("NetworkIdentity fixture:")
        let candidates = [
            "tests/fixtures/network-ids.txt",
            "../tests/fixtures/network-ids.txt",
        ]
        guard let text = candidates.lazy
            .compactMap({ try? String(contentsOfFile: $0, encoding: .utf8) })
            .first
        else {
            print("  – fixture not reachable from this working directory, skipped")
            return
        }

        var cases = 0
        var mismatches: [String] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let row = line.trimmingCharacters(in: .whitespaces)
            guard !row.isEmpty, !row.hasPrefix("#") else { continue }
            let parts = row.split(separator: "|", maxSplits: 1,
                                  omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            cases += 1
            let raw = String(parts[0])
            let expected = String(parts[1])
            let got = NetworkIdentity.canonical(raw) ?? "-"
            if got != expected {
                mismatches.append("\(raw) -> \(got), fixture says \(expected)")
            }
        }
        check(cases >= 10, "the fixture supplied cases to check (\(cases))")
        check(mismatches.isEmpty,
              mismatches.isEmpty
                ? "every fixture case canonicalises as the fixture says"
                : "fixture mismatches: \(mismatches.joined(separator: "; "))")
    }

    // MARK: - ArrivalState
    private static func runArrivalStateTests() {
        print("ArrivalState:")

        let now = Date(timeIntervalSince1970: 1_700_000_000)

        check(ArrivalState.unchecked.needsAttempt(now: now),
              "unchecked wants an attempt")
        check(!ArrivalState.checked(depth: .full, at: now, runID: "r1").needsAttempt(now: now),
              "checked wants nothing")
        check(!ArrivalState.declined(depth: .full, reason: .hotspot, at: now)
                .needsAttempt(now: now),
              "declined is a decision, not a failure, so it does not retry")
        check(ArrivalState.declined(depth: .quick, reason: .unhealthy, at: now)
                .needsAttempt(now: now),
              "a check downgraded to quick for link health retries when healthy")
        check(!ArrivalState.declined(depth: .quick, reason: .hotspot, at: now)
                .needsAttempt(now: now),
              "hotspot decline is a cost decision and does not retry")

        // A scan that crashed leaves .checking behind. Without a staleness
        // rule that network is wedged forever, which is the same class of
        // bug as the one this whole change is fixing.
        let fresh = ArrivalState.checking(depth: .full, startedAt: now)
        check(!fresh.needsAttempt(now: now.addingTimeInterval(60)),
              "a checking state inside its window is left alone")
        check(fresh.needsAttempt(now: now.addingTimeInterval(ArrivalState.stallWindow + 1)),
              "a checking state past the stall window is retried")

        // Round-trips through UserDefaults as JSON.
        for state: ArrivalState in [
            .unchecked,
            .checking(depth: .quick, startedAt: now),
            .checked(depth: .full, at: now, runID: "abc"),
            .checked(depth: .full, at: now, runID: nil),
            .declined(depth: .full, reason: .unhealthy, at: now),
            .declined(depth: .full, reason: .hotspot, at: now),
        ] {
            let data = try? JSONEncoder().encode(state)
            let back = data.flatMap { try? JSONDecoder().decode(ArrivalState.self, from: $0) }
            check(back == state, "\(state.debugLabel) survives a JSON round trip")
        }

        // Forward compatibility: a state written by a newer build must not
        // crash this one, and must not read as "checked" — we cannot clear
        // a verdict we do not understand. Same reasoning as
        // FullCheckPolicy's allow-list.
        let futureJSON = Data(#"{"kind":"quarantined","at":0}"#.utf8)
        let decoded = try? JSONDecoder().decode(ArrivalState.self, from: futureJSON)
        check(decoded == .unchecked || decoded == nil,
              "an unrecognised persisted state never reads as checked")
    }

    // MARK: - ArrivalPolicy
    private static func runArrivalPolicyTests() {
        print("ArrivalPolicy:")

        // The regression that started this work. At the instant a network
        // is joined the monitor has produced no sample, so severity is "".
        // FullCheckPolicy correctly refuses to call an unknown severity
        // safe — but asking it *then* silently downgraded essentially
        // every arrival to the lighter check. The answer is to not ask
        // yet.
        check(ArrivalPolicy.decide(hasSample: false, severity: "",
                                   isExpensive: false, isConstrained: false) == .wait,
              "no sample yet means wait, never a downgrade")
        check(ArrivalPolicy.decide(hasSample: false, severity: "ok",
                                   isExpensive: false, isConstrained: false) == .wait,
              "hasSample is what gates the decision, not the severity string")
        check(ArrivalPolicy.decide(hasSample: true, severity: "critical",
                                   isExpensive: false, isConstrained: false, isSettling: true) == .wait,
              "settling connection waits for steady state rather than prematurely downgrading")

        check(ArrivalPolicy.decide(hasSample: true, severity: "ok",
                                   isExpensive: false, isConstrained: false) == .full,
              "an ordinary healthy network gets the full check")
        check(ArrivalPolicy.decide(hasSample: true, severity: "info",
                                   isExpensive: false, isConstrained: false) == .full,
              "info is not a problem and still earns a full check")
        check(ArrivalPolicy.decide(hasSample: true, severity: "warn",
                                   isExpensive: false, isConstrained: false) == .full,
              "warn still earns a full check — FullCheckPolicy allows it")

        check(ArrivalPolicy.decide(hasSample: true, severity: "critical",
                                   isExpensive: false, isConstrained: false)
                == .quick(.unhealthy),
              "a critical link gets the quick check, with a reason")
        check(ArrivalPolicy.decide(hasSample: true, severity: "wat",
                                   isExpensive: false, isConstrained: false)
                == .quick(.unhealthy),
              "an unrecognised severity is not treated as safe")

        check(ArrivalPolicy.decide(hasSample: true, severity: "ok",
                                   isExpensive: true, isConstrained: false)
                == .quick(.hotspot),
              "an expensive path gets the quick check rather than a speed test")
        check(ArrivalPolicy.decide(hasSample: true, severity: "ok",
                                   isExpensive: false, isConstrained: true)
                == .quick(.hotspot),
              "a constrained path (Low Data Mode) is treated the same way")

        // Precedence: cost beats health. Both downgrade to quick, but the
        // reason the user is shown must be the one they can act on — and
        // "this is your phone's data" is more actionable than "the link
        // looked unhealthy a moment ago".
        check(ArrivalPolicy.decide(hasSample: true, severity: "critical",
                                   isExpensive: true, isConstrained: false)
                == .quick(.hotspot),
              "when both apply, the hotspot reason is the one shown")
    }

    // MARK: - Arrival migration
    private static func runArrivalMigrationTests() {
        print("Arrival migration:")

        // The keys below are verbatim from a live install, where one
        // iPhone hotspot had accumulated all three forms.
        let legacy: Set<String> = [
            "gw:10.125.128.1",
            "wifi:gw=10.125.128.1",
            "mac:76:42:18:5c:40:64",
            "mac:28:70:4e:45:89:5a",
            "unknown",
            "",
        ]
        let migrated = Defaults.migratedArrivalStates(from: legacy)

        check(migrated["gw:10.125.128.1"] != nil,
              "a canonical legacy key survives migration")
        check(migrated["wifi:gw=10.125.128.1"] == nil,
              "a record-format legacy key is not carried across verbatim")
        check(migrated["mac:76:42:18:5c:40:64"] != nil,
              "a MAC key survives migration")
        check(migrated["unknown"] == nil && migrated[""] == nil,
              "nameless legacy entries are dropped rather than keyed")

        // Fail closed. Every migrated network reads as already checked, so
        // an upgrade never re-checks the world — and never spends cellular
        // data re-baselining a hotspot it already knew about.
        let allChecked = migrated.values.allSatisfy {
            if case .checked = $0 { return true }
            return false
        }
        check(allChecked, "every migrated entry is checked, never unchecked")
        check(migrated.values.allSatisfy { !$0.needsAttempt(now: Date()) },
              "no migrated entry asks for an attempt")

        check(Defaults.migratedArrivalStates(from: []).isEmpty,
              "an empty legacy set migrates to an empty map")
    }

    // MARK: - Arrival card copy
    private static func runArrivalCopyTests() {
        print("Arrival card:")

        let hotspot = ArrivalCopy.forState(
            .declined(depth: .quick, reason: .hotspot, at: Date()), network: "SB Airbnb")
        check(hotspot?.body.contains("hotspot") == true,
              "the hotspot decline says why")
        check(hotspot?.actionTitle != nil,
              "the hotspot decline offers the override")

        let unhealthy = ArrivalCopy.forState(
            .declined(depth: .quick, reason: .unhealthy, at: Date()), network: "SB Airbnb")
        check(unhealthy?.actionTitle != nil,
              "the unhealthy decline also offers the override")

        let checking = ArrivalCopy.forState(
            .checking(depth: .full, startedAt: Date()), network: "SB Airbnb")
        check(checking?.title.contains("SB Airbnb") == true,
              "a check in flight names the network")
        check(checking?.actionTitle == nil,
              "a check in flight offers no button")

        check(ArrivalCopy.forState(.unchecked, network: "SB Airbnb") != nil,
              "unchecked renders something rather than nothing")
        check(ArrivalCopy.forState(.checked(depth: .full, at: Date(), runID: nil),
                                   network: "SB Airbnb") == nil,
              "a checked network shows no card at all")

        // The three unchecked intents must be distinguishable. All three
        // used to render one spinner and one "Starting a check." — so a
        // user who had switched automatic checks off in Settings saw a
        // permanent promise of work that was never coming, and a check
        // queued behind another one claimed to be starting for up to five
        // minutes. Both are the same failure this whole change exists to
        // fix: a UI implying work that is not happening.
        let starting = ArrivalCopy.forState(.unchecked, network: "SB Airbnb",
                                            intent: .starting)
        let waiting = ArrivalCopy.forState(.unchecked, network: "SB Airbnb",
                                           intent: .waitingForAnotherCheck)
        let manual = ArrivalCopy.forState(.unchecked, network: "SB Airbnb",
                                          intent: .notAutomatic)

        check(starting?.isBusy == true, "an imminent arrival check shows a spinner")
        check(waiting?.isBusy == true, "a queued arrival check shows a spinner")
        check(manual?.isBusy == false,
              "an unchecked network with no automatic check coming shows no spinner")
        check(manual?.actionTitle != nil,
              "with automatic checks off, the card offers the check as a button")
        check(starting?.actionTitle == nil,
              "a check already starting offers no redundant button")
        check(starting?.body != waiting?.body,
              "a queued check does not claim to be starting")
        check(waiting?.body != manual?.body && starting?.body != manual?.body,
              "the three unchecked intents each say something different")

        // The busy states are exactly the ones where work is in flight.
        check(ArrivalCopy.forState(.checking(depth: .full, startedAt: Date()),
                                   network: "SB Airbnb")?.isBusy == true,
              "a check in flight is busy")
        check(ArrivalCopy.forState(.declined(depth: .quick, reason: .hotspot, at: Date()),
                                   network: "SB Airbnb")?.isBusy == false,
              "a declined check is finished, not busy")

        // The GUI authors no verdicts. These are the words that would mean
        // this file had started diagnosing, which is lib/diagnosis.sh's
        // job — see AlertDefinitions.swift's header.
        // Every reachable (state, intent) pair, not just the states: the
        // three unchecked intents each have their own sentence, and a
        // verdict word smuggled into one of them would otherwise ship
        // unchecked.
        let forbidden = ["slow", "bad", "poor", "unusable", "broken", "healthy", "good"]
        let cases: [(ArrivalState, ArrivalCopy.Intent)] = [
            (.unchecked, .starting),
            (.unchecked, .waitingForAnotherCheck),
            (.unchecked, .notAutomatic),
            (.checking(depth: .full, startedAt: Date()), .starting),
            (.checking(depth: .quick, startedAt: Date()), .starting),
            (.declined(depth: .quick, reason: .hotspot, at: Date()), .starting),
            (.declined(depth: .quick, reason: .unhealthy, at: Date()), .starting),
        ]
        for (state, intent) in cases {
            guard let copy = ArrivalCopy.forState(state, network: "SB Airbnb",
                                                  intent: intent) else { continue }
            let text = (copy.title + " " + copy.body + " " + (copy.actionTitle ?? "")).lowercased()
            let hit = forbidden.first { text.contains($0) }
            let label = "\(state.debugLabel)/\(intent)"
            check(hit == nil,
                  hit == nil
                    ? "\(label) copy states mechanism, not a verdict"
                    : "\(label) copy contains the verdict word \"\(hit!)\"")
        }
    }

    // MARK: - Arrival stage
    private static func runArrivalStageTests() {
        print("Arrival stage:")

        check(StageResolver.resolve(inputs(isScanning: true, isArrivalCheck: true)) == .arrived,
              "a scan that is the arrival check reads as .arrived, not .testing")
        check(StageResolver.resolve(inputs(isScanning: true, isArrivalCheck: false)) == .testing,
              "a scan the user started still reads as .testing")
        check(StageResolver.resolve(inputs(isScanning: false, isArrivalCheck: true)) != .arrived,
              "arrival only shows while the check is actually running")

        // Precedence, and a correction to the plan this task was written
        // from. That plan expected "monitoring off" to outrank `.arrived`;
        // it does not, and must not. `runStageTests` already asserts
        // "scanning precedes paused / skewed / alert / watching" with
        // `monitoringEnabled: false` live, so the scanning guard runs
        // first by long-standing design — a scan is a thing genuinely
        // happening right now, and the card has to say so whether or not
        // background monitoring is switched on. `.arrived` inherits that
        // position rather than carving out an exception, because a user
        // watching an arrival check run would otherwise see "Monitoring
        // paused" over a progress bar. What keeps `.arrived` from
        // resurrecting a stage while nothing is running is the check
        // above: it requires `isScanning`.
        check(StageResolver.resolve(inputs(isScanning: true, isArrivalCheck: true,
                                           monitoringEnabled: false)) == .arrived,
              "an arrival check in flight outranks monitoring being off, exactly as a user scan does")
    }

    // MARK: - Home report provenance

    /// The predicate deciding whether a stored report on Home is labelled
    /// with where it came from. Asserted because its nil handling is the
    /// only thing standing between a user and another building's report
    /// presented as this network's — the bug it was written for.
    private static func runReportProvenanceTests() {
        print("Home report provenance:")
        // Identity, so these assert the predicate rather than HistoryStore's
        // merge table.
        let plain: (String) -> String = { $0 }

        check(HomeView.needsProvenance(storedNetworkID: "ssid:sb-airbnb",
                                       currentNetworkID: "ssid:sb-airbnb",
                                       canonical: plain) == false,
              "a stored run from the network we are on needs no caption")
        check(HomeView.needsProvenance(storedNetworkID: "ssid:home",
                                       currentNetworkID: "ssid:sb-airbnb",
                                       canonical: plain),
              "a stored run from another network is labelled")
        check(HomeView.needsProvenance(storedNetworkID: "ssid:home",
                                       currentNetworkID: nil,
                                       canonical: plain),
              "an unidentified current network labels rather than assumes")
        check(HomeView.needsProvenance(storedNetworkID: nil,
                                       currentNetworkID: "ssid:sb-airbnb",
                                       canonical: plain) == false,
              "a run with no recorded network has nothing truthful to caption")
        // Merges are why `canonical` is a parameter: two raw ids the user
        // has merged are one network, and a caption saying otherwise would
        // contradict the Networks tab.
        check(HomeView.needsProvenance(storedNetworkID: "gw:10.0.0.1",
                                       currentNetworkID: "mac:aa:bb:cc:dd:ee:ff",
                                       canonical: { _ in "merged" }) == false,
              "two ids merged into one network count as the same network")
    }

    // MARK: - Trends y-axis clamp

    /// `TrendsView.Clamp` is the only thing standing between one 2.8 s
    /// reading and a latency chart drawn as a flat line on the floor, and
    /// it was unreachable from any check until this one.
    ///
    /// It had to be: the tail was located by the *index* `floor(n * 0.99)`,
    /// and for every n from 10 to 100 that index is `n - 1` — the maximum
    /// itself. The "genuinely extreme tail" guard then read
    /// `maximum > maximum * 2`, false for all positive data, so no series
    /// of 100 samples or fewer ever clamped. Trends draws series that short
    /// routinely: a day's worth of runs on one network is dozens of points,
    /// not thousands. The sizes below are chosen to walk that dead range.
    static func runTrendsClampTests() {
        print("TrendsView.Clamp (y-axis outlier clamp):")

        /// `count - 1` readings in a believable 2–8 ms band, plus one spike
        /// — the shape the `Clamp` doc comment describes verbatim.
        func band(_ count: Int, spike: Double) -> [Double] {
            (0..<(count - 1)).map { 2.0 + Double($0 % 7) } + [spike]
        }

        for n in [10, 38, 100, 101, 2371] {
            guard let clamp = TrendsView.Clamp.forValues(band(n, spike: 2800), p90: nil) else {
                check(false, "n = \(n): a lone 2.8 s spike clamps the axis")
                continue
            }
            check(true, "n = \(n): a lone 2.8 s spike clamps the axis")
            check(clamp.upper < 20,
                  "n = \(n): ceiling lands in the band, not near the spike (\(clamp.upper))")
            equal(clamp.outliers, 1, "n = \(n): the one spike is counted as out of range")
            equal(clamp.maximum, 2800, "n = \(n): the spike's real height is kept for the caption")
        }

        // The other half of the contract: a series whose spread is real
        // must be drawn at full height, because clamping it would be
        // meddling with data the user should see.
        check(TrendsView.Clamp.forValues((1...50).map { Double($0) * 10 }, p90: nil) == nil,
              "a smoothly spread 10–500 ms series is left alone")
        check(TrendsView.Clamp.forValues((1...200).map { Double($0) }, p90: nil) == nil,
              "a smoothly spread 1–200 series is left alone")
        check(TrendsView.Clamp.forValues(Array(repeating: 5.0, count: 40), p90: nil) == nil,
              "a series with no spread at all has no outlier to clamp")
        // A maximum merely twice the bulk is spread, not a tail — the
        // existing 2x guard, which the index bug made unreachable below
        // 101 samples and which must survive the fix.
        check(TrendsView.Clamp.forValues(band(38, spike: 16), p90: nil) == nil,
              "n = 38: a maximum only twice the band is drawn at full height")
        check(TrendsView.Clamp.forValues(band(9, spike: 2800), p90: nil) == nil,
              "n = 9: too few readings to call anything a tail")

        // The band the chart also shades must fit inside the axis it is
        // drawn on, so p90 raises the ceiling — and if that lifts it to
        // the maximum there is nothing left to clamp.
        if let clamp = TrendsView.Clamp.forValues(band(38, spike: 2800), p90: 40) {
            check(clamp.upper >= 48, "p90 raises the ceiling above the shaded band (\(clamp.upper))")
        } else {
            check(false, "p90 raises the ceiling above the shaded band")
        }
        check(TrendsView.Clamp.forValues(band(38, spike: 2800), p90: 3000) == nil,
              "a p90 at the top of the data leaves no room to clamp")

        // The boundary of the approach, stated rather than left to be
        // rediscovered: below 100 samples only a single reading can be set
        // aside, so two equal extremes out of 38 — 5% of the data — are
        // spread, not a tail, and are drawn at full height.
        check(TrendsView.Clamp.forValues(band(37, spike: 2800) + [2800], p90: nil) == nil,
              "n = 38: two equal extremes are 5% of the data, not a tail")
    }

    // MARK: - RunGroup (coalescing and day grouping)

    private static func runRunGroupTests() {
        print("RunGroup (coalescing and day grouping):")
        let cal = Calendar(identifier: .gregorian)
        let now = Date()
        let minAgo5 = now.addingTimeInterval(-300)
        let minAgo10 = now.addingTimeInterval(-600)
        let minAgo15 = now.addingTimeInterval(-900)
        let yesterday = now.addingTimeInterval(-86400)

        func makeRun(id: String, ts: Date, severity: String, rules: [String], mode: String? = "quick") -> HistoryDocument.Run {
            HistoryDocument.Run(
                ts: HistoryDocument.iso.string(from: ts),
                runID: id,
                networkID: "net1",
                version: "1.26.0",
                runMode: mode,
                severity: severity,
                diagnosisCount: rules.count,
                rules: rules,
                rootCause: rules.isEmpty ? nil : "Some issue",
                metrics: [:]
            )
        }

        let r1 = makeRun(id: "r1", ts: now, severity: "warn", rules: ["AV-1", "WI-1"])
        let r2 = makeRun(id: "r2", ts: minAgo5, severity: "warn", rules: ["AV-1", "WI-1"])
        let r3 = makeRun(id: "r3", ts: minAgo10, severity: "warn", rules: ["AV-1", "WI-1"])
        let r4 = makeRun(id: "r4", ts: minAgo15, severity: "ok", rules: [])

        // 1. Coalescing identical consecutive runs
        let groups = RunGroup.coalesce([r1, r2, r3, r4], calendar: cal)
        check(groups.count == 2, "3 identical consecutive runs + 1 ok run collapse into 2 groups (got \(groups.count))")
        check(groups[0].count == 3, "first group has 3 runs")
        check(groups[0].isSingle == false, "first group is not single")
        check(groups[0].leadRun.id == "r1", "first group lead run is newest (r1)")
        check(groups[0].oldestRun.id == "r3", "first group oldest run is r3")
        check(groups[1].count == 1, "second group has 1 run")
        check(groups[1].isSingle == true, "second group is single")

        // 2. Midnight crossing does not coalesce across days
        let rYesterday = makeRun(id: "ry", ts: yesterday, severity: "warn", rules: ["AV-1", "WI-1"])
        let groupsAcrossMidnight = RunGroup.coalesce([r1, rYesterday], calendar: cal)
        check(groupsAcrossMidnight.count == 2, "identical runs across midnight boundary stay separate (got \(groupsAcrossMidnight.count))")

        // 3. DaySection grouping
        let days = DaySection.group(groupsAcrossMidnight, calendar: cal)
        check(days.count == 2, "2 days produced for runs across yesterday and today")
        check(days[0].label == "Today", "first day section is Today")
        check(days[1].label == "Yesterday", "second day section is Yesterday")
    }

    // MARK: - MonitorSample & MonitorSeries (gap_s)

    private static func runMonitorSeriesGapTests() {
        print("MonitorSeries (gap_s decoding and gap detection):")
        let now = Date()
        let t0 = now.addingTimeInterval(-60)
        let t1 = now.addingTimeInterval(-40)
        let t2 = now.addingTimeInterval(-20)

        // Test 1: MonitorSample decodes gap_s
        let jsonWithGap = """
        {"seq": 5, "ts": "\(HistoryDocument.iso.string(from: t1))", "gap_s": 28800}
        """.data(using: .utf8)!
        let sampleWithGap = try? JSONDecoder().decode(MonitorSample.self, from: jsonWithGap)
        check(sampleWithGap?.gapS == 28800, "MonitorSample decodes integer gap_s")

        let jsonWithoutGap = """
        {"seq": 6, "ts": "\(HistoryDocument.iso.string(from: t2))", "gap_s": null}
        """.data(using: .utf8)!
        let sampleWithoutGap = try? JSONDecoder().decode(MonitorSample.self, from: jsonWithoutGap)
        check(sampleWithoutGap?.gapS == nil, "MonitorSample decodes null gap_s as nil")

        // Helper to construct sample
        func makeSample(date: Date, gapS: Int?, cadenceS: Int = 10, rtt: Double? = 15.0) -> MonitorSample {
            var s = MonitorSample()
            s.ts = HistoryDocument.iso.string(from: date)
            s.refreshed = ["fast"]
            s.gapS = gapS
            s.status.cadenceS = cadenceS
            s.gateway.rttAvgMs = rtt
            return s
        }

        // Test 2: MonitorSeries detects gap when sample.gapS > 0 even if wall clock within cadence*2
        let s0 = makeSample(date: t0, gapS: nil, cadenceS: 30)
        let s1 = makeSample(date: t1, gapS: 120, cadenceS: 30) // 20s wall clock, but gapS = 120
        let res1 = MonitorSeries.build([s0, s1], tier: "fast") { $0.gateway.rttAvgMs }
        check(res1.gaps.count == 1, "sample.gapS marks a gap even when wall clock interval <= cadence*2")
        check(res1.segments.count == 2 && res1.segments[0].count == 1 && res1.segments[1].count == 1, "gap splits segment into distinct segments")

        // Test 3: MonitorSeries detects gap via cadence*2 fallback when sample.gapS is nil
        let s1NoGap = makeSample(date: t1, gapS: nil, cadenceS: 5)
        let s2 = makeSample(date: t2, gapS: nil, cadenceS: 5) // 20s wall clock, cadence=5, interval (20s) > 10s
        let res2 = MonitorSeries.build([s1NoGap, s2], tier: "fast") { $0.gateway.rttAvgMs }
        check(res2.gaps.count == 1, "nil gapS falls back to cadence*2 wall-clock heuristic")

        // Test 4: Continuous series with gapS == nil and interval <= cadence*2 has no gaps
        let s3 = makeSample(date: t0, gapS: nil, cadenceS: 10)
        let s4 = makeSample(date: t0.addingTimeInterval(10), gapS: nil, cadenceS: 10)
        let res3 = MonitorSeries.build([s3, s4], tier: "fast") { $0.gateway.rttAvgMs }
        check(res3.gaps.isEmpty, "continuous stream produces no gaps")
        check(res3.segments.count == 1 && res3.segments[0].count == 2, "continuous stream produces a single segment with all points")

        // Test 5: identifiedSegments provides stable Date id and wraps all points safely for SwiftUI charts
        check(res1.identifiedSegments.count == 2, "identifiedSegments count matches segments")
        check(res1.identifiedSegments[0].id == res1.segments[0][0].date, "identifiedSegment 0 id equals its first point date")
        check(res1.identifiedSegments[1].id == res1.segments[1][0].date, "identifiedSegment 1 id equals its first point date")
        check(res1.identifiedSegments[0].points.count == 1 && res1.identifiedSegments[1].points.count == 1, "identifiedSegments preserve point count")
    }

    // MARK: - Launch at login (SMAppService)

    private static func runLaunchAtLoginTests() {
        print("Launch at login (SMAppService & AppSettings):")
        let serviceStatus = SMAppService.mainApp.status
        // SMAppService status should be a valid known case (.enabled, .notRegistered, .requiresApproval, .notFound)
        let validStatus = serviceStatus == .enabled || serviceStatus == .notRegistered || serviceStatus == .requiresApproval || serviceStatus == .notFound
        check(validStatus, "SMAppService.mainApp.status returns a valid status")

        let settings = AppSettings()
        check(settings.launchAtLogin == (serviceStatus == .enabled), "AppSettings.launchAtLogin reflects SMAppService.mainApp.status")

        // Test mutating launchAtLogin without crashing / handles error or success gracefully
        let original = settings.launchAtLogin
        settings.launchAtLogin = !original
        // Revert back
        settings.launchAtLogin = original
        check(settings.launchAtLogin == (SMAppService.mainApp.status == .enabled), "AppSettings.launchAtLogin remains consistent after toggle attempt")

        let originalDock = settings.showInDock
        defer { settings.showInDock = originalDock }
        settings.showInDock = true
        check(Defaults.showInDock == true, "AppSettings.showInDock mutates Defaults.showInDock")
        settings.showInDock = false
        check(Defaults.showInDock == false, "AppSettings.showInDock reverts Defaults.showInDock")
    }

    // MARK: - Menu-bar latency (dotAndPing)

    private static func runMenuBarLatencyTests() {
        print("Menu bar latency (dotAndPing & formatPing):")
        check(MenuBarStyle.allCases.contains(.dotAndPing), "MenuBarStyle.allCases includes .dotAndPing")
        check(MenuBarStyle.dotAndPing.rawValue == "dot+ping", "MenuBarStyle.dotAndPing rawValue is dot+ping")
        check(MenuBarStyle.dotAndPing.label == "Dot and ping time", "MenuBarStyle.dotAndPing label is Dot and ping time")
        check(MenuBarStyle.allCases.contains(.dotPingAndLoss), "MenuBarStyle.allCases includes .dotPingAndLoss")
        check(MenuBarStyle.dotPingAndLoss.rawValue == "dot+ping+loss", "MenuBarStyle.dotPingAndLoss rawValue is dot+ping+loss")
        check(MenuBarStyle.dotPingAndLoss.label == "Dot, ping time, and packet loss", "MenuBarStyle.dotPingAndLoss label is Dot, ping time, and packet loss")
        check(MenuBarLabel.formatLoss(lossPct: 0.0) == "0% loss", "formatLoss formats 0%")
        check(MenuBarLabel.formatLoss(lossPct: 4.8) == "5% loss", "formatLoss rounds loss%")
        check(MenuBarLabel.formatLoss(lossPct: nil) == nil, "formatLoss returns nil when unmeasured")
        check(MenuBarLabel.formatPing(internetRtt: 18.2, gatewayRtt: nil) == "18ms", "formatPing rounds internet RTT with ms")
        check(MenuBarLabel.formatPing(internetRtt: nil, gatewayRtt: 5.4) == "5ms", "formatPing falls back to gateway RTT")
        check(MenuBarLabel.formatPing(internetRtt: 25.1, gatewayRtt: 3.0) == "25ms", "formatPing prioritizes internet RTT")
        check(MenuBarLabel.formatPing(internetRtt: nil, gatewayRtt: nil) == nil, "formatPing is nil when unmeasured")
        // Updated: the old `isIcmpFiltered:` flag meant the gateway declines
        // pings (TCP-1), yet the old check expected the gateway RTT to be shown.
        // That is the unmeasurable leg; the figures below are the corrected ones.
        // The old gateway-fallback case lives on as the ICMP-1 (internet
        // filtered) case, where the gateway RTT is the measurable one.
        let gwFiltered = EffectiveLoss.Filtering(gatewayLeg: true, internetLeg: false)
        let inetFiltered = EffectiveLoss.Filtering(gatewayLeg: false, internetLeg: true)
        check(MenuBarLabel.formatPing(internetRtt: nil, gatewayRtt: 5.4, filtering: inetFiltered) == "5ms", "formatPing: internet filtered falls back to the gateway RTT")
        check(MenuBarLabel.formatPing(internetRtt: nil, gatewayRtt: nil, filtering: inetFiltered) == "TCP ok", "formatPing: internet filtered with no gateway RTT reads TCP ok")
        check(MenuBarLabel.formatPing(internetRtt: nil, gatewayRtt: nil, filtering: gwFiltered) == nil, "formatPing: gateway filtered with nothing measured reads nil")
    }

    // MARK: - Diagnostic Share

    private static func runDiagnosticShareTests() {
        print("Diagnostic share (DiagnosticReportSharing):")
        let mdName = DiagnosticReportSharing.defaultFileName(extension: "md", timestamp: "2026-08-25T12:00:00Z")
        check(mdName == "netdiag-report-2026-08-25-120000.md", "defaultFileName formats md timestamp correctly")

        let jsonName = DiagnosticReportSharing.defaultFileName(extension: "json", timestamp: "2026-08-25T12:00:00Z")
        check(jsonName == "netdiag-report-2026-08-25-120000.json", "defaultFileName formats json timestamp correctly")

        let nowName = DiagnosticReportSharing.defaultFileName(extension: "md", timestamp: nil)
        check(nowName.hasPrefix("netdiag-report-") && nowName.hasSuffix(".md"), "defaultFileName handles nil timestamp")
    }

    // MARK: - Speedometer & Throughput Gauge

    @MainActor
    private static func runSpeedometerTests() {
        print("Speedometer & throughput gauge (ScanProgress):")
        let progress = ScanProgress()
        check(!progress.isSpeedTesting, "isSpeedTesting is false before start")

        progress.ingest(line: #"{"t":"plan","mode":"full","phases":["gateway","speedtest","mtr"]}"#)
        check(!progress.isSpeedTesting, "isSpeedTesting is false on plan")

        progress.ingest(line: #"{"t":"phase","name":"speedtest","state":"start"}"#)
        check(progress.isSpeedTesting, "isSpeedTesting is true on speedtest start")

        progress.ingest(line: #"{"t":"speed","stage":"download","progress":0.5,"mbps":312.4}"#)
        check(progress.speed?.direction == .download, "speed direction is download")
        check(progress.speed?.directionSymbol == "↓", "direction symbol is down arrow")
        check(progress.speed?.directionLabel == "↓ Download", "direction label is Download with down arrow")
        check(progress.speed?.mbps == 312.4, "mbps reflects live throughput")
        check(progress.speed?.downloadMbps == 312.4, "downloadMbps is recorded")

        progress.ingest(line: #"{"t":"speed","stage":"upload","progress":0.8,"mbps":95.2}"#)
        check(progress.speed?.direction == .upload, "speed direction switches to upload")
        check(progress.speed?.directionSymbol == "↑", "direction symbol is up arrow")
        check(progress.speed?.directionLabel == "↑ Upload", "direction label is Upload with up arrow")
        check(progress.speed?.mbps == 95.2, "mbps reflects live upload throughput")
        check(progress.speed?.downloadMbps == 312.4, "downloadMbps is preserved during upload stage")
        check(progress.speed?.uploadMbps == 95.2, "uploadMbps is recorded")

        progress.ingest(line: #"{"t":"phase","name":"speedtest","state":"done","rc":0,"ms":24000}"#)
        check(!progress.isSpeedTesting, "isSpeedTesting reverts to false on phase done")
        check(progress.speed == nil, "speed reverts to nil on phase done")
    }

    // MARK: - Metric Glossary

    private static func runMetricGlossaryTests() {
        print("Metric glossary (MetricGlossary):")
        let required = ["bufferbloat", "mtu", "rssi", "snr", "ipv6", "vpn", "upnp", "clock", "dns", "packet_loss"]
        for key in required {
            let e = MetricGlossary.entry(for: key)
            check(e != nil, "glossary entry for \(key) exists")
            check(e?.fullHelp.contains("Impact:") == true, "glossary entry for \(key) includes impact")
        }
        check(MetricGlossary.entry(for: "Under load")?.key == "bufferbloat", "label Under load resolves to bufferbloat")
        check(MetricGlossary.entry(for: "Wi-Fi signal")?.key == "rssi", "label Wi-Fi signal resolves to rssi")
        check(MetricGlossary.entry(for: "Packet size (MTU)")?.key == "mtu", "label Packet size (MTU) resolves to mtu")
    }

    // MARK: - Hop Attribution

    private static func runHopAttributionTests() {
        print("Hop attribution resolver (HopAttributionResolver):")
        let wifiRes = HopAttributionResolver.resolve(
            rules: ["G1"], isWifi: true, wifiRSSI: -82, gatewayRTT: 12.0, gatewayLoss: 30.0, inetLoss: 30.0
        )
        check(wifiRes.culprit == .wifi, "G1 with weak Wi-Fi attributes to Wi-Fi")
        check(wifiRes.wifiHealth == .critical, "Wi-Fi health is critical")

        let routerRes = HopAttributionResolver.resolve(
            rules: ["G2"], isWifi: true, wifiRSSI: -45, gatewayRTT: 1.2, gatewayLoss: 25.0, inetLoss: 25.0
        )
        check(routerRes.culprit == .router, "G2 with strong Wi-Fi attributes to router")
        check(routerRes.routerHealth == .critical, "Router health is critical")

        let ispRes = HopAttributionResolver.resolve(
            rules: ["P1"], isWifi: true, wifiRSSI: -48, gatewayRTT: 1.1, gatewayLoss: 0.0, inetLoss: 100.0
        )
        check(ispRes.culprit == .isp, "P1 with healthy gateway attributes to ISP")
        check(ispRes.ispHealth == .critical, "ISP health is critical")

        let b1Res = HopAttributionResolver.resolve(
            rules: ["B1"], isWifi: true, wifiRSSI: -50, gatewayRTT: 1.5, bufferbloatGW: 220.0, bufferbloatInet: 230.0
        )
        check(b1Res.culprit == .router, "B1 local bufferbloat attributes to router")

        let b2Res = HopAttributionResolver.resolve(
            rules: ["B2"], isWifi: true, wifiRSSI: -50, gatewayRTT: 1.5, bufferbloatGW: 10.0, bufferbloatInet: 250.0
        )
        check(b2Res.culprit == .isp, "B2 upstream bufferbloat attributes to ISP")

        let w4Res = HopAttributionResolver.resolve(
            rules: ["W4"], isWifi: true, wifiRSSI: -50, gatewayRTT: 2.0
        )
        check(w4Res.culprit == .wifi, "W4 transmit rate collapse attributes to Wi-Fi")
        check(w4Res.wifiHealth == .warning, "W4 Wi-Fi health is warning")

        let w5Res = HopAttributionResolver.resolve(
            rules: ["W5"], isWifi: true, wifiRSSI: -58, gatewayRTT: 2.0, gatewayLoss: 15.0
        )
        check(w5Res.culprit == .wifi, "W5 asymmetric Wi-Fi link attributes to Wi-Fi")
        check(w5Res.wifiHealth == .warning, "W5 Wi-Fi health is warning")

        let awdlRes = HopAttributionResolver.resolve(
            rules: ["AWDL-1"], isWifi: true, wifiRSSI: -50, gatewayRTT: 12.0
        )
        check(awdlRes.culprit == .wifi, "AWDL-1 channel hopping attributes to Wi-Fi")
        check(awdlRes.wifiHealth == .warning, "AWDL-1 Wi-Fi health is warning")

        let d5Res = HopAttributionResolver.resolve(
            rules: ["D5"], isWifi: true, wifiRSSI: -50, gatewayRTT: 1.5, gatewayLoss: 0.0, inetRTT: 15.0, inetLoss: 0.0
        )
        check(d5Res.culprit == .isp, "D5 unresponsive primary DNS attributes to ISP")
        check(d5Res.ispHealth == .warning, "D5 ISP health is warning")

        let d7Res = HopAttributionResolver.resolve(
            rules: ["D7"], isWifi: true, wifiRSSI: -50, gatewayRTT: 1.5, gatewayLoss: 0.0, inetRTT: 15.0, inetLoss: 0.0
        )
        check(d7Res.culprit == .mac, "D7 stale macOS DNS cache attributes to Mac")
        check(d7Res.macHealth == .warning, "D7 Mac health is warning")
        check(d7Res.ispHealth == .healthy, "D7 does not blame ISP")
        check(HopwatchCoordinator.isCompiledAdminRepair("restart-lookups"),
              "restart-lookups is routed through the compiled-in admin repair table")
        check(!HopwatchCoordinator.isCompiledAdminRepair("quit-app"),
              "non-admin repairs are not routed through the compiled-in admin repair table")

        let w6Res = HopAttributionResolver.resolve(
            rules: ["W6"], isWifi: true, wifiRSSI: -55, gatewayRTT: 2.0
        )
        check(w6Res.culprit == .wifi, "W6 2.4GHz band trapping attributes to Wi-Fi")
        check(w6Res.wifiHealth == .warning, "W6 Wi-Fi health is warning")

        let ws1Res = HopAttributionResolver.resolve(
            rules: ["WS-1"], isWifi: true, wifiRSSI: -56, gatewayRTT: 19.4, gatewayLoss: 0.0, inetRTT: 76.0, inetLoss: 0.0
        )
        check(ws1Res.culprit == .wifi, "WS-1 attributes to Wi-Fi")
        check(ws1Res.headline == "Wi-Fi Channel Crowded", "WS-1 headline is Wi-Fi Channel Crowded")
        check(ws1Res.badgeTitle == "Advisory: Crowded Channel", "WS-1 badgeTitle is Advisory: Crowded Channel")
        check(!ws1Res.reassurance.contains("dropping packets"), "WS-1 without drops does not claim dropping packets")

        let ispDegradedRes = HopAttributionResolver.resolve(
            rules: ["L2"], isWifi: true, wifiRSSI: -49, gatewayRTT: 8.0, gatewayLoss: 0.0, inetRTT: 54.0, inetLoss: 12.0
        )
        check(ispDegradedRes.culprit == .isp, "L2 attributes to ISP")
        check(ispDegradedRes.badgeTitle == "Culprit: Upstream Packet Loss", "Partial internet loss gives Upstream Packet Loss badge")

        let clearRes = HopAttributionResolver.resolve(
            rules: [], isWifi: true, wifiRSSI: -50, gatewayRTT: 1.5, gatewayLoss: 0.0, inetRTT: 14.0, inetLoss: 0.0
        )
        check(clearRes.culprit == .none, "Zero faults attributes to none (All Clear)")
        check(clearRes.wifiHealth == .healthy && clearRes.routerHealth == .healthy && clearRes.ispHealth == .healthy, "All hops healthy on zero faults")

        let brRes = HopAttributionResolver.resolve(
            rules: ["WS-1", "BR-1"], isWifi: true, wifiRSSI: -50, gatewayRTT: 1.5, gatewayLoss: 0.0, inetRTT: 14.0, inetLoss: 0.0
        )
        check(brRes.culprit == .mac, "BR-1 attributes to Mac even with advisory WS-1")
        check(brRes.macHealth == .warning, "BR-1 marks Mac health as warning")
        check(brRes.badgeTitle == "Culprit: Browser App", "BR-1 gives Culprit: Browser App badge")

        // Updated: this case used TCP-1 with a 100% *internet* figure and expected
        // it ignored — but TCP-1 is the gateway being filtered, so the internet
        // figure is the real one. ICMP-1 is the rule that makes the internet
        // figure unmeasurable, so the same inputs now run under ICMP-1; the
        // TCP-1 cases are in runLegFilteringViewTests.
        let icmpFiltRes = HopAttributionResolver.resolve(
            rules: ["ICMP-1"], isWifi: true, wifiRSSI: -50, gatewayRTT: 1.5, gatewayLoss: 0.0, inetRTT: nil, inetLoss: 100.0
        )
        check(icmpFiltRes.culprit == .none, "ICMP-1 attributes to none (All Clear)")
        check(icmpFiltRes.ispHealth == .healthy, "ICMP-1 keeps ISP health as healthy")

        let roamedRes = HopAttributionResolver.resolve(
            rules: [], isWifi: true, wifiRSSI: -58, gatewayRTT: 2.0, gatewayLoss: 5.0, recentRoamed: true
        )
        check(roamedRes.culprit == .wifi, "Recent Wi-Fi roaming attributes to Wi-Fi")
        check(roamedRes.badgeTitle == "Notice: Wi-Fi Roamed", "Wi-Fi roaming gives Notice: Wi-Fi Roamed badge")
        check(roamedRes.routerHealth == .healthy, "Router remains healthy during roaming handoff")

        let weakPosRes = HopAttributionResolver.resolve(
            rules: [], isWifi: true, wifiRSSI: -78, gatewayRTT: 14.0, gatewayLoss: 5.0
        )
        check(weakPosRes.culprit == .wifi, "Weak Wi-Fi signal attributes to Wi-Fi")
        check(weakPosRes.reassurance.contains("physical position"), "Weak Wi-Fi attributes to physical position")
    }

    private static func runNetworkMemoryTests() {
        print("Network Memory (NetworkHistoryStore):")
        var statGW = HistoryDocument.MetricStat()
        statGW.median = 12.0
        var statInet = HistoryDocument.MetricStat()
        statInet.median = 18.0
        var statDown = HistoryDocument.MetricStat()
        statDown.median = 350.0
        var statUp = HistoryDocument.MetricStat()
        statUp.median = 40.0

        let net = HistoryDocument.Network(
            id: "mac:00:11:22:33:44:55",
            label: "HomeNet 5G",
            synthesized: false,
            bridgedFrom: [],
            firstSeen: "2026-09-01T10:00:00Z",
            lastSeen: "2026-09-12T10:00:00Z",
            runCount: 10,
            checkCount: 10,
            gateways: ["192.168.1.1"],
            isps: ["Comcast"],
            ssids: ["HomeNet 5G"],
            metricSamples: [:],
            metricStats: [
                "gateway_rtt_ms": statGW,
                "inet_rtt_ms": statInet,
                "speed_down_mbps": statDown,
                "speed_up_mbps": statUp,
            ],
            severityCounts: ["ok": 9, "warn": 1, "critical": 0],
            judged: nil
        )

        var run1 = HistoryDocument.Run()
        run1.metrics = ["speedtest.down_mbps": 480.0, "speedtest.up_mbps": 50.0]

        let memory = NetworkHistoryStore.memory(for: net, displayName: "HomeNet 5G", runs: [run1])
        check(memory.typicalGatewayLatencyMs == 12.0, "typical gateway latency synthesized")
        check(memory.typicalDownMbps == 350.0, "typical download speed synthesized")
        check(memory.peakDownMbps == 480.0, "peak download speed synthesized from historical runs")
        check(memory.reliabilityPercent == 90.0, "reliability percent computed from checks and incidents")
        check(memory.reliabilityGrade == "Good", "reliability grade is Good at 90%")
        check(memory.summaryChipText.contains("350 Mbps"), "summary chip text contains download speed")
        check(memory.summaryChipText.contains("90% reliable"), "summary chip text contains reliability")

        // Snapshot comparison
        var snap = RunSnapshot()
        snap.gateway.rttAvgMs = 8.0 // 4ms faster
        snap.gateway.lossPct = 0.0
        snap.speedtest = RunSnapshot.Speedtest(downMbps: 450.0, upMbps: 45.0)

        let compSnap = NetworkHistoryStore.compare(snapshot: snap, baseline: memory)
        check(compSnap.gatewayLatencyVerdict == .faster, "snapshot gateway latency is faster")
        check(compSnap.lossVerdict == .normal, "snapshot loss is normal")
        check(compSnap.downSpeedVerdict == .faster, "snapshot download is faster")
        check(compSnap.summaryDescription.contains("faster than typical"), "snapshot summary notes faster latency")

        // Monitor sample comparison
        var sample = MonitorSample()
        sample.gateway.rttAvgMs = 22.0 // 10ms slower
        sample.gateway.lossPct = 5.0   // loss degraded
        let compSample = NetworkHistoryStore.compare(sample: sample, baseline: memory)
        check(compSample.gatewayLatencyVerdict == .slower, "sample gateway latency is slower")
        check(compSample.lossVerdict == .degraded, "sample loss is degraded")
        check(compSample.summaryDescription.contains("5% packet loss"), "sample summary notes packet loss")
    }

    private static func runNotificationManagerTests() {
        print("Notification Manager (NotificationManager):")
        let mgr = NotificationManager()
        mgr.setAuthorizedForTesting(false)
        mgr.notificationsEnabled = true

        let unauth = mgr.canNotify(id: "test", isOutage: true)
        check(!unauth.allowed, "unauthorized notification is blocked")

        mgr.setAuthorizedForTesting(true)
        mgr.notificationsEnabled = false
        let disabled = mgr.canNotify(id: "test", isOutage: true)
        check(!disabled.allowed, "disabled notification is blocked")

        mgr.notificationsEnabled = true
        mgr.scope = .outagesOnly
        let degBlocked = mgr.canNotify(id: "wifi-unstable", isOutage: false)
        check(!degBlocked.allowed, "outages-only scope suppresses degradation")
        let outageAllowed = mgr.canNotify(id: "connection-lost", isOutage: true)
        check(outageAllowed.allowed, "outages-only scope permits outage")

        // Anti-nagging is the alert definition's cooldown, enforced by the
        // engine. The manager only keeps a storm guard under every one of
        // those, and must never hold an alert for longer than it defines.
        mgr.scope = .all
        var delivered: [String] = []
        var removed: [String] = []
        var silentFlags: [Bool] = []
        mgr.onPostNotification = { id, _, _, silent in delivered.append(id); silentFlags.append(silent) }
        mgr.onRemoveNotification = { id in removed.append(id) }
        let floor = NotificationManager.minimumRepeatInterval
        let shortest = AlertDefinition.all.map(\.cooldown).filter { $0 > 0 }.min() ?? 0
        check(floor < shortest, "the storm guard (\(Int(floor)) s) is shorter than every definition's cooldown (shortest \(Int(shortest)) s)")

        let t0 = Date()
        let post1 = mgr.deliverDegradation(id: "wifi-unstable", title: "Wi-Fi Unstable", body: "loss", isOutage: false, now: t0)
        check(post1, "first degradation alert delivers")
        check(delivered.count == 1, "notification was posted")

        let burst = mgr.deliverDegradation(id: "wifi-unstable", title: "Wi-Fi Unstable", body: "loss", isOutage: false, now: t0.addingTimeInterval(floor / 2))
        check(!burst, "a repeat inside the storm guard is dropped")

        let afterGuard = mgr.deliverDegradation(id: "wifi-unstable", title: "Wi-Fi Unstable", body: "loss", isOutage: false, now: t0.addingTimeInterval(floor + 1))
        check(afterGuard, "a repeat the engine allows, past the storm guard, is not held back for 30 minutes")

        // The shortest-cooldown alert, and an outage at its own cooldown.
        let ipA = mgr.deliverDegradation(id: "public-ip-changed", title: "IP", body: "", isOutage: false, now: t0)
        let ipB = mgr.deliverDegradation(id: "public-ip-changed", title: "IP", body: "", isOutage: false,
                                         now: t0.addingTimeInterval(AlertDefinition.byID("public-ip-changed")?.cooldown ?? 60))
        check(ipA && ipB, "an alert defined to repeat after a minute can notify after a minute")
        let lostCooldown = AlertDefinition.byID("connection-lost")?.cooldown ?? 300
        let outA = mgr.deliverDegradation(id: "connection-lost", title: "Down", body: "", isOutage: true, now: t0)
        let outB = mgr.deliverDegradation(id: "connection-lost", title: "Down", body: "", isOutage: true,
                                          now: t0.addingTimeInterval(lostCooldown))
        check(outA && outB, "an outage can notify again after its own \(Int(lostCooldown)) s cooldown")

        // An in-place update of a notification that was delivered.
        delivered.removeAll(); silentFlags.removeAll()
        let u0 = t0.addingTimeInterval(10_000)
        _ = mgr.deliverDegradation(id: "dns-failing", title: "DNS", body: "holding", isOutage: false, now: u0)
        let upd = mgr.deliverDegradation(id: "dns-failing", title: "DNS", body: "sentence", isOutage: false,
                                         now: u0.addingTimeInterval(2), replacing: true)
        check(upd, "an in-place update of a delivered notification is not rate-limited")
        check(silentFlags == [false, true], "and it is delivered silently while the original was not")
        let guardKept = mgr.deliverDegradation(id: "dns-failing", title: "DNS", body: "again", isOutage: false,
                                               now: u0.addingTimeInterval(floor + 1))
        check(guardKept, "an update does not restart the storm guard for the next new notification")

        // Nothing to replace: never delivered, so an update must not invent one.
        delivered.removeAll()
        let orphan = mgr.deliverDegradation(id: "vpn-dropped", title: "VPN", body: "sentence", isOutage: false,
                                            now: u0, replacing: true)
        check(!orphan && delivered.isEmpty, "an update for a notification that was never delivered is dropped")

        // Resolved: announced faults get their resolved notice.
        delivered.removeAll(); removed.removeAll()
        let r0 = t0.addingTimeInterval(20_000)
        _ = mgr.deliverDegradation(id: "internet-degraded", title: "Slow", body: "holding", isOutage: false, now: r0)
        _ = mgr.deliverDegradation(id: "internet-degraded", title: "Slow", body: "sentence", isOutage: false,
                                   now: r0.addingTimeInterval(1), replacing: true)
        mgr.deliverAlertResolved(id: "internet-degraded", title: "Slow")
        check(delivered.last == "netdiag.internet-degraded.resolved", "a resolved notice follows a delivered, updated fault")
        check(removed.contains("netdiag.internet-degraded"), "and clears the fault's banner")
        mgr.deliverAlertResolved(id: "internet-degraded", title: "Slow")
        check(delivered.filter { $0.hasSuffix(".resolved") }.count == 1, "and is not repeated")

        // Restoration notification
        let restored = mgr.deliverRestored(networkName: "HomeNet 5G", latencyMs: 14.0)
        check(restored, "restoration notification delivers after fault")
        check(removed.contains("netdiag.wifi-unstable"), "previous degradation banner removed on restoration")
        check(mgr.announcedFaults.isEmpty, "announced faults cleared on restoration")

        // An event is not a fault: it must not be announced, so a later
        // healthy sample cannot "restore" it or delete its notification.
        delivered.removeAll(); removed.removeAll()
        let evT = t0.addingTimeInterval(40_000)
        let evPosted = mgr.deliverDegradation(id: "public-ip-changed", title: "IP", body: "",
                                              isOutage: false, now: evT, announce: false)
        check(evPosted && delivered.count == 1, "an event notification is delivered")
        check(mgr.announcedFaults.isEmpty, "…but is not recorded as an announced fault")
        check(!mgr.deliverRestored(networkName: "HomeNet", latencyMs: 10) && removed.isEmpty,
              "…so no 'Restored' notice follows it and its banner is left alone")

        // A degradation that was never an outage is told as 'resolved', not 'Restored'.
        _ = mgr.deliverDegradation(id: "internet-degraded", title: "Slow", body: "x",
                                   isOutage: false, now: evT.addingTimeInterval(100))
        check(!mgr.deliverRestored(networkName: "HomeNet", latencyMs: 10),
              "a non-outage degradation does not produce a 'Wi-Fi Restored' notice")
        mgr.deliverAlertResolved(id: "internet-degraded", title: "Slow")
        _ = mgr.deliverDegradation(id: "connection-lost", title: "Down", body: "x",
                                   isOutage: true, now: evT.addingTimeInterval(200))
        check(mgr.deliverRestored(networkName: "HomeNet", latencyMs: 10),
              "an outage does produce one")
        check(mgr.announcedOutages.isEmpty, "and clears the outage record")

        // A fault the engine no longer holds, with no outage among them: no
        // 'Restored' notice, but the stale record and its banner are dropped
        // so the caller stops asking on every healthy sample — while a fault
        // still active is left alone.
        removed.removeAll()
        _ = mgr.deliverDegradation(id: "internet-degraded", title: "Slow", body: "x",
                                   isOutage: false, now: evT.addingTimeInterval(400))
        _ = mgr.deliverDegradation(id: "wifi-unstable", title: "W", body: "x",
                                   isOutage: false, now: evT.addingTimeInterval(401))
        check(!mgr.deliverRestored(networkName: "HomeNet", latencyMs: 10, activeIDs: ["wifi-unstable"]),
              "stale non-outage faults produce no 'Restored' notice")
        check(!mgr.announcedFaults.contains("internet-degraded")
              && removed.contains("netdiag.internet-degraded"),
              "…but the inactive fault's record and banner are dropped")
        check(mgr.announcedFaults.contains("wifi-unstable") && !removed.contains("netdiag.wifi-unstable"),
              "…and a fault still active is left alone")
        mgr.clearAnnouncedFaults()

        check(UpdateChecker.archiveExtension(forAssetNamed: "../../x/Hopwatch.ZIP") == "zip"
              && UpdateChecker.archiveExtension(forAssetNamed: "Hopwatch.tar.gz") == nil,
              "the updater trusts only an asset's extension, never its name as a path")

        // alerts.monitoringPaused follows the real pause holders, and a
        // scan's own pause does not count (the scan has its own suppressor).
        let pc = HopwatchCoordinator()
        if Defaults.monitoringEnabled {
            pc.monitor.pause(reason: HopwatchCoordinator.scanPauseReason)
            pc.syncAlertPauseState()
            check(!pc.alerts.monitoringPaused, "a scan's pause alone does not mark monitoring paused")
            pc.monitor.pause(reason: "the display is asleep")
            pc.syncAlertPauseState()
            check(pc.alerts.monitoringPaused, "display sleep during a scan does")
            pc.monitor.resume(reason: "the display is asleep")
            pc.syncAlertPauseState()
            check(!pc.alerts.monitoringPaused, "waking the display mid-scan clears it again (it used to stick)")
            pc.monitor.resume(reason: HopwatchCoordinator.scanPauseReason)
            pc.syncAlertPauseState()
            check(!pc.alerts.monitoringPaused, "and it stays clear after the scan ends")
        }
    }

    private static func runConnectionStabilityTests() {
        print("Connection Stability & Jitter Tracking (TASK-026):")
        let opt = ConnectionStability.evaluate(rtt: 55.0, jitter: 9.0, loss: 0.0)
        check(opt.level == .optimal, "55ms latency and 9ms jitter evaluate to .optimal")
        check(opt.tint == .green, "optimal stability has green tint")

        let smallLoss = ConnectionStability.evaluate(rtt: 40.0, jitter: 18.0, loss: 5.0)
        check(smallLoss.level == .optimal, "jitter and loss under the CLI's cutoffs stay .optimal")

        let highJitter = ConnectionStability.evaluate(rtt: 30.0, jitter: 35.0, loss: 0.0)
        check(highJitter.level == .variable, "jitter at the CLI's 30 ms cutoff evaluates to .variable")
        check(highJitter.label == "High Jitter", "jitter over the cutoff sets label to High Jitter")

        let elevatedPing = ConnectionStability.evaluate(rtt: 95.0, jitter: 5.0, loss: 0.0)
        check(elevatedPing.level == .optimal, "latency alone is not rated: the CLI has no latency-only rule")

        let packetLoss = ConnectionStability.evaluate(rtt: 20.0, jitter: 2.0, loss: 10.0)
        check(packetLoss.level == .variable, "loss at the CLI's warn cutoff evaluates to .variable")

        let unstableLoss = ConnectionStability.evaluate(rtt: 20.0, jitter: 2.0, loss: 20.0)
        check(unstableLoss.level == .unstable, "loss at the CLI's critical cutoff evaluates to .unstable")

        // Moving jitter RFC 3550 fallback
        // Link up: `movingJitter` now averages only samples that describe a
        // working link (the default `Link()` is down).
        let s1 = MonitorSample(link: .init(up: true), internet: .init(lossPct: 0, rttAvgMs: 20.0))
        let s2 = MonitorSample(link: .init(up: true), internet: .init(lossPct: 0, rttAvgMs: 36.0))
        let moving = MonitorSeries.movingJitter(samples: [s1, s2])
        check(moving != nil && abs((moving ?? 0) - 16.0) < 0.01, "moving jitter computes RTT delta correctly")

        // Live burst jitter priority
        let sLive = MonitorSample(jitterMs: 4.2, link: .init(up: true))
        check(sLive.liveJitterMs == 4.2, "sample exposes top-level jitter_ms via liveJitterMs")
        check(MonitorSeries.movingJitter(samples: [sLive]) == 4.2, "movingJitter prioritizes live burst jitter")
    }

    private static func runResolutionFeedbackTests() {
        print("Remediation Feedback & Resolution Banner (TASK-027):")
        let res1 = NetdiagCoordinator.ResolutionEvent(title: "Wi-Fi Improved", message: "Moved from 2.4 GHz to 5 GHz (Ch 52).")
        check(res1.isCurrent, "fresh resolution event is current")
        check(!res1.dismissed, "new resolution event is not dismissed")

        var resDismissed = res1
        resDismissed.dismissed = true
        check(!resDismissed.isCurrent, "dismissed resolution event is not current")

        let oldDate = Date().addingTimeInterval(-60)
        let resOld = NetdiagCoordinator.ResolutionEvent(title: "Signal Restored", message: "Wi-Fi signal jumped from -78 dBm to -46 dBm.", timestamp: oldDate)
        check(!resOld.isCurrent, "resolution older than 45s has expired")

        let snap = res1.snapshot
        check(snap.title == "Wi-Fi Improved", "snapshot preserves title")
        check(snap.message == "Moved from 2.4 GHz to 5 GHz (Ch 52).", "snapshot preserves message")
    }

    private static func runCacheFilePrunerTests() {
        print("Cache file pruning (rules-catalog / signal-scale):")
        let fm = FileManager.default
        let root = fm.temporaryDirectory
            .appendingPathComponent("verify-cache-prune-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        func touch(_ name: String) { try? Data("{}".utf8).write(to: root.appendingPathComponent(name)) }
        func names() -> Set<String> { Set((try? fm.contentsOfDirectory(atPath: root.path)) ?? []) }

        check(CacheFilePruner.prune(in: root, keeping: "2.0.0").isEmpty,
              "missing directory is a no-op, not a crash")

        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        for v in ["1.0.0", "1.1.0", "2.0.0"] {
            touch("rules-catalog-\(v).json")
            touch("signal-scale-\(v).json")
        }
        let keepers = ["rules-catalog-2.0.0.json.bak", "rules-catalog-.json", "settings.json",
                       "signal-scale-1.0.0.txt", "xsignal-scale-1.0.0.json"]
        for n in keepers { touch(n) }
        let sub = root.appendingPathComponent("signal-scale-0.5.0.json", isDirectory: true)
        try? fm.createDirectory(at: sub, withIntermediateDirectories: true)

        let removed = CacheFilePruner.prune(in: root, keeping: "2.0.0")
        check(removed.count == 4, "old versions of both kinds are removed")
        check(names().contains("rules-catalog-2.0.0.json") && names().contains("signal-scale-2.0.0.json"),
              "the current version's file of each kind is kept")
        check(keepers.allSatisfy { names().contains($0) },
              "non-matching files (.bak, wrong prefix/suffix, empty version) are untouched")
        var isDir: ObjCBool = false
        check(fm.fileExists(atPath: sub.path, isDirectory: &isDir) && isDir.boolValue,
              "a directory with a matching name is untouched")
    }

    private static func check(_ condition: Bool, _ name: String) {
        if condition {
            print("  \u{2714} \(name)")
        } else {
            print("  \u{2718} \(name)")
            failures.append(name)
        }
    }

    private static func inputs(severity: String = "ok",
                               linkUp: Bool = true,
                               sampleStale: Bool = false,
                               activeAlert: StageResolver.AlertSnapshot? = nil,
                               isScanning: Bool = false,
                               isArrivalCheck: Bool = false,
                               monitoringEnabled: Bool = true,
                               isPausedForAnyReason: Bool = false,
                               pauseReason: String? = nil,
                               lastError: String? = nil,
                               monitorRunning: Bool = true,
                                measurementState: String = "measured",
                                activeResolution: StageResolver.ResolutionSnapshot? = nil,
                                degradedExperience: StageResolver.DegradedSnapshot? = nil,
                                settling: Bool = false) -> StageResolver.Inputs {
        StageResolver.Inputs(
            isScanning: isScanning,
            isArrivalCheck: isArrivalCheck,
            monitoringEnabled: monitoringEnabled,
            isPausedForAnyReason: isPausedForAnyReason,
            pauseReason: pauseReason,
            lastError: lastError,
            monitorRunning: monitorRunning,
            activeAlert: activeAlert,
            severity: severity,
            linkUp: linkUp,
            sampleStale: sampleStale,
            measurementState: measurementState,
            activeResolution: activeResolution,
            degradedExperience: degradedExperience,
            settling: settling
        )
    }

    // MARK: - 1. StageResolver logic

    static func runStageTests() {
        print("StageResolver:")
        // Healthy: ok and info both read green. Info severity (VPN on, ICMP
        // filtered) is not a problem — the whole point of info is "something
        // is happening but it is fine", so it must not light the card up.
        equal(StageResolver.resolve(inputs(severity: "ok")), .healthy, "ok severity → healthy")
        equal(StageResolver.resolve(inputs(severity: "info")), .healthy, "info severity → healthy (VPN/ICMP-filter is not a fault)")
        equal(StageResolver.resolve(inputs(severity: "ok", linkUp: false)), .noLink, "link down → noLink even with ok severity")

        // The core reactivity guarantee: warn and critical land on .watching
        // immediately, before any alert dwell. This is the case that used to
        // read .healthy for 15–25 s while the timeline already showed the drop.
        equal(StageResolver.resolve(inputs(severity: "warn")), .watching(severity: .warn), "warn → watching (amber, before dwell)")
        equal(StageResolver.resolve(inputs(severity: "critical")), .watching(severity: .critical), "critical → watching (red, before dwell)")
        equal(StageResolver.resolve(inputs(measurementState: "unknown")), .checking, "unknown measurement → checking, not healthy")
        equal(StageResolver.resolve(inputs(settling: true)), .checking, "settling active → checking, not false warn/loss")

        // Degraded stage: Activity-level degradation (calls cutting out, gaming lag)
        // produces .degraded when severity is ok, closing the contradiction where
        // the top hero says "All good" while calls/gaming are red.
        let deg = StageResolver.DegradedSnapshot(headline: "Unstable for calls & gaming",
                                                subtitle: "4% packet loss to router",
                                                isCritical: true,
                                                affectedActivities: ["Calls", "Gaming"])
        equal(StageResolver.resolve(inputs(severity: "ok", degradedExperience: deg)),
              .degraded(deg), "ok severity with degraded experience → degraded")
        equal(StageResolver.resolve(inputs(severity: "warn", degradedExperience: deg)),
              .watching(severity: .warn), "warn severity precedes degraded")
        equal(StageResolver.resolve(inputs(severity: "critical", degradedExperience: deg)),
              .watching(severity: .critical), "critical severity precedes degraded")

        // An active alert wins over watching and degraded
        let alert = StageResolver.AlertSnapshot(title: "No internet connection",
                                                body: "Checking what happened…",
                                                raisedAt: Date(),
                                                rules: ["P1"])
        equal(StageResolver.resolve(inputs(severity: "critical", activeAlert: alert)),
              .alerted(alert), "active alert → alerted (overrides watching)")
        equal(StageResolver.resolve(inputs(severity: "ok", activeAlert: alert, degradedExperience: deg)),
              .alerted(alert), "active alert precedes degraded")

        // Resolution stage (TASK-027): An active resolution produces .resolved when healthy
        let res = StageResolver.ResolutionSnapshot(title: "Wi-Fi Improved", message: "Moved from 2.4 GHz to 5 GHz (Ch 52).")
        equal(StageResolver.resolve(inputs(severity: "ok", activeResolution: res)),
              .resolved(res), "active resolution → resolved when healthy")
        equal(StageResolver.resolve(inputs(severity: "warn", activeResolution: res)),
              .watching(severity: .warn), "warn severity precedes resolved")
        equal(StageResolver.resolve(inputs(severity: "critical", activeResolution: res)),
              .watching(severity: .critical), "critical severity precedes resolved")
        equal(StageResolver.resolve(inputs(severity: "ok", activeAlert: alert, activeResolution: res)),
              .alerted(alert), "active alert precedes resolved")
        equal(StageResolver.resolve(inputs(severity: "ok", linkUp: false, activeResolution: res)),
              .noLink, "link down precedes resolved")

        // Precedence: each earlier guard beats the later ones. Testing each
        // guard with every later signal live proves the order is load-bearing,
        // not accidental.
        equal(StageResolver.resolve(inputs(severity: "critical", activeAlert: alert,
                                            isScanning: true, monitoringEnabled: false,
                                            isPausedForAnyReason: true)),
              .testing, "scanning precedes paused / skewed / alert / watching")
        equal(StageResolver.resolve(inputs(severity: "critical", activeAlert: alert,
                                            monitoringEnabled: false, isPausedForAnyReason: true)),
              .paused(nil), "user-disabled monitoring precedes monitor-paused / alert / watching")
        equal(StageResolver.resolve(inputs(severity: "critical", activeAlert: alert,
                                            isPausedForAnyReason: true,
                                            pauseReason: "display sleeping")),
              .paused("display sleeping"), "monitor-paused precedes skewed / alert / watching")
        equal(StageResolver.resolve(inputs(severity: "critical", activeAlert: alert,
                                            lastError: "cli too old", monitorRunning: false)),
              .skewed("cli too old"), "skewed CLI precedes alert / watching")
        equal(StageResolver.resolve(inputs(severity: "warn", activeAlert: nil)),
              .watching(severity: .warn), "no alert + warn → watching (alert gate is what kept it healthy before)")

        // No measurement yet is explicitly neutral, never an all-clear.
        equal(StageResolver.resolve(inputs(severity: "ok", linkUp: true,
                                            measurementState: "unknown")),
              .checking, "first-sample unknown → checking")
    }

    // MARK: - Full-check policy
    //
    // A full check runs a bufferbloat probe that deliberately saturates
    // the link for ~10 s. Doing that to a connection already reporting
    // critical makes the user's situation worse in the middle of the
    // problem they opened the app about. Same reasoning
    // NetdiagRunner.Depth.alertTriggered already encodes by passing
    // --no-bufferbloat; this extends it to the manual path.

    private static func runFullCheckPolicyTests() {
        print("\nFullCheckPolicy")
        equal(FullCheckPolicy.isSafe(severity: "ok"), true, "ok permits a full check")
        equal(FullCheckPolicy.isSafe(severity: "info"), true, "info permits a full check")
        equal(FullCheckPolicy.isSafe(severity: "warn"), true, "warn permits a full check")
        equal(FullCheckPolicy.isSafe(severity: "critical"), false, "critical blocks a full check")
        // An unrecognised severity must not silently read as safe: the
        // CLI is the authority on this vocabulary and a value we do not
        // know is a value we cannot clear.
        equal(FullCheckPolicy.isSafe(severity: ""), false, "unknown severity blocks a full check")
        equal(FullCheckPolicy.isSafe(severity: "catastrophic"), false, "unrecognised severity blocks a full check")

        // The control's label and tooltip must name the depth that will
        // actually run, and the unsafe help must never author a verdict.
        // Commit 69fa7fb shipped one that asserted the connection was
        // down at that instant — Swift composing a diagnosis, and false
        // whenever `isSafe` declined for want of a sample rather than for
        // a critical reading. These four assertions are what keep it out.
        let safeLabel = FullCheckPolicy.controlLabel(isSafe: true)
        let unsafeLabel = FullCheckPolicy.controlLabel(isSafe: false)
        equal(safeLabel.contains("Full check"), true, "safe label names the full check")
        equal(unsafeLabel.contains("Lighter check"), true, "unsafe label names the lighter check")

        let unsafeHelp = FullCheckPolicy.controlHelp(isSafe: false)
        equal(unsafeHelp.contains("is failing"), false, "unsafe help never claims the connection is failing")
        equal(unsafeHelp.contains("speed test"), true, "unsafe help discloses the speed test is skipped too")
    }

    // MARK: - Headline rule selection
    //
    // `lib/monitor.sh`'s `_mon_rules` appends rules in the order it
    // evaluates them, not by severity: TCP-1, the G-loss rules, P-reach,
    // D1, CP-1, VPN-1, ICMP-1, then the L-loss rules. So an `info` VPN-1
    // routinely sits ahead of a `critical` L1 in `status.rules`, and the
    // headline used to take the first rule it could look up — putting "A
    // VPN is carrying your traffic right now" under a red "Detecting a
    // network problem" card while the user lost most of their packets.
    //
    // This is invisible on inspection (both orderings look reasonable) and
    // only reproduces on a machine with a VPN up and a failing link, which
    // is why it is asserted here rather than left to be noticed.

    private static func runHeadlineRuleTests() {
        print("\nHeadline rule selection")

        // A stand-in catalog rather than the real one: the harness runs
        // headless with no CLI to query, and the behaviour under test is
        // the ranking, not the catalog's contents.
        let catalog = stubCatalog([
            ("VPN-1", "info", "A VPN is carrying your traffic right now."),
            ("L1", "critical", "Severe internet packet loss."),
            ("D1", "warn", "DNS resolver flaky."),
        ])

        equal(NetdiagCoordinator.headlineText(forRulesIn: ["VPN-1", "L1"], catalog: catalog),
              "Severe internet packet loss.",
              "a critical rule outranks an info one that precedes it")
        equal(NetdiagCoordinator.headlineText(forRulesIn: ["VPN-1", "D1"], catalog: catalog),
              "DNS resolver flaky.",
              "a warn rule outranks an info one that precedes it")
        equal(NetdiagCoordinator.headlineText(forRulesIn: ["L1", "D1", "VPN-1"], catalog: catalog),
              "Severe internet packet loss.",
              "the worst rule wins regardless of position")
        equal(NetdiagCoordinator.headlineText(forRulesIn: ["VPN-1"], catalog: catalog),
              "A VPN is carrying your traffic right now.",
              "a lone info rule is still shown")
        // A rule this build's catalog has never heard of must not win by
        // default and blank the headline.
        equal(NetdiagCoordinator.headlineText(forRulesIn: ["ZZ-9", "L1"], catalog: catalog),
              "Severe internet packet loss.",
              "an unknown rule id never outranks a known one")
        equal(NetdiagCoordinator.headlineText(forRulesIn: ["ZZ-9"], catalog: catalog),
              nil,
              "only unknown rules yields no headline, not an empty one")
        equal(NetdiagCoordinator.headlineText(forRulesIn: [], catalog: catalog),
              nil,
              "no firing rules yields no headline")
        equal(NetdiagCoordinator.headlineText(forRulesIn: ["L1"], catalog: nil),
              nil,
              "no catalog yields no headline rather than a rule id")

        // Ranking itself, including the vocabulary the CLI actually emits.
        equal(NetdiagCoordinator.severityRank("critical") > NetdiagCoordinator.severityRank("warn"),
              true, "critical outranks warn")
        equal(NetdiagCoordinator.severityRank("warn") > NetdiagCoordinator.severityRank("info"),
              true, "warn outranks info")
        equal(NetdiagCoordinator.severityRank("info") > NetdiagCoordinator.severityRank("varies"),
              true, "a known severity outranks one this build cannot rank")
    }

    /// A minimal `RulesCatalog` built from (id, severity, blurb) triples,
    /// via the type's own decoder so the harness exercises the same path
    /// the app does rather than a hand-built value the decoder might
    /// disagree with.
    private static func stubCatalog(_ rules: [(String, String, String)]) -> RulesCatalog? {
        let payload: [String: Any] = [
            "schema": 3,
            "rules": rules.map { ["id": $0.0, "severity": $0.1, "blurb": $0.2] },
        ]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else { return nil }
        return try? JSONDecoder().decode(RulesCatalog.self, from: data)
    }

    // MARK: - PhaseWeights
    //
    // The one type this feature added that is worth asserting on directly:
    // a pure struct, built here with `PhaseWeights(samples:)` rather than
    // `.loaded()`, so these checks never touch the real `Defaults` store a
    // person's own runs have been teaching. Every scenario re-asserts the
    // two properties that matter most — the fraction never goes down within
    // a run, and it never exceeds 1 — because those are exactly the ones a
    // future refactor could quietly break without any single case catching
    // it.

    private static func runPhaseWeightsTests() {
        print("\nPhaseWeights")

        func phase(_ name: String, _ state: ScanProgress.PhaseState, ms: Int? = nil) -> ScanProgress.Phase {
            ScanProgress.Phase(name: name, state: state, ms: ms)
        }

        /// Asserts a fraction sequence never drops, never exceeds 1, and
        /// ends where expected — the shared shape every scenario below
        /// checks, so the "never decreases / never exceeds 1" guarantee is
        /// verified once per scenario rather than trusted on faith after
        /// the first.
        func assertSequence(_ fractions: [Double], endsAt want: Double, _ label: String) {
            check(fractions.allSatisfy { $0 >= 0 && $0 <= 1 }, "\(label): every fraction in 0...1")
            check(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 },
                  "\(label): fraction never decreases")
            equal(fractions.last ?? -1, want, "\(label): final fraction")
        }

        // Scenario 1: a "full"-shaped mode with learned weights, dominated
        // by one heavy phase (as the real speed test dominates a real full
        // run — 65-115s against single-digit seconds for everything else).
        // Walking every phase from pending through running to done, in
        // order, must reach exactly 1.0: `doneWeight` and `totalWeight`
        // accumulate the same terms in the same order once every phase is
        // `.done`, so they are bit-for-bit equal, not just "close".
        let full = PhaseWeights(samples: [
            "full": ["iface": [100], "gateway": [200], "wifi": [150], "speedtest": [90_000]],
        ])
        let fullNames = ["iface", "gateway", "wifi", "speedtest"]
        var fullFractions: [Double] = []
        var running = fullNames.map { phase($0, .pending) }
        for index in fullNames.indices {
            running[index].state = .running
            fullFractions.append(full.progress(mode: "full", phases: running,
                                               speedProgress: nil, bufferbloatProgress: nil).fraction)
            running[index].state = .done
            running[index].ms = 1 // learned weight is used regardless of this run's own ms
            fullFractions.append(full.progress(mode: "full", phases: running,
                                               speedProgress: nil, bufferbloatProgress: nil).fraction)
        }
        assertSequence(fullFractions, endsAt: 1.0, "full run, learned weights")

        // Scenario 2: sub-progress inside the heaviest phase (here,
        // "speedtest", weighted 90000 of a 90450 total — ~99.5% of the bar)
        // must visibly move the fraction rather than leaving it pinned at
        // whatever the other phases contributed.
        var atSpeedtest = fullNames.map { phase($0, .done, ms: 1) }
        atSpeedtest[3] = phase("speedtest", .running)
        let atStart = full.progress(mode: "full", phases: atSpeedtest,
                                    speedProgress: 0.0, bufferbloatProgress: nil).fraction
        let atHalf = full.progress(mode: "full", phases: atSpeedtest,
                                   speedProgress: 0.5, bufferbloatProgress: nil).fraction
        let atFull = full.progress(mode: "full", phases: atSpeedtest,
                                   speedProgress: 1.0, bufferbloatProgress: nil).fraction
        check(atStart < atHalf && atHalf < atFull,
              "sub-progress inside the heaviest phase moves the bar (\(atStart) < \(atHalf) < \(atFull))")
        equal(atFull, 1.0, "heaviest phase's sub-progress reaching 1.0 completes the bar")

        // Scenario 3: a "quick"-shaped mode where the speed test is always
        // skipped, so it was never learned — only iface/gateway/wifi have
        // history. The plan still lists it (progress_plan_phases declares
        // the same phases for full and quick — see lib/common.sh), so the
        // bar must re-normalise around it rather than stall short of 1.0.
        let quick = PhaseWeights(samples: [
            "quick": ["iface": [100], "gateway": [200], "wifi": [150]],
        ])
        let beforeSkip = [phase("iface", .done, ms: 100), phase("gateway", .done, ms: 200),
                          phase("wifi", .done, ms: 150), phase("speedtest", .pending)]
        let afterSkip = [phase("iface", .done, ms: 100), phase("gateway", .done, ms: 200),
                         phase("wifi", .done, ms: 150), phase("speedtest", .skipped, ms: nil)]
        let beforeFraction = quick.progress(mode: "quick", phases: beforeSkip,
                                            speedProgress: nil, bufferbloatProgress: nil).fraction
        let afterFraction = quick.progress(mode: "quick", phases: afterSkip,
                                           speedProgress: nil, bufferbloatProgress: nil).fraction
        check(beforeFraction < 1.0, "quick run: still-pending skipped-to-be phase holds the bar below 1.0")
        equal(afterFraction, 1.0, "quick run: skipping the speed test still reaches 1.0")
        check(afterFraction >= beforeFraction, "quick run: resolving to skip never lowers the fraction")

        // Scenario 4: no history at all for this mode. Equal weights, and
        // — the point of `isLearned` — no ETA the app has not earned.
        let unlearned = PhaseWeights()
        let freshPhases = [phase("a", .done, ms: 1), phase("b", .pending), phase("c", .pending)]
        let freshSnapshot = unlearned.progress(mode: "never-seen", phases: freshPhases,
                                               speedProgress: nil, bufferbloatProgress: nil)
        equal(freshSnapshot.isLearned, false, "no history: isLearned is false")
        equal(freshSnapshot.remainingSeconds, nil, "no history: no ETA offered")
        equal(freshSnapshot.fraction, 1.0 / 3.0, "no history: equal weights (1 of 3 phases done)")

        // Scenario 5: `parallel_batch` wraps the ten checks bin/netdiag
        // launches concurrently, so its duration is the wall clock they
        // shared and counting both puts the same seconds in twice. The
        // numbers here are a real `--quick` capture: dns 380, tcp_reach
        // 120, ipv6 18 — and parallel_batch 395 spanning all three.
        let batch = PhaseWeights(samples: [
            "quick": ["dns": [380], "tcp_reach": [120], "ipv6": [18], "parallel_batch": [395]],
        ])
        // Everything inside the batch has landed; the wrapper has not.
        let insideDone = [phase("dns", .done, ms: 380), phase("tcp_reach", .done, ms: 120),
                          phase("ipv6", .done, ms: 18), phase("parallel_batch", .running)]
        let batchSnapshot = batch.progress(mode: "quick", phases: insideDone,
                                           speedProgress: nil, bufferbloatProgress: nil)
        // Without the exclusion this is 518/913 ≈ 0.57 and the bar would
        // still have a "phase" worth 43% of the run left to go — time
        // that has, in fact, already elapsed.
        equal(batchSnapshot.fraction, 1.0,
              "parallel_batch does not double-count the phases it wraps")
        equal(batchSnapshot.remainingSeconds, 0,
              "parallel_batch contributes no time to the ETA")
        // And its stored samples must not skew the fallback estimate used
        // for a phase this mode has never measured.
        let withUnseen = insideDone + [phase("mtu", .pending)]
        let fallbackSnapshot = batch.progress(mode: "quick", phases: withUnseen,
                                              speedProgress: nil, bufferbloatProgress: nil)
        // Fallback = mean of {380, 120, 18} = 172.67 → 173, not the
        // mean of those plus 395 (228) the wrapper would have produced.
        equal(fallbackSnapshot.fraction, 518.0 / 691.0,
              "an overlapping phase's samples stay out of the fallback estimate")
    }

    // MARK: - Filtered-ping legs outside the tiles

    /// TCP-1 (the flag) means the GATEWAY declines pings; ICMP-1 means the
    /// INTERNET pings are dropped. Every surface other than the suitability
    /// tiles used to treat the flag as "internet ping unmeasurable".
    private static func runLegFilteringViewTests() {
        print("\nFiltered-ping legs: ping cells, hop marks, series, attribution, alerts")

        func sample(gw: Double?, inet: Double?, rtt: Double?, flag: Bool, rules: [String]) -> MonitorSample {
            var s = MonitorSample()
            s.gateway.lossPct = gw
            s.internet.lossPct = inet
            s.internet.rttAvgMs = rtt
            s.tcp.anyOk = true
            s.status.icmpFiltered = flag
            s.status.rules = rules
            return s
        }
        // name, sample, expected (gatewayLeg, internetLeg)
        let tcp1 = sample(gw: 100, inet: 0, rtt: 25, flag: true, rules: ["TCP-1"])
        let tcp1FlagOnly = sample(gw: 100, inet: 0, rtt: 25, flag: true, rules: [])
        let icmp1 = sample(gw: 0, inet: 100, rtt: nil, flag: false, rules: ["ICMP-1"])
        let both = sample(gw: 100, inet: 100, rtt: nil, flag: true, rules: ["TCP-1", "ICMP-1"])
        let neither = sample(gw: 0, inet: 0, rtt: 25, flag: false, rules: [])
        let fTcp1 = EffectiveLoss.filtering(sample: tcp1)
        let fFlag = EffectiveLoss.filtering(sample: tcp1FlagOnly)
        let fIcmp1 = EffectiveLoss.filtering(sample: icmp1)
        let fBoth = EffectiveLoss.filtering(sample: both)
        let fNone = EffectiveLoss.filtering(sample: neither)

        // Which hop is marked "Ping blocked" (router = gateway leg, internet = internet leg).
        check(fTcp1.filters(.gateway) && !fTcp1.filters(.internet), "TCP-1 only: the router hop is the one marked blocked")
        check(fFlag.filters(.gateway) && !fFlag.filters(.internet), "icmp_filtered flag alone: router hop blocked, internet hop not")
        check(!fIcmp1.filters(.gateway) && fIcmp1.filters(.internet), "ICMP-1 only: the internet hop is the one marked blocked")
        check(fBoth.filters(.gateway) && fBoth.filters(.internet), "both rules: both hops marked blocked")
        check(!fNone.any, "neither: no hop marked blocked")

        // Internet ping cell: RTT unless the internet leg is filtered.
        check(!PingReadout.internetShowsTCPOk(rtt: 25, filtering: fTcp1), "TCP-1 only with a measured internet RTT: the cell shows the RTT, not TCP ok")
        check(!PingReadout.internetShowsTCPOk(rtt: nil, filtering: fTcp1), "TCP-1 only with no internet RTT: not TCP ok (the cell shows no reply / dash)")
        check(PingReadout.internetShowsTCPOk(rtt: 25, filtering: fIcmp1), "ICMP-1: TCP ok even if an RTT is present")
        check(PingReadout.internetShowsTCPOk(rtt: nil, filtering: fIcmp1), "ICMP-1 with no RTT: TCP ok")
        check(PingReadout.internetShowsTCPOk(rtt: 25, filtering: fBoth), "both: TCP ok")
        check(!PingReadout.internetShowsTCPOk(rtt: 25, filtering: fNone), "neither with an RTT: the RTT")
        check(!PingReadout.internetShowsTCPOk(rtt: nil, filtering: fNone), "neither with no RTT: not TCP ok (the cell shows dash / no reply)")

        // Chart series: blank only when the internet leg is filtered.
        check(PingReadout.internetSeriesValue(for: tcp1) == 25, "TCP-1 only: the internet RTT series is not blanked")
        check(PingReadout.internetSeriesValue(for: tcp1FlagOnly) == 25, "icmp_filtered flag alone: the internet RTT series is not blanked")
        var icmp1WithRtt = icmp1
        icmp1WithRtt.internet.rttAvgMs = 25
        check(PingReadout.internetSeriesValue(for: icmp1WithRtt) == nil, "ICMP-1: the internet RTT series is blanked")
        var bothWithRtt = both
        bothWithRtt.internet.rttAvgMs = 25
        check(PingReadout.internetSeriesValue(for: bothWithRtt) == nil, "both: the internet RTT series is blanked")
        check(PingReadout.internetSeriesValue(for: neither) == 25, "neither: the internet RTT series is plotted")

        // Menu bar.
        check(MenuBarLabel.formatPing(internetRtt: 25, gatewayRtt: nil, filtering: fTcp1) == "25ms", "menu bar, TCP-1 only: shows the internet RTT")
        check(MenuBarLabel.formatPing(internetRtt: 25, gatewayRtt: 5, filtering: fTcp1) == "25ms", "menu bar, TCP-1 only: internet RTT wins over a gateway figure")
        check(MenuBarLabel.formatPing(internetRtt: nil, gatewayRtt: 5, filtering: fIcmp1) == "5ms", "menu bar, ICMP-1 only: falls back to the gateway RTT")
        check(MenuBarLabel.formatPing(internetRtt: 25, gatewayRtt: 5, filtering: fBoth) == "TCP ok", "menu bar, both: TCP ok")
        check(MenuBarLabel.formatPing(internetRtt: 25, gatewayRtt: 5, filtering: fNone) == "25ms", "menu bar, neither: unchanged")

        // Hop attribution: TCP-1 drops the gateway loss, ICMP-1 drops the internet loss.
        let tcp1Res = HopAttributionResolver.resolve(
            rules: ["TCP-1"], isWifi: true, wifiRSSI: -50, gatewayRTT: nil, gatewayLoss: 100.0, inetRTT: 25, inetLoss: 40.0)
        check(tcp1Res.ispHealth == .critical, "TCP-1 only: the measured internet loss is kept (ISP critical)")
        check(tcp1Res.routerHealth == .healthy, "TCP-1 only: the unmeasurable gateway loss is dropped (router healthy)")
        let tcp1Clean = HopAttributionResolver.resolve(
            rules: ["TCP-1"], isWifi: true, wifiRSSI: -50, gatewayRTT: nil, gatewayLoss: 100.0, inetRTT: 25, inetLoss: 0.0)
        check(tcp1Clean.culprit == .none && tcp1Clean.routerHealth == .healthy && tcp1Clean.ispHealth == .healthy,
              "TCP-1 only with clean internet: all clear")
        let icmp1Res = HopAttributionResolver.resolve(
            rules: ["ICMP-1"], isWifi: true, wifiRSSI: -50, gatewayRTT: 2, gatewayLoss: 30.0, inetRTT: nil, inetLoss: 100.0)
        check(icmp1Res.ispHealth == .healthy, "ICMP-1 only: the unmeasurable internet loss is dropped (ISP healthy)")
        check(icmp1Res.routerHealth == .critical, "ICMP-1 only: the measured gateway loss is kept (router critical)")
        let bothRes = HopAttributionResolver.resolve(
            rules: ["TCP-1", "ICMP-1"], isWifi: true, wifiRSSI: -50, gatewayRTT: nil, gatewayLoss: 100.0, inetRTT: nil, inetLoss: 100.0)
        check(bothRes.routerHealth == .healthy && bothRes.ispHealth == .healthy, "both: neither loss figure is trusted")
        let neitherRes = HopAttributionResolver.resolve(
            rules: [], isWifi: true, wifiRSSI: -50, gatewayRTT: 2, gatewayLoss: 0.0, inetRTT: 30, inetLoss: 20.0)
        check(neitherRes.ispHealth == .critical, "neither: internet loss is judged as before")
        // From a live sample carrying only the flag (no rule list): the flag is TCP-1.
        let flagRes = HopAttributionResolver.resolve(
            sample: sample(gw: 100, inet: 40, rtt: 25, flag: true, rules: []))
        check(flagRes.ispHealth == .critical, "flag-only sample: internet loss is kept")
        check(flagRes.routerHealth == .healthy, "flag-only sample: gateway loss is dropped")

        // Alerts: only the alert about the filtered leg is suppressed.
        if let inetAlert = AlertDefinition.byID("internet-degraded"),
           let gwAlert = AlertDefinition.byID("wifi-unstable"),
           let lost = AlertDefinition.byID("connection-lost") {
            check(!inetAlert.suppressedByICMPFilter(fTcp1), "TCP-1 only: an internet-loss alert is not suppressed")
            check(gwAlert.suppressedByICMPFilter(fTcp1), "TCP-1 only: a gateway-loss alert is suppressed")
            check(inetAlert.suppressedByICMPFilter(fIcmp1), "ICMP-1 only: an internet-loss alert is suppressed")
            check(!gwAlert.suppressedByICMPFilter(fIcmp1), "ICMP-1 only: a gateway-loss alert is not suppressed")
            check(inetAlert.suppressedByICMPFilter(fBoth) && gwAlert.suppressedByICMPFilter(fBoth), "both: both loss alerts suppressed")
            check(!inetAlert.suppressedByICMPFilter(fNone) && !gwAlert.suppressedByICMPFilter(fNone), "neither: no loss alert suppressed")
            check(!inetAlert.suppressedByICMPFilter(fFlag), "flag alone: an internet-loss alert is not suppressed")
            check(!lost.suppressedByICMPFilter(fBoth), "connection-lost is never suppressed by a ping filter")
        } else {
            check(false, "alert definitions internet-degraded, wifi-unstable, connection-lost exist")
        }
    }

    // MARK: - Filtered-ping loss and tile agreement

    /// Regression for the dropdown that said "Frequent cutouts" over a green
    /// Gaming "Smooth" tile because `icmp_filtered` was set on a link that
    /// really was losing packets.
    private static func runLossFilteringTests() {
        print("\nFiltered-ping loss and tile agreement")

        func sample(gw: Double?, inet: Double?, rtt: Double?, jitter: Double?, filtered: Bool, rules: [String]) -> MonitorSample {
            var s = MonitorSample()
            s.gateway.lossPct = gw
            s.internet.lossPct = inet
            s.internet.rttAvgMs = rtt
            s.internet.rttJitterMs = jitter
            s.tcp.anyOk = true
            s.status.icmpFiltered = filtered
            s.status.rules = rules
            return s
        }
        /// Exactly what the coordinator does: derive the filtering, compute the
        /// one effective loss, hand both to the engine.
        func effective(_ s: MonitorSample, roam: Bool = false) -> Double? {
            EffectiveLoss.compute(
                internetLoss: s.internet.lossPct, gatewayLoss: s.gateway.lossPct,
                filtering: EffectiveLoss.filtering(sample: s), hasRecentRoam: roam)
        }
        func tiles(_ s: MonitorSample) -> [SuitabilityEngine.Item] {
            SuitabilityEngine.evaluateAll(.init(
                monitorSample: s, firedRules: s.status.rules,
                currentJitter: s.internet.rttJitterMs, effectiveLoss: effective(s),
                lossFiltering: EffectiveLoss.filtering(sample: s)))
        }
        func tile(_ items: [SuitabilityEngine.Item], _ id: String) -> SuitabilityEngine.Item? {
            items.first { $0.id == id }
        }
        func subtitle(_ s: MonitorSample, _ items: [SuitabilityEngine.Item]) -> String {
            SuitabilityEngine.synthesizeDegradedExperience(
                items: items, monitorSample: s, currentJitter: s.internet.rttJitterMs,
                effectiveLoss: effective(s), lossFiltering: EffectiveLoss.filtering(sample: s))?.subtitle ?? ""
        }

        // Screenshot case: 58% gateway, 61% internet, 116 ms jitter, flag set.
        let bad = sample(gw: 58, inet: 61, rtt: 40, jitter: 116, filtered: true, rules: ["TCP-1"])
        let badItems = tiles(bad)
        let gaming = tile(badItems, "gaming")
        check(gaming?.verdict != .good, "screenshot case: Gaming is not good with 61% loss and the flag set")
        check(gaming?.status != "Smooth", "screenshot case: Gaming does not say Smooth")
        for id in ["calls", "streaming", "browsing", "gaming"] {
            let v = tile(badItems, id)?.verdict
            check(v == .broken || v == .degraded, "screenshot case: \(id) tile agrees the link is bad")
        }
        let badSub = subtitle(bad, badItems)
        check(!badSub.contains("fine"), "screenshot case: subtitle claims nothing is fine (\(badSub))")

        // Genuinely filtered gateway: gateway ping 100% lost, internet clean.
        let hotel = sample(gw: 100, inet: 0, rtt: 25, jitter: 3, filtered: true, rules: ["TCP-1"])
        check(effective(hotel) == 0, "filtered gateway: effective loss ignores the gateway's 100%")
        check(tiles(hotel).allSatisfy { $0.verdict == .good || $0.verdict == .unknown || $0.verdict == .unmeasured },
              "filtered gateway: no tile reports a loss-driven broken/degraded")
        check(tile(tiles(hotel), "gaming")?.verdict == .good, "filtered gateway: Gaming is good off real RTT")
        // Gateway filtered, internet not yet measured: unknown, never the raw 100.
        let hotelNoInet = sample(gw: 100, inet: nil, rtt: nil, jitter: nil, filtered: true, rules: ["TCP-1"])
        check(effective(hotelNoInet) == nil, "filtered gateway + no internet figure: effective loss is unknown (nil)")
        check(tile(tiles(hotelNoInet), "gaming")?.verdict == .unknown,
              "filtered gateway + no RTT: Gaming remains unknown")

        // ICMP-1: internet pings blocked wholesale, TCP fine. Internet loss is unmeasurable.
        let blocked = sample(gw: 0, inet: 100, rtt: nil, jitter: nil, filtered: false, rules: ["ICMP-1"])
        check(effective(blocked) == 0, "ICMP-1: effective loss ignores the internet's 100%, keeps the gateway's 0")
        let blockedItems = tiles(blocked)
        check(tile(blockedItems, "gaming")?.status != "Rubberbanding",
              "ICMP-1: Gaming is not Rubberbanding off the unmeasurable 100%")
        check(tile(blockedItems, "gaming")?.verdict == .unknown,
              "ICMP-1: unmeasured latency cannot establish gaming quality")
        check(tile(blockedItems, "browsing")?.verdict != .broken && tile(blockedItems, "streaming")?.verdict != .broken,
              "ICMP-1: unknown loss does not imply browsing or streaming is broken")
        // Engine falls back safely even if a caller passes no effective loss.
        let blockedRaw = SuitabilityEngine.evaluateAll(.init(monitorSample: blocked, firedRules: ["ICMP-1"]))
        check(blockedRaw.allSatisfy { $0.verdict != .broken }, "ICMP-1: no raw-figure fallback when effectiveLoss is nil")
        // Both legs filtered: unknown, not 0 and not the raw figure.
        let both = sample(gw: 100, inet: 100, rtt: nil, jitter: nil, filtered: true, rules: ["TCP-1", "ICMP-1"])
        check(effective(both) == nil, "both legs filtered: effective loss is unknown (nil)")
        check(tile(tiles(both), "streaming")?.verdict == .unknown,
              "both legs filtered: streaming needs bandwidth or measurable loss evidence")

        // Unfiltered sanity.
        let healthy = sample(gw: 0, inet: 0, rtt: 12, jitter: 2, filtered: false, rules: [])
        check(effective(healthy) == 0, "unfiltered: zero loss stays zero")
        check(tile(tiles(healthy), "gaming")?.verdict == .good, "unfiltered: Gaming good with 0% loss and low ping")
        check(tile(tiles(healthy), "gaming")?.status == "Responsive", "unfiltered: Gaming keeps the Responsive wording")
        let lossy = sample(gw: 0, inet: 30, rtt: 12, jitter: 2, filtered: false, rules: [])
        check(effective(lossy) == 30, "unfiltered: real internet loss is still reported")
        check(tile(tiles(lossy), "gaming")?.verdict == .broken, "unfiltered: real loss still breaks Gaming")
        // Existing behaviours kept: roam blip and clean-internet control-plane loss.
        let roamBlip = sample(gw: 6, inet: 3, rtt: 12, jitter: 2, filtered: false, rules: [])
        check(effective(roamBlip, roam: true) == 3, "roam blip on the gateway is not attributed above measured internet loss")
        let unmeasuredRoamBlip = sample(gw: 6, inet: nil, rtt: 12, jitter: 2, filtered: false, rules: [])
        check(effective(unmeasuredRoamBlip, roam: true) == 6, "unmeasured internet leg is not fabricated as 0% loss during a roam")
        let cpRate = sample(gw: 40, inet: 0, rtt: 12, jitter: 2, filtered: false, rules: [])
        check(effective(cpRate) == 0, "clean internet: gateway loss is control-plane rate limiting")

        // Browsing no longer decides from one dns.ok / tcp.anyOk sample. On
        // 2026-10-08 a flood of new flows made the tile alternate between
        // "DNS failing" and "Web blocked" on whichever probe lost the cycle.
        var oneLost = sample(gw: 0, inet: 0, rtt: 60, jitter: 2, filtered: false, rules: [])
        oneLost.dns.ok = false
        oneLost.dns.elapsedMs = 2100
        oneLost.tcp.anyOk = false
        let oneLostBrowsing = tile(tiles(oneLost), "browsing")
        check(oneLostBrowsing?.verdict != .broken, "browsing: one lost lookup and one refused connect do not break the tile")
        check(oneLostBrowsing?.status != "DNS failing" && oneLostBrowsing?.status != "Web blocked",
              "browsing: the old single-probe labels are gone")
        check(oneLostBrowsing?.status != "Slow lookups", "browsing: a failed lookup's timeout is not 'slow DNS'")
        let connCatalogJSON = #"{"schema":6,"rules":[{"id":"CONN-1","title":"Some new connections are failing","severity":"warn","blurb":"New connections from this Mac are being refused or dropped. Pings are clean.","impacts":{"browsing":"degraded"}}]}"#
        let connCatalog = try? JSONDecoder().decode(RulesCatalog.self, from: Data(connCatalogJSON.utf8))
        var connSample = oneLost
        connSample.status.rules = ["CONN-1"]
        let connItems = SuitabilityEngine.evaluateAll(.init(
            monitorSample: connSample, catalog: connCatalog, firedRules: ["CONN-1"],
            currentJitter: 2, effectiveLoss: 0, lossFiltering: EffectiveLoss.filtering(sample: connSample)))
        let connBrowsing = tile(connItems, "browsing")
        check(connBrowsing?.verdict == .degraded, "CONN-1: browsing is degraded, not broken (new connections fail intermittently)")
        check(connBrowsing?.status == "Some new connections are failing", "CONN-1: the tile shows the CLI's own title")
        check(connBrowsing?.metric == "0% loss", "CONN-1: the tile's number is the clean ping figure")
        check(connBrowsing?.consequence == "New connections from this Mac are being refused or…",
              "CONN-1: the consequence line condenses the CLI's first sentence to fit the card")
        let connSub = SuitabilityEngine.synthesizeDegradedExperience(
            items: connItems, monitorSample: connSample, currentJitter: 2,
            effectiveLoss: 0, lossFiltering: EffectiveLoss.filtering(sample: connSample))
        check(connSub?.headline == "Some new connections are failing", "CONN-1: the headline is the CLI's title, not a Swift sentence")

        // Subtitle suffix names only activities that are actually good.
        func item(_ id: String, _ v: RunSnapshot.SuitabilityRow.Verdict) -> SuitabilityEngine.Item {
            .init(id: id, title: id, icon: "x", status: "s", metric: "m", tint: Theme.ColorToken.muted, verdict: v)
        }
        func callsOnlySub(streaming: RunSnapshot.SuitabilityRow.Verdict, browsing: RunSnapshot.SuitabilityRow.Verdict) -> String {
            SuitabilityEngine.synthesizeDegradedExperience(
                items: [item("calls", .broken), item("gaming", .good), item("streaming", streaming), item("browsing", browsing)],
                monitorSample: healthy)?.subtitle ?? ""
        }
        check(callsOnlySub(streaming: .good, browsing: .good).hasSuffix(" · Browsing & streaming fine"),
              "headline suffix keeps its wording when browsing and streaming are good")
        check(callsOnlySub(streaming: .unknown, browsing: .good).hasSuffix(" · Browsing fine"),
              "headline suffix drops an activity whose tile is not good")
        check(!callsOnlySub(streaming: .degraded, browsing: .broken).contains("fine"),
              "headline suffix is omitted when no named activity is good")
    }

    // MARK: - Suitability rows and rules-catalog fix fields
    //
    // Both decode leniently, for the reason the commit that added them
    // states: the app bundles its own CLI but can be pointed at an older
    // one via `netdiagBinaryPath`, and a report missing a block must cost
    // one panel, never the whole run. These checks are what makes that a
    // guarantee rather than an intention — a document with no `suitability`
    // key, or a verdict string this build has never seen, has to come out
    // the other side as a normal (if partial) run, not a decode failure.

    /// `SuitabilityPanel`'s mappings. They are static on the view
    /// precisely so they can be called here: this harness cannot construct
    /// a SwiftUI view, so anything buried in a body is unreachable — the
    /// same constraint that put `StageResolver` and `FullCheckPolicy` in
    /// their own files.
    private static func runSuitabilityPanelTests() {
        print("\nSuitability panel mappings")

        typealias V = RunSnapshot.SuitabilityRow.Verdict
        let all: [V] = [.good, .degraded, .broken, .unmeasured, .unknown]

        // Every verdict gets its own word and its own glyph. A duplicate
        // in either would make two different answers look identical.
        check(Set(all.map(SuitabilityPanel.word)).count == all.count,
              "each verdict maps to a distinct word")
        check(Set(all.map(SuitabilityPanel.symbol)).count == all.count,
              "each verdict maps to a distinct symbol")

        // Colour is never the only signal (see MenuBarLabel.dot). The two
        // verdicts that share a tint — unmeasured and unknown — must still
        // differ in shape, and the three coloured ones must differ from
        // each other in shape too, so the panel reads in monochrome.
        check(SuitabilityPanel.symbol(.unmeasured) != SuitabilityPanel.symbol(.unknown),
              "the two secondary-tinted verdicts still differ in shape")

        let activities = ["calls", "streaming", "gaming", "vpn", "browsing"]
        check(Set(activities.map(SuitabilityPanel.activitySymbol)).count == activities.count,
              "each activity in the visual strip has a distinct icon")
        check(SuitabilityPanel.activitySymbol("future-activity") == "network",
              "an activity from a newer CLI keeps a generic fallback icon")

        // The reason line: the CLI's own sentence wins; otherwise the
        // rules that decided it; otherwise nothing at all.
        var row = RunSnapshot.SuitabilityRow()
        row.unmeasuredReason = "This check didn't run the speed test."
        row.because = ["B1"]
        check(SuitabilityPanel.detail(row) == "This check didn't run the speed test.",
              "an unmeasured reason outranks the rule list")

        row.unmeasuredReason = nil
        check(SuitabilityPanel.detail(row) == "because B1",
              "a fired rule is cited when there is no unmeasured reason")

        row.because = ["G3", "G2"]
        check(SuitabilityPanel.detail(row) == "because G3, G2",
              "several rules are joined in the order the CLI gave them")

        row.because = []
        check(SuitabilityPanel.detail(row) == nil,
              "a good row with nothing to cite gets no reason line")

        // An empty reason string is not a reason. The CLI emits null, but
        // a future one emitting "" must not produce a blank second line.
        row.unmeasuredReason = ""
        check(SuitabilityPanel.detail(row) == nil,
              "an empty reason string is treated as absent, not printed blank")
    }

    private static func runSuitabilityAndFixFieldTests() {
        print("\nSuitability rows + rules-catalog fix fields")

        func decodeSnapshot(_ json: String) -> RunSnapshot? {
            guard let data = json.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(RunSnapshot.self, from: data)
        }
        func decodeCatalog(_ json: String) -> RulesCatalog? {
            guard let data = json.data(using: .utf8) else { return nil }
            return try? JSONDecoder().decode(RulesCatalog.self, from: data)
        }

        // 1. A `broken` row and an `unmeasured` row decode: verdicts map
        // correctly, `because` survives, `unmeasuredReason` is non-nil on
        // the unmeasured row and nil on the other.
        let withRows = decodeSnapshot("""
        {"suitability": [
          {"activity": "calls", "label": "Video & voice calls", "verdict": "broken",
           "because": ["G2"], "unmeasured_reason": null},
          {"activity": "streaming", "label": "Streaming", "verdict": "unmeasured",
           "because": [], "unmeasured_reason": "This check didn't run the speed test."}
        ]}
        """)
        equal(withRows?.suitability.count, 2, "two suitability rows decode")
        equal(withRows?.suitability.first?.verdict, .broken, "broken verdict maps correctly")
        equal(withRows?.suitability.first?.because, ["G2"], "because survives decode")
        equal(withRows?.suitability.first?.unmeasuredReason, nil,
              "a measured row's unmeasuredReason is nil")
        equal(withRows?.suitability.last?.verdict, .unmeasured, "unmeasured verdict maps correctly")
        equal(withRows?.suitability.last?.unmeasuredReason,
              "This check didn't run the speed test.",
              "unmeasuredReason is non-nil on the unmeasured row")

        // 2. No `suitability` key at all decodes as an empty array, not a
        // throw — the missing-block case an older bundled CLI produces.
        let noSuitability = decodeSnapshot("{\"version\": \"0.9.0\"}")
        check(noSuitability != nil, "a document with no suitability key still decodes")
        check(noSuitability?.suitability.isEmpty ?? false,
              "missing suitability key decodes as [], not a throw")

        // 3. An unrecognised verdict string does not throw the whole decode.
        let unknownVerdict = decodeSnapshot("""
        {"suitability": [
          {"activity": "gaming", "label": "Gaming", "verdict": "excellent",
           "because": [], "unmeasured_reason": null}
        ]}
        """)
        equal(unknownVerdict?.suitability.count, 1,
              "a row with an unrecognised verdict still decodes")
        equal(unknownVerdict?.suitability.first?.verdict, .unknown,
              "an unrecognised verdict maps to .unknown rather than throwing")

        // 4. A catalog rule decodes fix, fixAway, fixTarget; a rule with no
        // fix_away leaves it nil.
        let catalog = decodeCatalog("""
        {"schema": 5, "rules": [
          {"id": "G2", "title": "Router dropping packets",
           "impacts": {"calls": "broken", "browsing": "degraded"},
           "fix": "Reboot the router: unplug it, wait ten seconds, plug it back in.",
           "fix_away": "Ask whoever runs this network to restart the router.",
           "fix_target": "your_router"},
          {"id": "VPN-1", "title": "VPN active",
           "fix": "Nothing to do — this is expected.", "fix_target": "nobody"}
        ]}
        """)
        equal(catalog?["G2"]?.fix,
              "Reboot the router: unplug it, wait ten seconds, plug it back in.",
              "a rule decodes fix")
        equal(catalog?["G2"]?.fixAway,
              "Ask whoever runs this network to restart the router.",
              "a rule decodes fix_away")
        equal(catalog?["G2"]?.fixTarget, "your_router", "a rule decodes fix_target")
        equal(catalog?["G2"]?.impacts?["calls"], "broken", "a rule decodes impacts")
        equal(catalog?["VPN-1"]?.fix, "Nothing to do — this is expected.",
              "a rule with fix_target nobody still has a fix")
        equal(catalog?["VPN-1"]?.fixAway, nil,
              "a rule with no fix_away leaves it nil rather than a fabricated default")

        // 5. A catalog from an older CLI with none of the three fields (and
        // no `impacts`) still decodes.
        let oldCatalog = decodeCatalog("""
        {"schema": 3, "rules": [
          {"id": "G2", "title": "Router dropping packets", "category": "router",
           "severity": "critical", "scope": "both",
           "blurb": "Packets are being dropped between your Mac and your router.",
           "doc": "DIAGNOSIS-RULES.md#g2--gateway-loss-with-healthy-wifi"}
        ]}
        """)
        check(oldCatalog != nil, "a pre-schema-5 catalog still decodes")
        equal(oldCatalog?["G2"]?.title, "Router dropping packets",
              "a pre-schema-5 catalog keeps decoding its existing fields")
        equal(oldCatalog?["G2"]?.fix, nil, "fix is nil against a pre-schema-5 catalog")
        equal(oldCatalog?["G2"]?.fixAway, nil, "fix_away is nil against a pre-schema-5 catalog")
        equal(oldCatalog?["G2"]?.fixTarget, nil, "fix_target is nil against a pre-schema-5 catalog")
        equal(oldCatalog?["G2"]?.impacts, nil, "impacts is nil against a pre-schema-5 catalog")

        // 6. LAN block decoding: arpActiveCount decodes directly and via helper
        let snapWithLAN = decodeSnapshot("""
        {"lan": {"arp_active_count": 18}}
        """)
        equal(snapWithLAN?.lan?.arpActiveCount, 18, "lan.arpActiveCount decodes integer")
        equal(snapWithLAN?.arpActiveCount, 18, "snapshot.arpActiveCount reflects lan.arpActiveCount")

        let snapWithoutLAN = decodeSnapshot("{}")
        equal(snapWithoutLAN?.lan?.arpActiveCount, nil, "missing lan block leaves lan nil")
        equal(snapWithoutLAN?.arpActiveCount, nil, "missing lan block leaves arpActiveCount nil")
    }

    // MARK: - 2. Stage-card visual contract (offscreen render → PNG)

    /// A stand-in for the dropdown's stage card, driven by the same
    /// `StageResolver.Stage` the real `DropdownView` consumes. The colour,
    /// icon and title per stage match the dropdown's stage views; the body
    /// is representative prose so the snapshot shows how a real card reads.
    private struct StageCardSnapshot: View {
        let stage: StageResolver.Stage
        let bodyText: String

        var body: some View {
            card.frame(width: 340, height: 80)
        }

        @ViewBuilder private var card: some View {
            switch stage {
            case .healthy:
                content(icon: "checkmark.circle.fill", tint: .green,
                        title: "All good — watching", tertiary: "Nothing has changed in 3h 12m")
                    .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            case .noLink:
                content(icon: NoLinkCopy.icon, tint: .red,
                        title: NoLinkCopy.headline, tertiary: "")
                    .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            case .watching(let sev):
                let critical = sev == .critical
                content(icon: critical ? "exclamationmark.triangle.fill" : "exclamationmark.triangle",
                        tint: critical ? .red : .orange,
                        title: critical ? "Detecting a network problem" : "Watching — something needs attention",
                        tertiary: critical ? "Confirming before notifying you…" : "Will alert if this keeps up.")
                    .background((critical ? Color.red : Color.orange).opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 10))
            case .alerted(let alert):
                // Never a stand-in: the alerted card is the one whose
                // colour was wrong, so this arm defers to the real view
                // rather than keeping a second copy of it that could
                // agree with the bug. (`runSnapshots` renders these
                // directly, once per severity — this arm exists so the
                // switch stays exhaustive and honest.)
                AlertStageCard(alert: alert)
            case .testing:
                content(icon: "circle.dashed", tint: .accentColor,
                        title: "Checking…", tertiary: "pinging the gateway")
                    .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            case .arrived:
                // Same treatment as `.testing` — same icon, same tint. The
                // only difference is the title, because the only
                // difference is who asked for the check.
                content(icon: "circle.dashed", tint: .accentColor,
                        title: "Checking a new network", tertiary: "pinging the gateway")
                    .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            case .notReporting:
                content(icon: "exclamationmark.triangle", tint: .orange,
                        title: StaleSampleCopy.headline, tertiary: "no recent reading")
                    .background(Color.orange.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            case .checking:
                content(icon: "hourglass", tint: .secondary,
                        title: "Checking connection…", tertiary: "waiting for a live reading")
                    .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            case .paused(let reason):
                content(icon: "pause.circle.fill", tint: .secondary,
                        title: "Monitoring paused", tertiary: reason ?? "")
                    .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            case .skewed:
                content(icon: "exclamationmark.triangle", tint: .yellow,
                        title: "The netdiag command needs attention", tertiary: "cli too old")
                    .background(Color.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            case .resolved(let res):
                content(icon: res.icon, tint: .green,
                        title: res.title, tertiary: res.message)
                    .background(Color.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            case .degraded(let deg):
                content(icon: deg.isCritical ? "exclamationmark.triangle.fill" : "exclamationmark.triangle",
                        tint: deg.isCritical ? .red : .orange,
                        title: deg.headline, tertiary: deg.subtitle)
                    .background((deg.isCritical ? Color.red : Color.orange).opacity(0.08),
                                in: RoundedRectangle(cornerRadius: 10))
            }
        }

        private func content(icon: String, tint: Color, title: String, tertiary: String) -> some View {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Image(systemName: icon).foregroundStyle(tint)
                    Text(title).font(.callout).fontWeight(.semibold)
                }
                Text(bodyText).font(.caption).foregroundStyle(.secondary)
                if !tertiary.isEmpty {
                    Text(tertiary).font(.caption2).foregroundStyle(.tertiary)
                }
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// Render a SwiftUI view to an NSImage offscreen via NSHostingView +
    /// `cacheDisplay`. Captures the layer without a window for static
    /// content; called after launch so NSApplication is already up.
    private static func renderImage(_ view: some View, size: NSSize, appearance: NSAppearance? = nil) -> NSImage? {
        let hosting = NSHostingView(rootView: view)
        if let appearance {
            hosting.appearance = appearance
        }
        hosting.frame = NSRect(origin: .zero, size: size)
        hosting.layoutSubtreeIfNeeded()
        guard let rep = hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds) else {
            return nil
        }
        hosting.cacheDisplay(in: hosting.bounds, to: rep)
        let image = NSImage(size: size)
        image.addRepresentation(rep)
        return image
    }

    static func runSnapshots() {
        print("Render stage-card snapshots:")
        let dir = "/tmp/opencode/verify"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let cases: [(String, StageResolver.Stage, String)] = [
            ("healthy",           .healthy,                                  "Watching for changes."),
            ("degraded",          .degraded(.init(headline: "Unstable for calls & gaming", subtitle: "4% packet loss · 56ms jitter to router", isCritical: true)), "4% packet loss · 56ms jitter to router"),
            ("watching-warn",     .watching(severity: .warn),                "You're losing a few packets to your router."),
            ("watching-critical", .watching(severity: .critical),            "Your Mac has no internet connection at all."),
            ("no-link",           .noLink,                                   "Nothing is joined: no WiFi network is associated and no ethernet cable is carrying a link."),
            // `.alerted` is deliberately absent: it is rendered above from
            // the real `AlertStageCard`, once per severity band.
            ("paused",            .paused("display sleeping"),               "Monitoring is off while the display sleeps."),
            ("skewed",            .skewed("netdiag CLI is too old"),         "The bundled netdiag is older than this app expects."),
            ("testing",           .testing,                                  "Running a full check…"),
            ("checking",          .checking,                                 "Waiting for a live reading…"),
            ("resolved",          .resolved(.init(title: "Wi-Fi Improved", message: "Moved from 2.4 GHz to 5 GHz (Ch 52).")), "Moved from 2.4 GHz to 5 GHz (Ch 52)."),
        ]
        // The alerted stage is rendered from `AlertStageCard` — the real
        // view the dropdown and Activity both use — rather than from the
        // stand-in below, and once per severity band. The stand-in only
        // ever drew the critical case, which is exactly how every alert
        // wearing critical-red survived unnoticed: a warn-severity BL-1
        // and a rule-less "public IP changed" looked identical to a dead
        // connection, while the lower-priority `.watching` card rendered
        // the same warn condition in amber two lines up.
        let alertCases: [(String, StageResolver.AlertSnapshot)] = [
            ("alert-critical", .init(title: "No internet connection",
                                     body: "Checking what happened…",
                                     raisedAt: Date(), rules: ["P1"], severityRank: 3)),
            ("alert-warn",     .init(title: "Slower than usual",
                                     body: "Download is well below this network's usual range.",
                                     raisedAt: Date(), rules: ["BL-1"], severityRank: 2)),
            ("alert-info",     .init(title: "Your public IP address changed",
                                     body: "", raisedAt: Date(), rules: [], severityRank: 0)),
            ("alert-unranked", .init(title: "Connection is unstable",
                                     body: "Checking whether it's your Wi-Fi or your router…",
                                     raisedAt: Date(), rules: ["G2"], severityRank: 0)),
            ("alert-captive-portal", .init(title: "This network needs you to sign in",
                                           body: "Open your browser to sign in to this network.",
                                           raisedAt: Date(), rules: [], severityRank: 1,
                                           id: "captive-portal")),
        ]
        for (name, alert) in alertCases {
            let height: CGFloat = (name == "alert-captive-portal") ? 116 : 88
            guard let image = renderImage(
                AlertStageCard(alert: alert, moreCount: 0, onOpen: {})
                    .frame(width: 340).padding(4),
                size: NSSize(width: 348, height: height)) else {
                print("  \u{2718} \(name) — could not allocate bitmap representation")
                failures.append("render-\(name)")
                continue
            }
            writePNG(image, to: "\(dir)/stage-\(name).png", name: name)
        }

        for (name, stage, body) in cases {
            guard let image = renderImage(StageCardSnapshot(stage: stage, bodyText: body),
                                          size: NSSize(width: 340, height: 80)) else {
                print("  \u{2718} \(name) — could not allocate bitmap representation")
                failures.append("render-\(name)")
                continue
            }
            writePNG(image, to: "\(dir)/stage-\(name).png", name: name)
        }
    }

    /// The arrival card, rendered offscreen per state, for the same reason
    /// the stage cards are: the card at the top of Home cannot be
    /// screenshotted from the menu-bar dropdown, and joining seven
    /// different networks to see seven states is not a workflow.
    ///
    /// `progress: nil` on the `.checking` states deliberately — the scan
    /// progress rows have their own coverage, and a live `ScanProgress`
    /// cannot be constructed here without a running child process. What is
    /// being checked is the card's own copy and layout.
    private static func renderArrivalCards() {
        print("Render arrival-card snapshots:")
        let dir = "/tmp/opencode/verify"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let now = Date()
        let cases: [(String, ArrivalState, ArrivalCopy.Intent)] = [
            ("unchecked-starting",  .unchecked, .starting),
            ("unchecked-queued",    .unchecked, .waitingForAnotherCheck),
            ("unchecked-manual",    .unchecked, .notAutomatic),
            ("checking-full",       .checking(depth: .full, startedAt: now), .starting),
            ("checking-quick",      .checking(depth: .quick, startedAt: now), .starting),
            ("declined-hotspot",    .declined(depth: .quick, reason: .hotspot, at: now), .starting),
            ("declined-unhealthy",  .declined(depth: .quick, reason: .unhealthy, at: now), .starting),
        ]
        for (name, state, intent) in cases {
            // Taller than the stage cards: the hotspot and unhealthy copy
            // run to three or four lines plus a button, where a stage card
            // is one line plus a title.
            // Everything about the two pins below is the harness, not the
            // card. `renderImage` hosts a view with no window and no
            // appearance, and semantic colours then resolve dark. The stage
            // cards survive that only because they paint concrete
            // `Color.gray` fills; `Theme.cardStyle` uses `.quaternary` and
            // the card's text uses the default foreground, so unpinned this
            // drew white text over an unresolved fill and the PNG came out
            // blank — which is what the first run of this actually
            // produced.
            //
            // `.environment` goes *outside* `.background`, which is load
            // bearing and was wrong the first time. A background's content
            // inherits the environment from above the `.background`
            // modifier, not from the subtree it sits behind — so with the
            // scheme pinned on the inside, the card's text resolved light
            // while its backdrop resolved dark and the PNG came out
            // dark-on-dark, looking like a real contrast bug.
            let card = ArrivalCard(state: state, network: "SB Airbnb",
                                   progress: nil, intent: intent, onRunFullCheck: {})
                .frame(width: 360).padding(4)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, .light)
            guard let image = renderImage(card, size: NSSize(width: 368, height: 190)) else {
                print("  \u{2718} arrival-\(name) — could not allocate bitmap representation")
                failures.append("render-arrival-\(name)")
                continue
            }
            writePNG(image, to: "\(dir)/arrival-\(name).png", name: "arrival-\(name)")
        }
    }

    /// The repair button, its confirmation, and the two outcomes, rendered
    /// from the JSON shape the CLI emits (`diagnosis[].repairs`) rather than
    /// from hand-built models, so the decode is checked on the way. The
    /// sentences in the fixture are the CLI's (`lib/repairs.sh`); none of
    /// them exists in the app.
    private static func renderRepairPanels() {
        print("Render repair snapshots:")
        let dir = "/tmp/opencode/verify"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let json = """
        {"rule":"SOCK-1","severity":"critical",
         "summary":"This Mac has run out of room to make new network connections, so it can't look up website names. That is a fault on this Mac itself, not in your Wi-Fi, router or internet service, so restarting the router will not help. Quit Spotify (it is holding 9200 connections open), or restart this Mac.",
         "repairs":[{"id":"quit-app","label":"Quit Spotify",
           "confirm":"Spotify will be asked to close, the same as choosing Quit from its menu. If it has unsaved work it may ask you what to do first. Nothing else on your Mac is changed.",
           "admin":false,"recheck":"now",
           "if_unfixed":"Restart this Mac. Closing Spotify may not have been enough, or something else may be using up the connections. A restart clears all of them.",
           "params":{"bundle_id":"com.spotify.client"}}]}
        """
        let diag: RunSnapshot.Diagnosis
        do {
            diag = try JSONDecoder().decode(RunSnapshot.Diagnosis.self, from: Data(json.utf8))
        } catch {
            print("  decode error: \(error)")
            check(false, "repairs: diagnosis[].repairs decodes from the CLI's JSON shape")
            return
        }
        guard let repair = diag.repairs?.first else {
            check(false, "repairs: diagnosis[].repairs decodes from the CLI's JSON shape")
            return
        }
        check(repair.id == "quit-app" && repair.label == "Quit Spotify"
              && repair.params["bundle_id"] == "com.spotify.client"
              && repair.ifUnfixed.hasPrefix("Restart this Mac") && !repair.admin,
              "repairs: diagnosis[].repairs decodes from the CLI's JSON shape")
        let bare = try? JSONDecoder().decode(
            RunSnapshot.Diagnosis.self,
            from: Data(#"{"rule":"D1","severity":"warn","summary":"x"}"#.utf8))
        check(bare != nil && (bare?.repairs ?? []).isEmpty,
              "repairs: a finding with no repairs decodes and offers no button")

        let item = DashboardFindingsPanel.FindingItem(
            id: "SOCK-1", title: "This Mac can't open new connections",
            explanation: diag.summary, nextStep: nil, isWarning: false,
            ruleID: "SOCK-1", repairs: [repair])
        let fixed = RepairOutcome(ruleID: "SOCK-1", label: repair.label, phase: .fixed, detail: nil)
        let unfixed = RepairOutcome(ruleID: "SOCK-1", label: repair.label,
                                    phase: .didntHelp, detail: repair.ifUnfixed)
        let cases: [(String, DashboardFindingsPanel)] = [
            ("button", DashboardFindingsPanel(checkTime: "just now", findings: [item])),
            ("confirm", DashboardFindingsPanel(checkTime: "just now", findings: [item],
                                               initiallyConfirming: "SOCK-1|quit-app")),
            ("fixed", DashboardFindingsPanel(checkTime: "just now", findings: [], outcome: fixed)),
            ("didnt-help", DashboardFindingsPanel(checkTime: "just now", findings: [item],
                                                  outcome: unfixed)),
        ]
        for (name, panel) in cases {
            // Same harness pins as the arrival cards; see the note there.
            let view = panel
                .frame(width: 520).padding(4)
                .background(Color(nsColor: .windowBackgroundColor))
                .environment(\.colorScheme, .light)
            guard let image = renderImage(view, size: NSSize(width: 528, height: 320)) else {
                print("  \u{2718} repair-\(name) — could not allocate bitmap representation")
                failures.append("render-repair-\(name)")
                continue
            }
            writePNG(image, to: "\(dir)/repair-\(name).png", name: "repair-\(name)")
        }
    }

    private static func renderDropdownSnapshots() {
        print("Render dropdown snapshots:")
        let dir = "/tmp/opencode/verify"
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        let coordinator = HopwatchCoordinator()

        var sample = MonitorSample()
        sample.network.label = "Home Wi-Fi"
        sample.link.up = true
        sample.link.type = "wifi"
        sample.link.ssid = "Home Wi-Fi"
        sample.link.interface = "en0"
        sample.gateway.rttAvgMs = 4.2
        sample.gateway.lossPct = 0
        sample.internet.rttAvgMs = 18.5
        sample.internet.lossPct = 0
        sample.dns.ok = true
        sample.tcp.anyOk = true
        sample.publicInfo.ok = true
        sample.publicInfo.country = "Brazil"
        sample.publicInfo.countryISO = "BR"
        sample.publicInfo.ip = "177.136.244.18"
        sample.status.severity = "ok"
        // The documented closed set is measured / unknown / link-down. "ok" is
        // none of them, so the dropdown resolved to the "Checking" stage and
        // the snapshot below was not the all-good state this fixture describes.
        sample.status.measurement = "measured"
        check(sample.health == .healthy,
              "dropdown fixture is a measured, healthy sample (not the Checking stage)")
        coordinator.handleSampleForTesting(sample)

        let lightView = DropdownView()
            .environment(coordinator)
            .environment(coordinator.appSettings)
            .environment(\.colorScheme, .light)
        let hostingLight = NSHostingView(rootView: lightView)
        hostingLight.layoutSubtreeIfNeeded()
        let fittingHeight = hostingLight.fittingSize.height
        let controller = NSHostingController(rootView: lightView)
        let proposed = controller.sizeThatFits(in: NSSize(width: 420, height: 880))
        check(
            fittingHeight > 500 && fittingHeight < 880 && abs(proposed.height - fittingHeight) < 1.0,
            "dropdown: MenuBarExtra hosting controller reports exact fitting height (\(Int(proposed.height))pt) without expanding to 880pt"
        )
        let height = max(fittingHeight, 600)
        let size = NSSize(width: 420, height: height)

        if let image = renderImage(lightView, size: size, appearance: NSAppearance(named: .aqua)) {
            writePNG(image, to: "\(dir)/dropdown-light.png", name: "dropdown-light")
        }

        let darkView = DropdownView()
            .environment(coordinator)
            .environment(coordinator.appSettings)
            .environment(\.colorScheme, .dark)
        if let image = renderImage(darkView, size: size, appearance: NSAppearance(named: .darkAqua)) {
            writePNG(image, to: "\(dir)/dropdown-dark.png", name: "dropdown-dark")
        }
    }

    private static func writePNG(_ image: NSImage, to path: String, name: String) {
        let url = URL(fileURLWithPath: path)
        do {
            if let tiff = image.tiffRepresentation,
               let rep = NSBitmapImageRep(data: tiff),
               let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: url)
                print("  \u{2714} wrote \(url.path)")
            } else {
                print("  \u{2718} \(name) — could not produce PNG bytes")
                failures.append("render-\(name)")
            }
        } catch {
            print("  \u{2718} \(name) — \(error.localizedDescription)")
            failures.append("render-\(name)")
        }
    }
}
