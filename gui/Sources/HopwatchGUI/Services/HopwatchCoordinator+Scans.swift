import Foundation
import os

// MARK: - Scans, Network Events & Resolution Evaluation

extension HopwatchCoordinator {

    /// The monitor's packet-loss rules (`lib/monitor.sh`): router loss G3,
    /// and internet loss L1 / L2.
    private static let lossRuleIDs: Set<String> = ["G3", "L1", "L2"]

    /// "Signal Restored" text when the reading moved out of the CLI signal
    /// scale's weakest band into one the CLI tones good/ok, else `nil`.
    /// Bands come from `signalScale` (`hopwatch --signal-scale`), so this
    /// app states no dBm boundary and no "Excellent" of its own; with no
    /// scale loaded there is simply no such resolution.
    private func signalRestoredMessage(from prev: MonitorSample, to sample: MonitorSample) -> String? {
        guard let scale = signalScale.scale, scale.bands.count >= 2,
              let prevRssi = prev.wifi?.rssi, let currRssi = sample.wifi?.rssi,
              let prevIndex = scale.bandIndex(forRSSI: prevRssi),
              let currIndex = scale.bandIndex(forRSSI: currRssi),
              prevIndex == scale.bands.count - 1, currIndex < prevIndex,
              let label = scale.bands[currIndex].label,
              let tone = scale.bands[currIndex].tone, tone == "good" || tone == "ok"
        else { return nil }
        return "Wi-Fi signal improved from \(prevRssi) dBm to \(currRssi) dBm (\(label))."
    }

    func evaluateResolutions(sample: MonitorSample) {
        if activeResolution != nil {
            // The CLI's severity already says whether loss has returned
            // (G3 / L1 / L2 are rules in `status.rules`); a figure read
            // against a cutoff of this app's own would dismiss a resolution
            // over a sample the CLI calls healthy.
            if !sample.link.up || sample.status.severity != "ok" || !alerts.active.isEmpty {
                dismissActiveResolution()
            }
        }

        guard sample.link.up, sample.status.severity == "ok", alerts.active.isEmpty, currentDegradedExperience == nil else {
            if sample.status.severity == "critical" || sample.status.severity == "warn" || sample.publicInfo.captivePortal == true || !alerts.active.isEmpty {
                lastUnhealthySample = sample
            }
            previousActiveAlerts = alerts.active
            lastSample = sample
            return
        }

        if let prev = lastUnhealthySample {
            if prev.publicInfo.captivePortal == true && sample.publicInfo.captivePortal == false {
                recordResolution(
                    title: "Online",
                    message: "Captive portal authentication succeeded. Internet access active.",
                    icon: "checkmark.circle.fill"
                )
            } else if let prevCh = prev.wifi?.channel, let prevChNum = Int(prevCh.prefix(while: { $0.isNumber })), prevChNum <= 14,
                      let currCh = sample.wifi?.channel, let currChNum = Int(currCh.prefix(while: { $0.isNumber })), currChNum >= 32 {
                let targetBand = (currCh.contains("6GHz") || currCh.contains("6 GHz")) ? "6 GHz" : "5 GHz"
                recordResolution(
                    title: "Wi-Fi Improved",
                    message: "Moved from 2.4 GHz to \(targetBand) (Ch \(currChNum)). Negotiated higher throughput.",
                    icon: "wifi"
                )
            } else if let restored = signalRestoredMessage(from: prev, to: sample) {
                recordResolution(
                    title: "Signal Restored",
                    message: restored,
                    icon: "wifi"
                )
            } else if !Set(prev.status.rules).isDisjoint(with: Self.lossRuleIDs) {
                // Case 4: Network Packet Loss Stabilized — the CLI had a loss
                // rule firing on the earlier sample and has none now (this
                // sample is severity "ok" with no active alerts, per the guard
                // above). No percentage is asserted: the earlier "0% loss" was a
                // claim about a figure that may not have been measured.
                let ping = sample.internet.rttAvgMs ?? sample.gateway.rttAvgMs
                let pingText = ping.map { "\(Int($0.rounded())) ms ping" } ?? "low latency"
                recordResolution(
                    title: "Network Stabilized",
                    message: "Packet loss cleared (\(pingText)).",
                    icon: "checkmark.circle.fill"
                )
            } else if let clearedAlert = previousActiveAlerts.values.first {
                recordResolution(
                    title: "Issue Resolved",
                    message: "\(clearedAlert.title) is back to normal.",
                    icon: "checkmark.circle.fill"
                )
            }
            lastUnhealthySample = nil
        } else if let clearedAlert = previousActiveAlerts.values.first {
            recordResolution(
                title: "Issue Resolved",
                message: "\(clearedAlert.title) is back to normal.",
                icon: "checkmark.circle.fill"
            )
        }

        previousActiveAlerts = alerts.active
        lastSample = sample
    }

