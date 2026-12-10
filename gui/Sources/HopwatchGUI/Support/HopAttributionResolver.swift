import SwiftUI
import Foundation

/// Resolves the diagnostic path into 3 distinct network segments:
/// 1. Local Link / Wi-Fi (Mac ➔ Router)
/// 2. Local Router / Gateway (Router itself)
/// 3. Internet & ISP (Router ➔ Global CDN / Public Internet)
///
/// Pinpoints the primary Culprit (or confirms All Clear) and produces
/// plain-English reassurance so non-technical users immediately understand
/// whether the issue is local Wi-Fi, their router, or an upstream ISP outage.
public enum HopAttributionResolver {

    public enum HopHealth: String, Equatable, Sendable, CaseIterable {
        case healthy
        case warning
        case critical
        case skipped

        public var symbol: String {
            switch self {
            case .healthy:  return "checkmark.circle.fill"
            case .warning:  return "exclamationmark.triangle.fill"
            case .critical: return "xmark.circle.fill"
            case .skipped:  return "minus.circle"
            }
        }

        public var tint: Color {
            switch self {
            case .healthy:  return .green
            case .warning:  return .orange
            case .critical: return .red
            case .skipped:  return .secondary
            }
        }
    }

    public enum Culprit: String, Equatable, Sendable {
        case none = "All Clear"
        case mac = "This Mac"
        case wifi = "Wi-Fi Signal"
        case router = "Local Router"
        case isp = "Internet Service Provider"

        public var badgeTitle: String {
            switch self {
            case .none:   return "All Hops Healthy"
            case .mac:    return "Culprit: Browser App"
            case .wifi:   return "Culprit: Weak Wi-Fi"
            case .router: return "Culprit: Router Issue"
            case .isp:    return "Culprit: ISP Outage"
            }
        }

        public var badgeTint: Color {
            switch self {
            case .none:   return .green
            case .mac:    return .orange
            case .wifi:   return .orange
            case .router: return .red
            case .isp:    return .red
            }
        }
    }

    public struct Result: Equatable, Sendable {
        public let culprit: Culprit
        public let macHealth: HopHealth
        public let wifiHealth: HopHealth
        public let routerHealth: HopHealth
        public let ispHealth: HopHealth
        public let headline: String
        public let reassurance: String
        public let badgeTitle: String
        public let badgeTint: Color
        public let isWired: Bool
        public let activeRules: [String]
        public let isRouterFirewallFiltered: Bool

        public init(
            culprit: Culprit,
            macHealth: HopHealth = .healthy,
            wifiHealth: HopHealth,
            routerHealth: HopHealth,
            ispHealth: HopHealth,
            headline: String,
            reassurance: String,
            badgeTitle: String? = nil,
            badgeTint: Color? = nil,
            isWired: Bool = false,
            activeRules: [String] = [],
            isRouterFirewallFiltered: Bool = false
        ) {
            self.culprit = culprit
            self.macHealth = macHealth
            self.wifiHealth = wifiHealth
            self.routerHealth = routerHealth
            self.ispHealth = ispHealth
            self.headline = headline
            self.reassurance = reassurance
            self.badgeTitle = badgeTitle ?? culprit.badgeTitle
            self.badgeTint = badgeTint ?? culprit.badgeTint
            self.isWired = isWired
            self.activeRules = activeRules
            self.isRouterFirewallFiltered = isRouterFirewallFiltered
        }
    }

    // MARK: - Rule Classifications

    // Hop buckets for the rules that implicate one. Severity and category are
    // the catalog's (helpers/rules_catalog.py); this table only decides which
    // hop a rule belongs to, and a rule the catalog grades `info` never
    // escalates a hop's health: it is a note, not a fault. The deliberate
    // exceptions are W6, whose advisory badge is the point of that rule, and
    // W3, which is the same kind of advisory for a distant access point.
    //
    // SOCK-1: this Mac cannot open a UDP socket. The fault is on the Mac, so
    // it must not fall through to blaming the router or the ISP.
    private static let macCriticalRules: Set<String> = ["SOCK-1", "NT-1"]
    // EDNS-1 is `info` ("nothing to fix") and is deliberately not here: an
    // encrypted-DNS profile is not a Mac fault and must never make the
    // support report blame this computer.
    private static let macWarningRules: Set<String> = ["BR-1", "HOG-1", "CONN-1", "D7"]

