import AppKit
import Foundation
import SystemConfiguration
import os

// MARK: - Repairs, Auto-Reconnect, Captive Portal & Custom DNS

extension HopwatchCoordinator {

    /// A name worth passing to a rejoin: present, and not one of the
    /// placeholders macOS or the CLI substitutes when it will not say.
    static func readableSSID(_ name: String?) -> String? {
        guard let name, !name.isEmpty,
              !name.contains("<redacted>"),
              !name.contains("hidden by macOS") else { return nil }
        return name
    }

    func reconnectTarget(forRule ruleID: String) -> String? {
        switch ruleID {
        case "WJ-1", "WF-1": return lastAssociatedSSID
        default:             return liveSSID
        }
    }

    func considerAutoReconnect(_ sample: MonitorSample) {
        guard appSettings.autoReconnectWiFi,
              let decision = sample.status.autoReconnect,
              !isRepairing else { return }
        let ruleID = decision.rule ?? "WJ-1"
        var params: [String: String] = [:]
        if let target = reconnectTarget(forRule: ruleID) { params["network"] = target }
        let attempt = decision.attempt ?? 1
        let of = decision.maxAttempts.map { "/\($0)" } ?? ""
        log.info("Auto-reconnecting Wi-Fi: \(decision.reason, privacy: .public) (\(ruleID, privacy: .public), attempt \(attempt)\(of, privacy: .public))")
        repairOutcome = RepairOutcome(ruleID: ruleID, label: "Reconnect Wi-Fi",
                                      phase: .working, detail: nil)
        let summary = "Auto-reconnect Wi-Fi (\(decision.reason), attempt \(attempt)\(of))"
        repairTask = Task { [weak self] in
            await self?.performAutoReconnect(ruleID: ruleID, params: params, summary: summary)
        }
    }

    private func performAutoReconnect(ruleID: String, params: [String: String],
                                      summary: String) async {
        do {
            let result = try await repairRunner("reconnect-wifi", params)
            eventLog.record(kind: "repair", summary: "\(summary): \(result.message)", ruleID: ruleID,
                            network: monitor.latest?.network.id)
            repairOutcome = RepairOutcome(ruleID: ruleID, label: "Reconnect Wi-Fi",
                                          phase: result.ok ? .done : .failed,
                                          detail: result.message)
        } catch {
            log.error("Auto-reconnect Wi-Fi failed: \(error.localizedDescription)")
            eventLog.record(kind: "repair", summary: "\(summary): failed — \(error.localizedDescription)",
                            ruleID: ruleID, network: monitor.latest?.network.id)
            repairOutcome = RepairOutcome(ruleID: ruleID, label: "Reconnect Wi-Fi",
                                          phase: .failed, detail: error.localizedDescription)
        }
    }

    /// Lets a test wait for the repair a sample just started.
    func awaitRepairForTesting() async {
        await repairTask?.value
    }

    var isRepairing: Bool { repairOutcome?.isInFlight == true }

    func repairsAreCurrent(forRule ruleID: String?) -> Bool {
        guard let ruleID, latestRun != nil else { return false }
        if let rules = monitor.latest?.status.rules { return rules.contains(ruleID) }
        return true
    }

    func dismissRepairOutcome() {
        guard !isRepairing else { return }
        repairOutcome = nil
    }

    func reconnectRule(amongFiring rules: [String]) -> String? {
        rulesCatalog.catalog?.firstRule(offering: "reconnect-wifi", among: rules)
    }

    func reconnectWiFi(ruleID: String = "WJ-1") {
        guard !isRepairing else { return }
        var params: [String: String] = [:]
        if let target = reconnectTarget(forRule: ruleID) { params["network"] = target }
        repairOutcome = RepairOutcome(ruleID: ruleID, label: "Reconnect Wi-Fi",
                                      phase: .working, detail: nil)
        repairTask = Task { [weak self] in
            guard let self else { return }
            do {
                let result = try await self.repairRunner("reconnect-wifi", params)
                self.eventLog.record(kind: "repair", summary: result.message, ruleID: ruleID,
                                     network: self.monitor.latest?.network.id)
                self.repairOutcome = RepairOutcome(ruleID: ruleID, label: "Reconnect Wi-Fi",
                                                   phase: result.ok ? .done : .failed,
                                                   detail: result.message)
                if result.ok {
                    self.beginRecoveryVerification(kind: .repair(label: "Reconnect Wi-Fi", ruleID: ruleID))
                }
            } catch {
                self.repairOutcome = RepairOutcome(ruleID: ruleID, label: "Reconnect Wi-Fi",
                                                   phase: .failed, detail: error.localizedDescription)
            }
        }
    }

