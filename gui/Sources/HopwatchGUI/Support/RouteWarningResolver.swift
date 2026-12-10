import SwiftUI
import Foundation

/// Resolves warning and culprit states for the 3-hop connection route:
/// Hop 1: This Mac (Local Wi-Fi link)
/// Hop 2: Router (Local Gateway)
/// Hop 3: Internet (Broadband WAN & Upstream ISP)
///
/// Ensures consistent attribution across both the Menu Bar Dropdown
/// and the Dashboard HomeView, avoiding false positive Wi-Fi warnings
/// and properly surfacing upstream Internet instability (such as jitter and loss).
enum RouteWarningResolver {

    struct Result: Equatable, Sendable {
        let isWifiLaggy: Bool
        let macStatusGood: Bool
        let routerWarn: Bool
        let internetWarn: Bool
        let culpritHop: String?

        init(
            isWifiLaggy: Bool,
            macStatusGood: Bool,
            routerWarn: Bool,
            internetWarn: Bool,
            culpritHop: String? = nil
        ) {
            self.isWifiLaggy = isWifiLaggy
            self.macStatusGood = macStatusGood
            self.routerWarn = routerWarn
            self.internetWarn = internetWarn
            self.culpritHop = culpritHop
        }
    }

    static func resolve(
        linkUp: Bool,
        isWiFi: Bool,
        stage: StageResolver.Stage,
        firedCategories: Set<String>,
        gwLoss: Double,
        gwPing: Double,
        gwJitter: Double,
        inetLoss: Double,
        inetPing: Double,
        inetJitter: Double,
        hasRecentRoam: Bool,
        wifiRuleTint: Color? = nil,
        gatewayPingFiltered: Bool = false,
        internetPingFiltered: Bool = false
    ) -> Result {
        // Downstream validation: Packets to the internet must traverse the local gateway.
        // If internet through-traffic is clean (loss <= 1.0%), isolated router ping loss (< 20%)
        // or complete gateway ICMP ping filtering (e.g. TCP-1 / icmp_filtered where the router
        // drops ping but forwards real traffic) is harmless ICMP control-plane behavior, NOT physical data loss.
        let isIsolatedGWLoss = (inetLoss <= 1.0 && gwLoss < 20.0)
            || (gatewayPingFiltered && inetLoss <= 1.0)
        let realGWLoss = !isIsolatedGWLoss && gwLoss >= 5.0 && !gatewayPingFiltered

        // If the full round-trip to the internet has lower latency or jitter than the router,
        // any delay/jitter to the router IP itself is router CPU reply delay, not local Wi-Fi latency.
        let realGWPing = gwPing >= 35.0 && (inetPing >= 35.0 || inetPing == 0) && !gatewayPingFiltered
        let realGWJitter = gwJitter >= 25.0 && (inetJitter >= 20.0 || inetJitter == 0) && !gatewayPingFiltered

        // 1. Wi-Fi Laggy evaluation
        // Wi-Fi is laggy when wireless latency/jitter is elevated (realGWPing / realGWJitter)
        // or a critical Wi-Fi degradation rule is firing with elevated latency.
        // Advisory Wi-Fi rules (e.g. channel crowding) on clean pings do not make the physical link laggy.
        let isWifiLaggy: Bool
        if !isWiFi || stage == .healthy {
            isWifiLaggy = false
        } else {
            let hasElevatedLag = realGWPing || realGWJitter
            let isCriticalWifi = wifiRuleTint == .red && (gwPing >= 25.0 || gwJitter >= 15.0)
            isWifiLaggy = hasElevatedLag || isCriticalWifi
        }

        // 2. Mac / Local Link status
        // Mac client node is in warning if link is down, a critical client-level Wi-Fi fault rule fired,
        // or real wireless packet loss occurs without a router-attributed fault.
        // Elevated ping/jitter without packet loss is airtime/router delay, leaving the client hardware healthy.
        let isRealWifiLoss = realGWLoss && isWiFi && !firedCategories.contains("router")
        let isMacFault = (wifiRuleTint != nil && wifiRuleTint == .red) || isRealWifiLoss
        let macStatusGood = linkUp && !isMacFault

        // 3. Router status
        let routerWarn: Bool
        if hasRecentRoam && gwLoss < 10.0 {
            routerWarn = false
        } else if gatewayPingFiltered && !firedCategories.contains("router") {
            routerWarn = false
        } else if gatewayPingFiltered && !realGWLoss {
            // Under gateway ICMP filtering (TCP-1), the gateway's ping silence is not a fault.
            // Only real router fault rules (severity warn/crit) or real gateway loss should warn.
            routerWarn = firedCategories.contains("router")
        } else {
            routerWarn = firedCategories.contains("router")
                || realGWLoss
                || (!gatewayPingFiltered && gwPing > 30.0 && (inetPing >= 30.0 || inetPing == 0))
        }

        // 4. Internet / Broadband status
        let upstreamCategories: Set<String> = ["internet", "dns", "load", "ipv6", "mtu", "speed"]
        let hasLocalOnlyRuleWarn = (!firedCategories.isEmpty && firedCategories.isDisjoint(with: upstreamCategories))
            || (wifiRuleTint != nil && firedCategories.isDisjoint(with: upstreamCategories))
        var internetWarn = false
        if internetPingFiltered {
            // When internet ICMP ping is filtered (ICMP-1 / hotel Wi-Fi), the 100% ICMP loss
            // is harmless network control-plane filtering. Only real internet fault rules
            // or an actual degraded/outage stage should warn.
            if firedCategories.contains("internet") {
                internetWarn = true
            } else if case .degraded = stage, !routerWarn, !isWifiLaggy, !hasLocalOnlyRuleWarn {
                internetWarn = true
            }
        } else if firedCategories.contains("internet") {
            internetWarn = true
        } else if inetLoss >= 3.0 && (gatewayPingFiltered || inetLoss > gwLoss) {
            internetWarn = true
        } else if inetLoss >= 10.0 {
            internetWarn = true
        } else if inetJitter >= 30.0 && gwJitter < 20.0 {
            internetWarn = true
        } else if inetPing >= 120.0 && gwPing < 30.0 && !gatewayPingFiltered {
            internetWarn = true
        } else if case .degraded = stage, !routerWarn, !isWifiLaggy, !hasLocalOnlyRuleWarn {
            // When user experiences degradation for calls/gaming/streaming/browsing
            // and local hops (Wi-Fi and Router) are verified clean, the culprit is the Internet/ISP.
            internetWarn = true
        } else if case .degraded = stage, gatewayPingFiltered, !isWifiLaggy, !hasLocalOnlyRuleWarn {
            // When degraded and gateway ping is filtered while Wi-Fi is clean,
            // the degradation is upstream (Internet/ISP).
            internetWarn = true
        }

        // 5. Culprit Hop
        let culpritHop: String?
        if !macStatusGood || isWifiLaggy {
            culpritHop = "wifi"
        } else if routerWarn {
            culpritHop = "router"
        } else if internetWarn {
            culpritHop = "internet"
        } else {
            culpritHop = nil
        }

        return Result(
            isWifiLaggy: isWifiLaggy,
            macStatusGood: macStatusGood,
            routerWarn: routerWarn,
            internetWarn: internetWarn,
            culpritHop: culpritHop
        )
    }