    // WD-1 is `warn` in the catalog, so it lives in the warning set.
    private static let wifiCriticalRules: Set<String> = ["G1", "WF-1", "WJ-1"]
    private static let wifiWarningRules: Set<String> = ["W1", "W2", "W3", "WS-1", "W4", "W5", "W6", "AWDL-1", "WD-1"]

    // DI-2 (duplicate IP on the LAN) and ETH-2 (half duplex) are `critical`
    // and local. LAN-1 and DH-2 are `info` and are not faults.
    private static let routerCriticalRules: Set<String> = ["G2", "DI-1", "DI-2", "N1c", "DH-3", "ETH-2"]
    private static let routerWarningRules: Set<String> = ["G3", "B1", "DH-1", "ETH-1"]

    // D1 is `warn`. SP-1 is `info` and names the Wi-Fi, not the provider.
    // BL-1 says a metric regressed against history, which names no hop.
    private static let ispCriticalRules: Set<String> = ["P1", "P2", "N1b", "L1", "CP-1"]
    private static let ispWarningRules: Set<String> = ["L2", "B2", "D1", "D2", "D3", "D4", "D5", "M1", "V6-1", "V6-2"]

    /// The Wi-Fi signal below which the CLI's W1 fires: strictly less than
    /// `THRESH_WIFI_RSSI_WEAK_DBM` in lib/thresholds.sh. One cutoff for the
    /// hop health here, the support summary's rating and its isolation
    /// bullets, so a single report cannot call one signal both "Fair" and
    /// "Weak".
    static var weakWifiSignalDBm: Int { DiagnosticThresholds.shared.wifiRssiWeakDbm }

    /// Whether the catalog files `ruleID` under the router: the rule's fixer is
    /// the router, or the rule judges the router measurement. Used to decide
    /// whether "Open Router Admin Page" is a useful button, so it follows the
    /// catalog's `fixTarget` and categories rather than guessing from the
    /// first letter of the id (which sent BR-1 browser findings, BL-1
    /// baseline regressions and B2 ISP bufferbloat to the router page).
    /// With no catalog loaded, only the gateway rules G1-G3 are assumed.
    static func isRouterRule(_ ruleID: String, catalog: RulesCatalog?) -> Bool {
        guard let rule = catalog?[ruleID] else {
            return ["G1", "G2", "G3"].contains(ruleID)
        }
        return rule.fixTarget == "your_router" || rule.categories.contains("router")
    }

    // MARK: - Resolution