    /// `_mon_rules` in `lib/monitor.sh` automatically switches the running
    /// monitor from the fast cadence (5 s) to the degraded cadence (3 s) the
    /// instant severity becomes `warn` or `critical`.
    func considerInvestigationBurst(_ sample: MonitorSample) {
        let sev = sample.status.severity
        defer { lastSeverity = sev }
        let turnedBad = (sev == "warn" || sev == "critical")
            && lastSeverity != "warn" && lastSeverity != "critical"
        guard turnedBad,
              !sample.status.paused,
              monitor.isRunning, !monitor.isPaused,
              !isScanning,
              !monitor.isBursting,
              Defaults.monitoringEnabled else { return }
        log.info("severity turned \(sev, privacy: .public) — monitor entering degraded cadence")
    }

    func handleNetworkEvent(_ event: NetworkEventWatcher.Event) {
        switch event {
        case .bssidChanged, .linkChanged:
            log.debug("same-network roam or link change — forcing monitor refresh only")
            monitor.forceRefresh()
            return
        case .pathChanged(let satisfied, _):
            log.debug("network path changed (satisfied=\(satisfied)) — forcing monitor refresh")
            monitor.forceRefresh()
            return
        case .ssidChanged(let newSSID):
            let readable = Self.readableSSID(newSSID)
            let knownSSID = self.liveSSID ?? self.lastAssociatedSSID
            guard let readable, readable != knownSSID else {
                log.debug("ssidDidChange without a new SSID — refreshing Wi-Fi and forcing monitor refresh only")
                refreshLiveWiFi()
                monitor.forceRefresh()
                return
            }
            lastAssociatedSSID = readable
            liveSSID = readable
        }
        invalidateCurrentConnection()
        if Defaults.monitoringEnabled {
            if monitor.isRunning {
                monitor.forceRefresh()
            } else {
                monitor.start()
            }
        }
        log.debug("network event — refreshing history")
        Task { await history.load() }
        updateChecker.performDailyCheck()
    }

    func invalidateCurrentConnection(preserving sample: MonitorSample? = nil) {
        if isScanning {
            cancelScan()
            clearPendingArrival()
        }
        // A connection boundary: a gateway-IP key may now name a different
        // network, so nothing remembered about the old one applies.
        sessionArrivalStates.removeAll()
        if sample == nil {
            lastNetworkID = nil
        }
        advanceConnectionGeneration()
        connectionChangedAt = Date()
        monitor.invalidateConnection(preserving: sample)
        hydratedReport = nil
        latestRun = nil
        scanIdentity = nil
        latestSpeedTest = nil
        latestSpeedTestAt = nil
        latestSpeedTestNetwork = nil
        latestSpeedTestVPNActive = nil
        lastKnownPublicInfo = nil
        didHydrateForNetwork = false
        routerAdminAvailable = false
        lastProbedRouterIP = nil
        lastSample = nil
        preScanSample = nil
        lastAlertTriggeredScanAt = nil
        healthyRecoverySince = nil
        lastUnhealthySample = nil
        lastSeverity = "ok"
        previousActiveAlerts = [:]
        alerts.invalidateConnection(preservingGatewayTransitionTo: sample)
        heartbeatSeedMinSeq = 0
        heartbeat.reset()
        notifications.clearAnnouncedFaults()
        dismissActiveResolution()
        dismissRecoveryVerification()
        if !isRepairing {
            repairOutcome = nil
        }
        events.markSettling()
        refreshLiveWiFi()
    }

    // MARK: - Scans

    @discardableResult
    func runScan(depth: NetdiagRunner.Depth, reason: String, target: String? = nil) -> Bool {
        launch(depth: depth, reason: reason, target: target, adoptAsReport: true)
    }

    /// Whether the "Full check" action should be offered as runnable right
    /// now. Read by the views to disable the control and say why.
    var fullCheckIsSafe: Bool {
        FullCheckPolicy.isSafe(severity: monitor.latest?.status.severity ?? "")
    }

    /// The full battery: bufferbloat, the MTU probe, per-hop loss and a
    /// speed test. Refuses while the CLI's verdict is critical, falling back
    /// to `.alertTriggered`.
    @discardableResult
    func runFullCheck(reason: String = "you asked for a full check") -> Bool {
        guard fullCheckIsSafe else {
            return runScan(depth: .alertTriggered, reason: reason)
        }
        // If this network still has an unresolved arrival card (.unchecked or
        // .declined), track the user-started full check as the arrival check so
        // progress displays properly and the arrival card dismisses on completion.
        if arrivalNetworkID != nil, (arrivalState == .unchecked || arrivalState.isDeclined) {
            return runDeclinedFullCheck()
        }
        return runScan(depth: .full, reason: reason)
    }