    // MARK: - Captive Portal & Custom DNS Support

    var offlineReason: String? {
        liveSample?.link.offline?.reason ?? monitor.latest?.link.offline?.reason
    }

    var customDNSServers: [String] {
        guard let store = SCDynamicStoreCreate(nil, "Hopwatch" as CFString, nil, nil) else { return [] }
        guard let primaryIface = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let serviceID = primaryIface["PrimaryService"] as? String else { return [] }
        if let customDNS = SCDynamicStoreCopyValue(store, "Setup:/Network/Service/\(serviceID)/DNS" as CFString) as? [String: Any],
           let servers = customDNS["ServerAddresses"] as? [String], !servers.isEmpty {
            return servers
        }
        return []
    }

    var hasCustomDNS: Bool {
        !customDNSServers.isEmpty
    }

    func isSystemCaptiveActive() -> Bool {
        if liveSample?.publicInfo.captivePortal == false || monitor.latest?.publicInfo.captivePortal == false {
            return false
        }
        guard let store = SCDynamicStoreCreate(nil, "Hopwatch" as CFString, nil, nil) else { return false }
        let iface = monitor.latest?.link.interface ?? "en0"
        if let dict = SCDynamicStoreCopyValue(store, "State:/Network/Interface/\(iface)/CaptiveNetwork" as CFString) as? [String: Any] {
            if let waiting = dict["WaitingOnUI"] as? Bool, waiting { return true }
            if let waitingNum = dict["WaitingOnUI"] as? Int, waitingNum != 0 { return true }
            if let stage = dict["Stage"] as? String {
                let s = stage.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if s == "captive" || s == "redirect" { return true }
            }
        }
        return false
    }

    var currentNetworkRequiresPortal: Bool {
        if liveSample?.publicInfo.captivePortal == false || monitor.latest?.publicInfo.captivePortal == false {
            return false
        }
        let internetHealthy = (liveSample?.internet.rttAvgMs ?? monitor.latest?.internet.rttAvgMs) != nil
            || liveSample?.publicInfo.ip != nil || monitor.latest?.publicInfo.ip != nil
            || liveSample?.tcp.anyOk == true || monitor.latest?.tcp.anyOk == true
        if internetHealthy {
            return false
        }
        if let id = monitor.latest?.network.historyJoinID, Defaults.portalNetworks.contains(id) {
            return true
        }
        if let key = monitor.latest?.network.id, Defaults.portalNetworks.contains(key) {
            return true
        }
        if let ssid = wifiDisplayName, Defaults.portalNetworks.contains("ssid:\(ssid)") {
            return true
        }
        if let lastSSID = lastAssociatedSSID, Defaults.portalNetworks.contains("ssid:\(lastSSID)") {
            return true
        }
        return false
    }

    func learnCurrentNetworkRequiresPortal() {
        if let id = monitor.latest?.network.historyJoinID, !id.isEmpty {
            Defaults.recordPortalNetwork(id)
        }
        if let key = monitor.latest?.network.id, !key.isEmpty {
            Defaults.recordPortalNetwork(key)
        }
        if let ssid = wifiDisplayName, !ssid.isEmpty {
            Defaults.recordPortalNetwork("ssid:\(ssid)")
        }
        if let lastSSID = lastAssociatedSSID, !lastSSID.isEmpty {
            Defaults.recordPortalNetwork("ssid:\(lastSSID)")
        }
    }