    public static func resolve(
        rules: [String],
        isWifi: Bool = true,
        wifiRSSI: Int? = nil,
        gatewayRTT: Double? = nil,
        gatewayLoss: Double? = nil,
        inetRTT: Double? = nil,
        inetLoss: Double? = nil,
        bufferbloatGW: Double? = nil,
        bufferbloatInet: Double? = nil,
        recentRoamed: Bool = false
    ) -> Result {
        let ruleSet = Set(rules)

        // 0. Evaluate Mac / Host Health
        var macHealth: HopHealth = .healthy
        if !ruleSet.isDisjoint(with: macCriticalRules) {
            macHealth = .critical
        } else if !ruleSet.isDisjoint(with: macWarningRules) {
            macHealth = .warning
        }

        // 1. Evaluate Wi-Fi / Local Link Health
        var wifiHealth: HopHealth = .healthy
        if !isWifi {
            wifiHealth = .healthy // Ethernet wired
        } else if !ruleSet.isDisjoint(with: wifiCriticalRules) {
            wifiHealth = .critical
        } else if !ruleSet.isDisjoint(with: wifiWarningRules) || (wifiRSSI != nil && wifiRSSI! < weakWifiSignalDBm) {
            wifiHealth = .warning
        }

        // 2. Evaluate Local Router Health
        // A filter rule makes one ping leg unmeasurable: TCP-1 the gateway's,
        // ICMP-1 the internet's. Drop exactly that leg's loss, keep the other.
        let filtering = EffectiveLoss.filtering(icmpFilteredFlag: false, ruleIDs: rules)
        let isRouterFirewallFiltered = ruleSet.contains("TCP-1") || filtering.gatewayLeg
        let effectiveInetLoss = filtering.internetLeg ? nil : inetLoss
        let effectiveGatewayLoss = filtering.gatewayLeg ? nil : gatewayLoss
        let isIsolatedGatewayLoss = (effectiveInetLoss != nil && effectiveInetLoss! <= 1.0 && (effectiveGatewayLoss ?? 0) < 20.0)
        let isRealGatewayLoss = (effectiveGatewayLoss != nil && effectiveGatewayLoss! >= 10 && wifiHealth == .healthy && !recentRoamed && !isIsolatedGatewayLoss)

        var routerHealth: HopHealth = .healthy
        if !ruleSet.isDisjoint(with: routerCriticalRules) || isRealGatewayLoss {
            routerHealth = .critical
        } else if !ruleSet.isDisjoint(with: routerWarningRules) || (bufferbloatGW != nil && bufferbloatGW! >= 150) {
            routerHealth = .warning
        }

        // 3. Evaluate Internet / ISP Health
        var ispHealth: HopHealth = .healthy
        if !ruleSet.isDisjoint(with: ispCriticalRules) || (effectiveInetLoss != nil && effectiveInetLoss! >= 10) {
            ispHealth = .critical
        } else if !ruleSet.isDisjoint(with: ispWarningRules) || (effectiveInetLoss != nil && effectiveInetLoss! >= 3.0 && (effectiveGatewayLoss == 0 || isRouterFirewallFiltered)) || (bufferbloatInet != nil && bufferbloatInet! >= 150) {
            ispHealth = .warning
        }

        // 4. Attribute Primary Culprit (Local precedes Upstream in root cause analysis)
        var culprit: Culprit
        var headline: String
        let reassurance: String
        var badgeTitle: String
        var badgeTint: Color? = nil

        if ruleSet.contains("N1") {
            culprit = isWifi ? .wifi : .router
            if isWifi { wifiHealth = .critical } else { routerHealth = .critical }
            headline = "No Network Connection"
            badgeTitle = "Culprit: Disconnected"
            reassurance = isWifi
                ? "Your Mac is not connected to any Wi-Fi network. Select a Wi-Fi network in Control Center to connect."
                : "Your Mac has no network connection. Plug in an Ethernet cable or connect to Wi-Fi."
        } else if ruleSet.contains("SOCK-1") {
            culprit = .mac
            headline = "System Out of Network Sockets"
            badgeTitle = "Culprit: Socket Exhaustion"
            reassurance = "Your Mac has exhausted its available network sockets, preventing applications from opening new connections."
        } else if recentRoamed && isWifi && wifiHealth != .critical && (effectiveGatewayLoss ?? 0) < 20.0 {
            culprit = .wifi
            headline = "Switched Wi-Fi Access Point"
            badgeTitle = "Notice: Wi-Fi Roamed"
            badgeTint = .blue
            reassurance = "Your Mac recently roamed between Wi-Fi access points. Any momentary packet drop was caused by the wireless handover, and your connection is now stable."
            if wifiHealth == .healthy {
                wifiHealth = .warning
            }
        } else if ruleSet.contains("BR-1") && !ruleSet.contains("N1") && !ruleSet.contains("N1b") && !ruleSet.contains("P1") && (effectiveGatewayLoss ?? 0) < 50.0 {
            culprit = .mac
            headline = "Browser Needs Relaunch"
            badgeTitle = "Culprit: Browser App"
            reassurance = "A web browser updated in the background while open and its active session files were removed from disk. Quitting and reopening the browser finishes the update and restores normal browsing."
        } else if wifiHealth != .healthy {
            culprit = .wifi
            headline = "Local Wi-Fi Signal Degraded"
            badgeTitle = culprit.badgeTitle

            if ruleSet.contains("AWDL-1") {
                headline = "AirDrop Latency Spikes"
                badgeTitle = "Culprit: macOS AirDrop"
                reassurance = "Apple Wireless Direct Link (AirDrop/Sidecar) channel hopping is causing periodic latency spikes. Setting AirDrop to 'Receiving Off' in Control Center restores steady ping."
            } else if ruleSet.contains("W6") {
                headline = "Connected to 2.4 GHz Wi-Fi Band"
                let hasDrops = effectiveGatewayLoss != nil && effectiveGatewayLoss! > 0
                badgeTitle = hasDrops ? "Culprit: 2.4 GHz Band" : "Advisory: 2.4 GHz Band"
                reassurance = "Your Mac is connected to the slower 2.4 GHz band while a faster 5 GHz band is available. Toggling Wi-Fi off and back on will prompt your Mac to join 5 GHz."
            } else if ruleSet.contains("W4") {
                headline = "Wi-Fi Transmit Rate Collapsed"
                badgeTitle = "Culprit: Slow Wi-Fi Rate"
                reassurance = "Your Wi-Fi signal appears strong, but your transmit rate has collapsed. Moving closer or switching Wi-Fi bands will restore link speed."
            } else if ruleSet.contains("W5") {
                headline = "Asymmetric Wi-Fi Link"
                badgeTitle = "Culprit: Asymmetric Wi-Fi"
                reassurance = "Your Mac hears the router well, but the router struggles to hear your Mac (asymmetric link). Moving closer balances transmission power."
            } else if ruleSet.contains("WS-1") {
                headline = "Wi-Fi Channel Crowded"
                let hasDrops = effectiveGatewayLoss != nil && effectiveGatewayLoss! > 0
                badgeTitle = hasDrops ? "Culprit: Crowded Channel" : "Advisory: Crowded Channel"
                reassurance = "Your Wi-Fi channel is crowded by neighboring networks. If performance is inconsistent, changing your router to a less congested channel will improve stability."
            } else if let rssi = wifiRSSI, (rssi <= -70 || ruleSet.contains("W1")) {
                reassurance = "Your Wi-Fi signal is weak (\(rssi) dBm) based on your Mac's physical position. Moving closer to the access point or switching to 5GHz will resolve the packet loss."
            } else {
                if let loss = effectiveGatewayLoss, loss > 0 {
                    reassurance = "The wireless link between your Mac and the router is dropping packets (\(LossFormatter.formatPct(loss))). Moving closer to the router or toggling Wi-Fi usually fixes this."
                } else {
                    reassurance = "The wireless link between your Mac and the router is experiencing instability. Moving closer to the router or switching Wi-Fi bands usually helps."
                }
            }
        } else if routerHealth != .healthy {
            culprit = .router
            headline = "Local Router or Gateway Issue"
            badgeTitle = culprit.badgeTitle
            if ruleSet.contains("DI-2") {
                headline = "Duplicate IP Address on Your Network"
                badgeTitle = "Culprit: Duplicate IP"
                reassurance = "Two devices on your network are using the same IP address and will intermittently steal each other's traffic. Give the device with a manually set address a different one, or check the router for a second DHCP server."
            } else if ruleSet.contains("B1") {
                badgeTitle = "Culprit: Router Bufferbloat"
                reassurance = "Your Wi-Fi link is fine, but your router buffers heavily under load. Restarting the router or enabling Smart Queue Management (SQM) helps."
            } else {
                reassurance = "Your Wi-Fi connection is solid, but your router itself is dropping packets or experiencing elevated queue latency."
            }
        } else if ispHealth != .healthy {
            culprit = .isp
            headline = "Upstream Issue with Internet Service Provider"
            badgeTitle = culprit.badgeTitle
            var parts: [String] = []
            if isWifi, let rssi = wifiRSSI {
                parts.append("Wi-Fi is strong (\(rssi) dBm)")
            } else if !isWifi {
                parts.append("Wired Ethernet is healthy")
            } else {
                parts.append("Wi-Fi is healthy")
            }
            if let gw = gatewayRTT {
                parts.append(String(format: "router ping is fast (%.1f ms)", gw))
            } else {
                parts.append("router is reachable")
            }
            let localStatus = parts.joined(separator: " and ")
            if ruleSet.contains("CP-1") {
                badgeTitle = "Culprit: Captive Portal"
                reassurance = "\(localStatus). A captive portal login is blocking access to the internet."
            } else if ruleSet.contains("D5") {
                badgeTitle = "Culprit: Unresponsive DNS"
                reassurance = "\(localStatus). Your primary DNS server is unresponsive and queries are silently falling back to a secondary resolver."
            } else if ruleSet.contains("B2") {
                badgeTitle = "Culprit: Upstream Latency"
                reassurance = "\(localStatus). The latency surge is occurring upstream in your ISP's network."
            } else if (effectiveInetLoss != nil && effectiveInetLoss! >= 95) || ruleSet.contains("P1") || ruleSet.contains("P2") {
                badgeTitle = "Culprit: ISP Outage"
                reassurance = "\(localStatus). Complete packet loss past your router indicates an upstream ISP outage."
            } else if let loss = effectiveInetLoss, loss > 0 {
                badgeTitle = "Culprit: Upstream Packet Loss"
                reassurance = "\(localStatus). Packet loss (\(LossFormatter.formatPct(loss))) is occurring upstream on your ISP's broadband network."
            } else {
                reassurance = "\(localStatus). The packet loss and downtime are upstream on your ISP's broadband network."
            }
        } else if macHealth != .healthy {
            culprit = .mac
            headline = "Mac System / Application Issue"
            badgeTitle = culprit.badgeTitle
            if ruleSet.contains("NT-1") {
                headline = "System Clock Out of Sync"
                badgeTitle = "Culprit: System Clock"
                reassurance = "Your Mac's system clock has drifted significantly from network time, which can disrupt TLS handshakes and secure connections."
            } else if ruleSet.contains("SOCK-1") {
                headline = "System Out of Network Sockets"
                badgeTitle = "Culprit: Socket Exhaustion"
                reassurance = "Your Mac has exhausted its available network sockets, preventing applications from opening new connections."
            } else if ruleSet.contains("HOG-1") {
                headline = "Heavy Local App Traffic"
                badgeTitle = "Culprit: Local App Traffic"
                reassurance = "An application on your Mac is transferring heavy traffic and saturating the connection, adding queue latency."
            } else if ruleSet.contains("CONN-1") {
                headline = "Some New Connections Are Failing"
                badgeTitle = "Culprit: Failing Connections"
                reassurance = "New connections from this Mac are being refused or dropped while pings to your router and the internet come back clean."
            } else if ruleSet.contains("D7") {
                headline = "macOS DNS Cache Stuck or Stale"
                badgeTitle = "Culprit: Mac Lookup Service"
                reassurance = "Your DNS servers can resolve websites directly, but macOS's own lookup service (mDNSResponder) is failing — usually from a stale cached failure. Resetting the DNS cache clears it."
            } else {
                reassurance = "A local application or system configuration on your Mac is affecting network connectivity."
            }
        } else {
            culprit = .none
            headline = "All Network Hops Healthy"
            badgeTitle = culprit.badgeTitle
            reassurance = "Data flows cleanly from your Mac across the local network, through your router, and out to the internet."
        }

        return Result(
            culprit: culprit,
            macHealth: macHealth,
            wifiHealth: wifiHealth,
            routerHealth: routerHealth,
            ispHealth: ispHealth,
            headline: headline,
            reassurance: reassurance,
            badgeTitle: badgeTitle,
            badgeTint: badgeTint,
            isWired: !isWifi,
            activeRules: rules,
            isRouterFirewallFiltered: isRouterFirewallFiltered
        )
    }