    /// Runs a focused speed test (`--speed-only`) to measure download, upload,
    /// latency and jitter without running a full diagnostic check.
    @discardableResult
    func runSpeedTest(reason: String = "speed test requested") -> Bool {
        launch(depth: .speedOnly, reason: reason, target: nil, adoptAsReport: false)
    }

    @discardableResult
    private func launch(depth: NetdiagRunner.Depth, reason: String,
                        target: String? = nil, adoptAsReport: Bool) -> Bool {
        guard !isScanning else {
            log.debug("scan already running, ignoring request: \(reason, privacy: .public)")
            return false
        }
        isScanning = true
        activeScanDepth = depth
        scanStartedAt = Date()
        lastRunError = nil
        progress.reset()
        let generation = connectionGeneration
        let scanNetwork = confirmedNetworkID
        let wasArrival = isArrivalCheck
        // Preserve any already-measured live sample from the current network
        // (connection boundaries already cleared prior-network readings via
        // `invalidateCurrentConnection`), so starting the arrival check after
        // settling does not wipe the UI blank. Only clear heartbeat beats if no
        // valid replies have landed yet (e.g. association-transient misses).
        preScanSample = liveSample ?? preScanSample
        if wasArrival && heartbeat.beats.allSatisfy(\.isMiss) {
            heartbeatSeedMinSeq = (monitor.latest?.seq ?? 0) + 1
            heartbeat.reset()
        }

        monitor.pause(reason: Self.scanPauseReason)
        heartbeat.pause(reason: Self.scanPauseReason)
        alerts.scanInProgress = true

        scanTask = Task { [weak self] in
            guard let self else { return }
            defer {
                let sameConnection = (generation == self.connectionGeneration)
                if self.scanWasAlertTriggered && !Task.isCancelled && sameConnection {
                    self.lastAlertTriggeredScanAt = Date()
                }
                self.scanTask = nil
                self.isScanning = false
                self.activeScanDepth = nil
                self.scanStartedAt = nil
                self.scanWasAlertTriggered = false
                self.alerts.scanInProgress = false
                self.alerts.scanEnded()
                self.monitor.resume(reason: Self.scanPauseReason)
                if wasArrival && sameConnection && self.heartbeat.beats.allSatisfy(\.isMiss) {
                    self.heartbeatSeedMinSeq = (self.monitor.latest?.seq ?? 0) + 1
                    self.heartbeat.reset()
                }
                self.heartbeat.resume(reason: Self.scanPauseReason)
                self.syncAlertPauseState()
                self.progress.processEnded(exit: nil)
            }
            do {
                let result = try await NetdiagRunner.run(depth: depth, target: target,
                                                         progress: self.progress)
                guard !Task.isCancelled else {
                    self.clearPendingArrival(failed: true)
                    return
                }
                let measured = result.snapshot.network.historyJoinID
                let matches = scanNetwork == nil || measured == nil || self.networkMatches(scanNetwork: scanNetwork, measured: measured!, snapshot: result.snapshot)
                guard generation == self.connectionGeneration, matches else {
                    self.clearPendingArrival(failed: true)
                    await self.history.load()
                    return
                }
                self.adoptAcceptedScanIdentity(result)
                if adoptAsReport {
                    self.latestRun = result
                    self.hydratedReport = nil
                    self.alerts.evaluate(run: result.snapshot)
                }
                await self.history.load()
                if self.latestSpeedTest == nil, let current = self.confirmedNetworkID {
                    self.adoptStoredSpeedTest(for: current)
                }
                guard generation == self.connectionGeneration else { return }
                self.finishArrivalIfPending(runID: result.snapshot.runID,
                                            measured: result.snapshot.network.historyJoinID)
                self.log.info("\(reason, privacy: .public) finished in \(result.duration, format: .fixed(precision: 1))s, exit \(result.exitCode)")
            } catch is CancellationError {
                self.clearPendingArrival(failed: true)
                self.log.debug("scan cancelled")
            } catch {
                self.clearPendingArrival(failed: true)
                self.lastRunError = error.localizedDescription
                self.log.error("scan failed: \(error.localizedDescription, privacy: .public)")
            }
        }
        return true
    }

    func cancelScan() {
        // Keep `scanTask` until its defer runs so callers like `performRepair`
        // (`if isScanning { await scanTask?.value }`) wait for teardown cleanly.
        scanTask?.cancel()
    }

    /// A successful speed-only check establishes identity even though it
    /// does not replace the full diagnostic report in `latestRun`.
    func adoptAcceptedScanIdentity(_ result: RunResult) {
        guard let id = result.snapshot.network.historyJoinID else { return }
        scanIdentity = (id, result.startedAt, result.finishedAt)
        if let speed = result.snapshot.speedtest, speed.downMbps != nil {
            latestSpeedTest = speed
            latestSpeedTestAt = result.finishedAt
            latestSpeedTestNetwork = id
            latestSpeedTestVPNActive = result.snapshot.vpn.active
        }
    }
}