    func unlearnCurrentNetworkPortal() {
        if let id = monitor.latest?.network.historyJoinID, !id.isEmpty {
            Defaults.removePortalNetwork(id)
        }
        if let key = monitor.latest?.network.id, !key.isEmpty {
            Defaults.removePortalNetwork(key)
        }
        if let ssid = wifiDisplayName, !ssid.isEmpty {
            Defaults.removePortalNetwork("ssid:\(ssid)")
        }
        if let lastSSID = lastAssociatedSSID, !lastSSID.isEmpty {
            Defaults.removePortalNetwork("ssid:\(lastSSID)")
        }
    }

    func showSoftwareUpdate() {
        onOpenSoftwareUpdate?()
    }

    func openPortalPage() {
        if liveSample?.publicInfo.captivePortal == true ||
           monitor.latest?.status.rules.contains("CP-1") == true ||
           isSystemCaptiveActive() {
            learnCurrentNetworkRequiresPortal()
        }

        if let urlStr = liveSample?.publicInfo.captivePortalURL,
           let url = Self.validatedPortalURL(from: urlStr) {
            NSWorkspace.shared.open(url)
            eventLog.record(kind: "repair", summary: "Opened captive portal sign-in page", ruleID: "CP-1",
                            network: monitor.latest?.network.id)
        } else if FileManager.default.fileExists(atPath: "/System/Library/CoreServices/Captive Network Assistant.app") {
            let cnaURL = URL(fileURLWithPath: "/System/Library/CoreServices/Captive Network Assistant.app")
            NSWorkspace.shared.openApplication(at: cnaURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
                if error != nil, let fallback = URL(string: "http://captive.apple.com/hotspot-detect.html") {
                    DispatchQueue.main.async {
                        NSWorkspace.shared.open(fallback)
                    }
                }
            }
            eventLog.record(kind: "repair", summary: "Launched Captive Network Assistant", ruleID: "CP-1",
                            network: monitor.latest?.network.id)
        } else if hasCustomDNS, let gw = liveSample?.link.gateway ?? monitor.latest?.link.gateway, !gw.isEmpty,
                  let gwURL = URL(string: "http://\(gw)") {
            NSWorkspace.shared.open(gwURL)
            eventLog.record(kind: "repair", summary: "Opened gateway HTTP sign-in page", ruleID: "CP-1",
                            network: monitor.latest?.network.id)
        } else {
            if let detectURL = URL(string: "http://captive.apple.com/hotspot-detect.html") {
                NSWorkspace.shared.open(detectURL)
            }
            eventLog.record(kind: "repair", summary: "Opened captive portal sign-in page", ruleID: "CP-1",
                            network: monitor.latest?.network.id)
        }

        beginRecoveryVerification(kind: .captivePortal)
    }

    // MARK: - Guided Post-Action Recovery Verification

    func isRecoverySatisfied(for kind: RecoveryVerification.Kind, sample: MonitorSample? = nil) -> Bool {
        guard let sample = sample ?? liveSample else { return false }
        guard sample.link.up else { return false }
        switch kind {
        case .captivePortal:
            if sample.publicInfo.captivePortal == true || sample.status.rules.contains("CP-1") {
                return false
            }
            return sample.internet.rttAvgMs != nil
                || sample.tcp.anyOk == true
                || sample.publicInfo.ip != nil
        case .repair(_, let ruleID):
            return !sample.status.rules.contains(ruleID)
                && sample.health == .healthy
        }
    }

    func beginRecoveryVerification(kind: RecoveryVerification.Kind) {
        recoveryVerificationTask?.cancel()
        let maxAttempts = max(1, recoveryMaxAttempts)
        let generation = connectionGeneration
        let baselineSeq = liveSample?.seq
        let baselineTimestamp = liveSample?.timestamp
        recoveryVerification = RecoveryVerification(
            kind: kind,
            phase: .probing(attempt: 1, maxAttempts: maxAttempts)
        )
        let interval = recoveryProbeInterval
        recoveryVerificationTask = Task { [weak self] in
            guard let self else { return }
            for attempt in 1...maxAttempts {
                guard !Task.isCancelled, self.connectionGeneration == generation else { return }
                if attempt > 1 {
                    self.recoveryVerification?.phase = .probing(attempt: attempt, maxAttempts: maxAttempts)
                }
                self.monitor.forceRefresh()
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.connectionGeneration == generation else { return }
                if self.recoveryVerification?.isRecovered == true { return }
                if let latest = self.liveSample,
                   (latest.seq != baselineSeq || latest.timestamp != baselineTimestamp),
                   self.isRecoverySatisfied(for: kind, sample: latest) {
                    self.completeRecoveryVerification(for: kind, sample: latest)
                    return
                }
            }
            guard !Task.isCancelled,
                  self.connectionGeneration == generation,
                  self.recoveryVerification?.isProbing == true else { return }
            let timeoutMessage: String
            switch kind {
            case .captivePortal:
                timeoutMessage = "Finish signing in on the portal page, or try opening it again."
            case .repair:
                timeoutMessage = "The connection hasn't cleared yet. Try running a full check or retrying."
            }
            self.recoveryVerification?.phase = .timedOut(message: timeoutMessage)
        }
    }