    static func resolve(snapshot: RunSnapshot, fallbackRSSI: Int? = nil, recentRoamed: Bool = false) -> Result {
        let rules = snapshot.diagnosis.compactMap(\.rule)
        let ifaceType = snapshot.interfaceInfo.type?.lowercased()
        let isWifi = snapshot.wifi != nil
            || ifaceType == "wifi"
            || ifaceType == "wi-fi"
            || (snapshot.network.id?.hasPrefix("wifi:") ?? false)
        var res = resolve(
            rules: rules,
            isWifi: isWifi,
            wifiRSSI: snapshot.wifi?.rssi ?? fallbackRSSI,
            gatewayRTT: snapshot.gateway.rttAvgMs,
            gatewayLoss: snapshot.gateway.lossPct,
            inetRTT: snapshot.internetLatency.rttAvgMs,
            inetLoss: snapshot.internetLatency.lossPct,
            bufferbloatGW: snapshot.bufferbloat.gwDeltaMs,
            bufferbloatInet: snapshot.bufferbloat.inetDeltaMs,
            recentRoamed: recentRoamed
        )
        // The CLI's own sentence for these two is the explanation; the
        // resolver only decides who is to blame.
        if let ruleID = ["BR-1", "SOCK-1", "D7"].first(where: { rules.contains($0) }),
           let brDiag = snapshot.diagnosis.first(where: { $0.rule == ruleID }),
           res.culprit == .mac {
            res = Result(
                culprit: res.culprit,
                macHealth: res.macHealth,
                wifiHealth: res.wifiHealth,
                routerHealth: res.routerHealth,
                ispHealth: res.ispHealth,
                headline: res.headline,
                reassurance: brDiag.summary,
                badgeTitle: res.badgeTitle,
                badgeTint: res.badgeTint,
                isWired: res.isWired,
                activeRules: res.activeRules,
                isRouterFirewallFiltered: res.isRouterFirewallFiltered
            )
        }
        return res
    }