    // MARK: - Unified 3-Tier Route Severity & Inline Leg Pill (V1)

    /// Shared 3-tier health state for every hop and connector in both the Dropdown
    /// and Dashboard route diagrams so critical outages render red consistently
    /// with the Hero banner and Heartbeat strip.
    enum HopSeverity: Equatable, Sendable {
        case healthy
        case warning
        case critical
        case unknown
        case down

        var isFault: Bool {
            self == .warning || self == .critical || self == .down
        }

        var tint: Color {
            switch self {
            case .healthy:  return Theme.ColorToken.green
            case .warning:  return Theme.ColorToken.amber
            case .critical: return Theme.ColorToken.red
            case .down:     return Theme.ColorToken.red
            case .unknown:  return Theme.ColorToken.muted
            }
        }

        var wash: Color {
            switch self {
            case .healthy, .unknown: return Theme.ColorToken.nodeBackground
            case .warning:           return Theme.ColorToken.amberWash
            case .critical, .down:   return Theme.ColorToken.redWash
            }
        }

        var borderTint: Color {
            switch self {
            case .healthy, .unknown: return Theme.ColorToken.line
            case .warning:           return Theme.ColorToken.amber.opacity(0.65)
            case .critical, .down:   return Theme.ColorToken.red.opacity(0.70)
            }
        }
    }