    func checkRecoveryVerificationOnSample(_ sample: MonitorSample) {
        guard let current = recoveryVerification else { return }
        switch current.phase {
        case .probing, .timedOut:
            if isRecoverySatisfied(for: current.kind, sample: sample) {
                completeRecoveryVerification(for: current.kind, sample: sample)
            }
        case .recovered:
            break
        }
    }

    private func completeRecoveryVerification(for kind: RecoveryVerification.Kind, sample: MonitorSample?) {
        recoveryVerificationTask?.cancel()
        let generation = connectionGeneration
        let pingSuffix = (sample?.internet.rttAvgMs ?? sample?.gateway.rttAvgMs)
            .map { " (\(Int($0.rounded())) ms ping)" } ?? ""
        let message: String
        let ruleID: String?
        switch kind {
        case .captivePortal:
            message = "Sign-in succeeded and internet access is active\(pingSuffix)."
            ruleID = "CP-1"
        case .repair(let label, let id):
            message = "\(label) restored your connection\(pingSuffix)."
            ruleID = id
        }
        recoveryVerification = RecoveryVerification(kind: kind, phase: .recovered(message: message))
        recordResolution(title: "Back online", message: message, icon: "checkmark.circle.fill")
        eventLog.record(kind: "recovery", summary: message, ruleID: ruleID,
                        network: sample?.network.id ?? monitor.latest?.network.id)
        let displayDuration = recoveryRecoveredDisplayDuration
        recoveryVerificationTask = Task { [weak self] in
            do {
                try await Task.sleep(for: displayDuration)
            } catch {
                return
            }
            guard let self, !Task.isCancelled, self.connectionGeneration == generation else { return }
            if self.recoveryVerification?.isRecovered == true {
                self.recoveryVerification = nil
            }
        }
    }

    func dismissRecoveryVerification() {
        recoveryVerificationTask?.cancel()
        recoveryVerificationTask = nil
        recoveryVerification = nil
    }

    func retryRecoveryVerification() {
        guard let current = recoveryVerification else { return }
        switch current.kind {
        case .captivePortal:
            openPortalPage()
        case .repair(let label, let ruleID):
            beginRecoveryVerification(kind: .repair(label: label, ruleID: ruleID))
        }
    }

    func awaitRecoveryVerificationForTesting() async {
        await recoveryVerificationTask?.value
    }