    static func resolve(
        sample: MonitorSample,
        fallbackRSSI: Int? = nil,
        recentSamples: [MonitorSample] = [],
        recentRoamed: Bool = false
    ) -> Result {
        var rules = sample.status.rules
        // The flag is TCP-1: the gateway declines pings. A sample that carries
        // the flag without the rule ID is read as TCP-1, never as ICMP-1.
        if sample.status.icmpFiltered && !rules.contains("TCP-1") {
            rules.append("TCP-1")
        }
        let isWifi = sample.link.isWiFi
        let roamedInWindow = sample.changes.contains(where: { $0.kind == "wifi-roamed" })
            || recentSamples.suffix(10).contains(where: { $0.changes.contains(where: { $0.kind == "wifi-roamed" }) })
        let hasRoamed = recentRoamed || roamedInWindow
        return resolve(
            rules: rules,
            isWifi: isWifi,
            wifiRSSI: sample.wifi?.rssi ?? fallbackRSSI,
            gatewayRTT: sample.gateway.rttAvgMs,
            gatewayLoss: sample.gateway.lossPct,
            inetRTT: sample.internet.rttAvgMs,
            inetLoss: sample.internet.lossPct,
            bufferbloatGW: nil,
            bufferbloatInet: nil,
            recentRoamed: hasRoamed
        )
    }
}