    /// Compact pill badge shown inline on the `This Mac ↔ Router` leg when Wi-Fi
    /// itself is the bottleneck (e.g. `"6 Mbps TX"` during W4 or `"Weak -84 dBm"`).
    struct HopLegPill: Equatable, Sendable {
        let label: String
        let severity: HopSeverity
    }

    struct ThreeTierHealth: Equatable, Sendable {
        let mac: HopSeverity
        let router: HopSeverity
        let internet: HopSeverity
        let wifiLegPill: HopLegPill?
    }

    static func resolveThreeTierHealth(
        route: Result,
        linkDown: Bool,
        macKnown: Bool,
        routerMeasured: Bool,
        internetMeasured: Bool,
        isWiFi: Bool,
        gwLoss: Double?,
        inetLoss: Double?,
        wifiTxRateMbps: Double?,
        wifiRSSI: Int?,
        isCriticalStage: Bool,
        firedRules: Set<String>,
        gatewayPingFiltered: Bool = false,
        internetPingFiltered: Bool = false
    ) -> ThreeTierHealth {
        let thresholds = DiagnosticThresholds.shared
        let critLoss = thresholds.lossCritPct
        let txCollapse = Double(thresholds.wifiTxCollapseMbps)
        let weakRssi = thresholds.wifiRssiWeakDbm
        let effectiveGwLoss = gatewayPingFiltered ? nil : gwLoss
        let effectiveInetLoss = internetPingFiltered ? nil : inetLoss

        let mac: HopSeverity = {
            if linkDown { return .down }
            if !macKnown { return .unknown }
            if !route.macStatusGood {
                let criticalMac = isCriticalStage
                    || (effectiveGwLoss ?? 0) >= critLoss
                    || firedRules.contains("W4")
                    || firedRules.contains("W5")
                    || firedRules.contains("WJ-1")
                return criticalMac ? .critical : .warning
            }
            return .healthy
        }()

        let router: HopSeverity = {
            if linkDown { return .unknown }
            if route.routerWarn {
                let criticalRouter = (effectiveGwLoss ?? 0) >= critLoss
                    || firedRules.contains("G2")
                    || firedRules.contains("G1")
                    || (isCriticalStage && route.culpritHop == "router")
                return criticalRouter ? .critical : .warning
            }
            if !routerMeasured { return .unknown }
            return .healthy
        }()

        let internet: HopSeverity = {
            if linkDown { return .unknown }
            if route.internetWarn {
                let criticalInternet = (effectiveInetLoss ?? 0) >= critLoss
                    || firedRules.contains("L1")
                    || firedRules.contains("N1")
                    || (isCriticalStage && route.culpritHop == "internet")
                return criticalInternet ? .critical : .warning
            }
            if !internetMeasured { return .unknown }
            return .healthy
        }()

        let wifiLegPill: HopLegPill? = {
            guard !linkDown, isWiFi else { return nil }
            let txCollapsed = firedRules.contains("W4")
                || (wifiTxRateMbps.map { $0 > 0 && $0 <= min(txCollapse, 15.0) } ?? false)
            if txCollapsed {
                let label = wifiTxRateMbps.map { "\(Int($0.rounded())) Mbps TX" } ?? "Low TX"
                let sev: HopSeverity = (isCriticalStage || (wifiTxRateMbps ?? txCollapse) <= 10.0) ? .critical : .warning
                return HopLegPill(label: label, severity: sev)
            }
            if let rssi = wifiRSSI, rssi <= weakRssi,
               (!route.macStatusGood || route.isWifiLaggy || firedRules.contains("W1")) {
                let sev: HopSeverity = (rssi <= -82 || isCriticalStage) ? .critical : .warning
                return HopLegPill(label: "Weak \(rssi) dBm", severity: sev)
            }
            if route.isWifiLaggy {
                return HopLegPill(label: "Wi-Fi lag", severity: isCriticalStage ? .critical : .warning)
            }
            return nil
        }()

        return ThreeTierHealth(
            mac: mac,
            router: router,
            internet: internet,
            wifiLegPill: wifiLegPill
        )
    }
}