    /// Only allows `http` or `https` URLs with a non-empty host for captive-portal
    /// redirects so untrusted `Location:` headers can never invoke local schemes
    /// (e.g. `file://`, `smb://`) through `NSWorkspace.shared.open`.
    nonisolated static func validatedPortalURL(from raw: String?) -> URL? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !raw.isEmpty,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host, !host.isEmpty else {
            return nil
        }
        return url
    }

    func runRepair(_ repair: RunSnapshot.Diagnosis.Repair, forRule ruleID: String) {
        guard !isRepairing else { return }
        repairOutcome = RepairOutcome(ruleID: ruleID, label: repair.label,
                                      phase: .working, detail: nil)
        repairTask = Task { [weak self] in
            await self?.performRepair(repair, forRule: ruleID)
        }
    }

    /// Compiled-in privileged repair table (see
    /// `docs/design/2026-10-07-repair-actions-design.md`).
    ///
    /// Root never executes `bin/hopwatch` (a user-writable checkout). Every
    /// repair that requires an administrator password runs a fixed, hardcoded
    /// system command compiled directly into the app binary, with zero
    /// network-derived or user-supplied parameters interpolated.
    nonisolated static func isCompiledAdminRepair(_ id: String) -> Bool {
        id == "restart-lookups"
    }

    nonisolated static func runCompiledAdminRepair(id: String) async -> NetdiagRunner.RepairResult {
        switch id {
        case "restart-lookups":
            return await Task.detached(priority: .userInitiated) {
                let flushCmd = "/usr/bin/dscacheutil -flushcache"
                let hupCmd = "/usr/bin/killall -HUP mDNSResponder"
                let source = "do shell script \"\(flushCmd) && \(hupCmd)\" with administrator privileges"
                var errorInfo: NSDictionary?
                guard let script = NSAppleScript(source: source) else {
                    return NetdiagRunner.RepairResult(
                        id: id,
                        ok: false,
                        dryRun: false,
                        ran: [flushCmd, hupCmd],
                        message: "Could not prepare macOS DNS reset prompt. Toggle Wi-Fi off and on, or restart this Mac."
                    )
                }
                _ = script.executeAndReturnError(&errorInfo)
                if let errorInfo {
                    let code = errorInfo[NSAppleScript.errorNumber] as? Int
                    let msg = errorInfo[NSAppleScript.errorMessage] as? String
                    if code == -128 {
                        return NetdiagRunner.RepairResult(
                            id: id,
                            ok: false,
                            dryRun: false,
                            ran: [flushCmd, hupCmd],
                            message: "Password prompt was cancelled, so nothing was changed."
                        )
                    }
                    let detail = msg.map { ": \($0)" } ?? ""
                    return NetdiagRunner.RepairResult(
                        id: id,
                        ok: false,
                        dryRun: false,
                        ran: [flushCmd, hupCmd],
                        message: "Could not reset macOS's DNS cache\(detail). Toggle Wi-Fi off and on, or restart this Mac."
                    )
                }
                return NetdiagRunner.RepairResult(
                    id: id,
                    ok: true,
                    dryRun: false,
                    ran: [flushCmd, hupCmd],
                    message: "Cleared your Mac's DNS cache and restarted macOS's lookup service (mDNSResponder)."
                )
            }.value
        default:
            return NetdiagRunner.RepairResult(
                id: id,
                ok: false,
                dryRun: false,
                ran: [],
                message: "Unknown privileged repair '\(id)'."
            )
        }
    }

    private func performRepair(_ repair: RunSnapshot.Diagnosis.Repair,
                               forRule ruleID: String) async {
        func finish(_ phase: RepairOutcome.Phase, _ detail: String? = nil) {
            repairOutcome = RepairOutcome(ruleID: ruleID, label: repair.label,
                                          phase: phase, detail: detail)
        }
        let result: NetdiagRunner.RepairResult
        do {
            result = try await repairRunner(repair.id, repair.params)
        } catch NetdiagError.scriptError(let reason) {
            finish(.failed, reason)
            return
        } catch {
            finish(.failed, error.localizedDescription)
            return
        }
        eventLog.record(kind: "repair", summary: result.message, ruleID: ruleID,
                        network: monitor.latest?.network.id)
        guard result.ok else {
            finish(.failed, result.message)
            return
        }
        guard repair.recheck == "now" else {
            finish(.done, result.message)
            beginRecoveryVerification(kind: .repair(label: repair.label, ruleID: ruleID))
            return
        }

        finish(.checking)
        if isScanning { await scanTask?.value }
        let startedAt = Date()
        guard runScan(depth: .quick, reason: "checking whether that helped") else {
            finish(.failed, "Hopwatch couldn't re-check just now.")
            return
        }
        await scanTask?.value
        guard lastRunError == nil, let run = latestRun, run.startedAt >= startedAt else {
            finish(.failed, "Hopwatch couldn't re-check just now.")
            return
        }
        if run.snapshot.diagnosis.contains(where: { $0.rule == ruleID }) {
            finish(.didntHelp, repair.ifUnfixed)
        } else {
            finish(.fixed)
            recordResolution(
                title: "Back online",
                message: "\(repair.label) cleared the issue.",
                icon: "checkmark.circle.fill"
            )
        }
    }
}