// MARK: - SwiftUI Views

/// Full visual 3-hop attribution card for RunReportView:
/// [Mac] ──(Wi-Fi)──► [Router] ──(Broadband)──► [Internet]
public struct HopAttributionView: View {
    public let result: HopAttributionResolver.Result
    @Environment(HopwatchCoordinator.self) private var coordinator
    @State private var isEvidenceExpanded = false

    public init(result: HopAttributionResolver.Result) {
        self.result = result
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.sm) {
            // Header with Culprit Badge
            HStack(alignment: .center) {
                HStack(spacing: 6) {
                    Image(systemName: result.culprit == .none ? "checkmark.seal.fill" : "exclamationmark.octagon.fill")
                        .foregroundStyle(result.badgeTint)
                        .imageScale(.medium)
                    Text(result.headline)
                        .font(.headline)
                }
                Spacer()
                Text(result.badgeTitle)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(result.badgeTint)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(result.badgeTint.opacity(0.12), in: Capsule())
            }

            // Visual Node & Link Chain
            HStack(alignment: .center, spacing: 0) {
                nodeView(title: "Mac", icon: "laptopcomputer", health: result.macHealth)

                linkSegment(label: result.isWired ? "Ethernet" : "Wi-Fi", health: result.wifiHealth)

                nodeView(title: "Router", icon: "wifi.router", health: result.routerHealth, isFirewallFiltered: result.isRouterFirewallFiltered)

                linkSegment(label: "Broadband", health: result.ispHealth)

                nodeView(title: "Internet", icon: "globe", health: result.ispHealth)
            }
            .padding(.vertical, Theme.Spacing.xs)

            // Plain-English Reassurance Text
            Text(result.reassurance)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // Expandable Evidence & Diagnostics drawer when there is an active culprit or rules
            if result.culprit != .none || !result.activeRules.isEmpty {
                Divider()
                    .padding(.vertical, 2)

                DisclosureGroup(isExpanded: $isEvidenceExpanded) {
                    VStack(alignment: .leading, spacing: 8) {
                        if result.activeRules.isEmpty {
                            Text(result.reassurance)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        } else {
                            ForEach(result.activeRules, id: \.self) { ruleID in
                                evidenceRow(ruleID: ruleID)
                            }
                        }
                    }
                    .padding(.top, 6)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text.magnifyingglass")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(result.badgeTint)
                        Text(result.activeRules.count > 1 ? "Evidence & Diagnostics (\(result.activeRules.count) findings)" : "Evidence & Diagnostics")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                }
            }
        }
        .padding(Theme.Spacing.md)
        .cardStyle()
    }

    @ViewBuilder
    private func evidenceRow(ruleID: String) -> some View {
        let rule = coordinator.rulesCatalog.catalog?[ruleID]
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                RuleChip(ruleID: ruleID)
                if let title = rule?.title {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                }
            }
            if let blurb = rule?.blurb {
                Text(blurb)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let fix = rule?.fix {
                HStack(alignment: .top, spacing: 4) {
                    Image(systemName: "wrench.and.screwdriver")
                        .font(.system(size: 10))
                        .foregroundStyle(.blue)
                        .padding(.top, 1)
                    Text(fix)
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color.secondary.opacity(0.06))
        )
    }

    private func nodeView(title: String, icon: String, health: HopAttributionResolver.HopHealth, isFirewallFiltered: Bool = false) -> some View {
        VStack(spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: icon)
                    .font(.system(size: 20))
                    .foregroundStyle(isFirewallFiltered ? .blue : (health == .healthy ? .primary : health.tint))
                    .frame(width: 40, height: 40)
                    .background((isFirewallFiltered ? Color.blue : health.tint).opacity(0.12), in: Circle())

                if isFirewallFiltered {
                    Image(systemName: "shield.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.blue)
                        .offset(x: 3, y: -2)
                } else {
                    Image(systemName: health.symbol)
                        .font(.system(size: 11))
                        .foregroundStyle(health.tint)
                        .offset(x: 3, y: -2)
                }
            }
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)

            if isFirewallFiltered {
                Text("Firewall 🛡️")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.blue)
            }
        }
        .frame(minWidth: 56)
    }

    private func linkSegment(label: String, health: HopAttributionResolver.HopHealth) -> some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 9, weight: .medium))
                .foregroundStyle(health == .healthy ? .secondary : health.tint)

            HStack(spacing: 0) {
                Rectangle()
                    .fill(health.tint.opacity(health == .healthy ? 0.35 : 0.8))
                    .frame(height: 2)

                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(health.tint)
                    .offset(x: -2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 4)
    }
}

/// Compact 1-line hop attribution chain for DropdownView status cards:
public struct HopAttributionCompactView: View {
    public let result: HopAttributionResolver.Result

    public init(result: HopAttributionResolver.Result) {
        self.result = result
    }

    public var body: some View {
        HStack(spacing: 6) {
            miniNode("Mac", icon: "laptopcomputer", health: result.macHealth)
            miniArrow(result.wifiHealth)
            miniNode("Router", icon: "wifi.router", health: result.routerHealth, isFirewallFiltered: result.isRouterFirewallFiltered)
            miniArrow(result.ispHealth)
            miniNode("Internet", icon: "globe", health: result.ispHealth)

            Spacer()

            Text(result.badgeTitle)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(result.badgeTint)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(result.badgeTint.opacity(0.12), in: Capsule())
        }
        .help(result.reassurance)
    }

    private func miniNode(_ name: String, icon: String, health: HopAttributionResolver.HopHealth, isFirewallFiltered: Bool = false) -> some View {
        HStack(spacing: 3) {
            Image(systemName: isFirewallFiltered ? "shield.fill" : icon)
                .font(.system(size: 10))
                .foregroundStyle(isFirewallFiltered ? .blue : health.tint)
            Text(name)
                .font(.system(size: 10, weight: .medium))
        }
    }

    private func miniArrow(_ health: HopAttributionResolver.HopHealth) -> some View {
        Image(systemName: "arrow.right")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(health.tint)
    }
}
