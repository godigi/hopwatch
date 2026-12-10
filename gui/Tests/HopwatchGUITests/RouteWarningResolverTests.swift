import Foundation
import Testing
@testable import HopwatchGUI

@Suite struct RouteWarningResolverTests {

    @Test func image1ScenarioIsolatedRouterLossSuppressedByDownstreamValidation() {
        // In the scenario from Image 1:
        // Internet is pristine: 18ms ping, 3ms jitter, 0% loss, all activities healthy.
        // Router has isolated ICMP packet drops (e.g. 6%) and 19ms ping.
        // Wi-Fi must NOT be flagged as laggy, and all hops must remain healthy.
        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: .healthy,
            firedCategories: [],
            gwLoss: 6.0,
            gwPing: 19.0,
            gwJitter: 3.0,
            inetLoss: 0.0,
            inetPing: 18.0,
            inetJitter: 3.0,
            hasRecentRoam: false
        )

        #expect(!result.isWifiLaggy)
        #expect(result.macStatusGood)
        #expect(!result.routerWarn)
        #expect(!result.internetWarn)
        #expect(result.culpritHop == nil)
    }

    @Test func image2ScenarioInternetJitterAndLossAttributesToInternet() {
        // In the scenario from Image 2:
        // Local link and router are pristine (8ms ping, 0% loss, 1ms jitter).
        // Internet has 43ms ping, 76ms jitter, 1% loss, degrading Calls & Gaming.
        // The Internet hop must be warned and attributed as the culprit.
        let degraded = StageResolver.DegradedSnapshot(
            headline: "Unstable for calls & gaming",
            subtitle: "1% packet loss · 76ms jitter · 4K streaming is fine",
            isCritical: true,
            affectedActivities: ["Calls", "Gaming"]
        )
        let stage = StageResolver.Stage.degraded(degraded)

        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: stage,
            firedCategories: [],
            gwLoss: 0.0,
            gwPing: 8.0,
            gwJitter: 1.0,
            inetLoss: 1.0,
            inetPing: 43.0,
            inetJitter: 76.0,
            hasRecentRoam: false
        )

        #expect(!result.isWifiLaggy)
        #expect(result.macStatusGood)
        #expect(!result.routerWarn)
        #expect(result.internetWarn)
        #expect(result.culpritHop == "internet")
    }

    @Test func realWifiDegradationFlagsWifiAndMac() {
        // When real Wi-Fi latency and loss occurs (propagating to internet)
        let degraded = StageResolver.DegradedSnapshot(
            headline: "Calls & gaming may lag",
            subtitle: "High Wi-Fi latency",
            isCritical: false,
            affectedActivities: ["Gaming"]
        )

        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: .degraded(degraded),
            firedCategories: [],
            gwLoss: 15.0,
            gwPing: 55.0,
            gwJitter: 30.0,
            inetLoss: 15.0,
            inetPing: 65.0,
            inetJitter: 32.0,
            hasRecentRoam: false
        )

        #expect(result.isWifiLaggy)
        #expect(!result.macStatusGood)
        #expect(result.culpritHop == "wifi")
    }

    @Test func realRouterFailureAttributesToRouter() {
        // When router rule fires or heavy real gateway loss occurs without Wi-Fi issues
        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: .watching(severity: .warn),
            firedCategories: ["router"],
            gwLoss: 25.0,
            gwPing: 2.0,
            gwJitter: 1.0,
            inetLoss: 25.0,
            inetPing: 15.0,
            inetJitter: 2.0,
            hasRecentRoam: false
        )

        #expect(result.routerWarn)
        #expect(result.culpritHop == "router")
    }

    @Test func roamingHandoverSuppressesTransientRouterWarning() {
        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: .healthy,
            firedCategories: [],
            gwLoss: 8.0,
            gwPing: 12.0,
            gwJitter: 4.0,
            inetLoss: 0.0,
            inetPing: 15.0,
            inetJitter: 4.0,
            hasRecentRoam: true
        )

        #expect(!result.routerWarn)
        #expect(!result.isWifiLaggy)
    }

    @Test func wiredConnectionNeverReportsWifiLaggy() {
        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: false,
            stage: .watching(severity: .warn),
            firedCategories: [],
            gwLoss: 25.0,
            gwPing: 50.0,
            gwJitter: 30.0,
            inetLoss: 25.0,
            inetPing: 60.0,
            inetJitter: 30.0,
            hasRecentRoam: false
        )

        #expect(!result.isWifiLaggy)
    }

    @Test func gatewayPingFilteredWithCleanInternetDoesNotWarnRouter() {
        // Router blocks/filters ICMP ping (100% gateway loss), but downstream
        // internet is clean and healthy (0% loss, 54ms latency).
        // Router must NOT be marked with a warning, and Wi-Fi must remain good.
        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: .healthy,
            firedCategories: [],
            gwLoss: 100.0,
            gwPing: 0.0,
            gwJitter: 0.0,
            inetLoss: 0.0,
            inetPing: 54.0,
            inetJitter: 7.0,
            hasRecentRoam: false,
            gatewayPingFiltered: true
        )

        #expect(!result.routerWarn)
        #expect(!result.isWifiLaggy)
        #expect(result.macStatusGood)
        #expect(!result.internetWarn)
        #expect(result.culpritHop == nil)
    }

    @Test func gatewayPingFilteredWithInternetLossWarnsInternetNotRouter() {
        // Router blocks/filters ICMP ping (100% gateway loss, gatewayPingFiltered: true),
        // but the internet connection is degraded/down (100% internet loss).
        // The router must NOT be blamed; the Internet hop must be warned and named culprit.
        let degraded = StageResolver.DegradedSnapshot(
            headline: "Connection is unstable",
            subtitle: "100% packet loss",
            isCritical: true,
            affectedActivities: ["Calls", "Gaming", "Streaming", "Browsing"]
        )
        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: .degraded(degraded),
            firedCategories: [],
            gwLoss: 100.0,
            gwPing: 0.0,
            gwJitter: 0.0,
            inetLoss: 100.0,
            inetPing: 0.0,
            inetJitter: 0.0,
            hasRecentRoam: false,
            gatewayPingFiltered: true
        )

        #expect(!result.routerWarn)
        #expect(!result.isWifiLaggy)
        #expect(result.macStatusGood)
        #expect(result.internetWarn)
        #expect(result.culpritHop == "internet")
    }

    @Test func internetPingFilteredWithCleanTCPDoesNotWarnInternet() {
        // Both router and outside world drop ICMP ping (100% loss to both, TCP-1 & ICMP-1),
        // but the network is healthy and real TCP traffic works fine (stage: .healthy).
        // Neither Router nor Internet should be warned, and culprit should be nil.
        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: .healthy,
            firedCategories: [],
            gwLoss: 100.0,
            gwPing: 0.0,
            gwJitter: 0.0,
            inetLoss: 100.0,
            inetPing: 0.0,
            inetJitter: 0.0,
            hasRecentRoam: false,
            gatewayPingFiltered: true,
            internetPingFiltered: true
        )

        #expect(!result.routerWarn)
        #expect(!result.isWifiLaggy)
        #expect(result.macStatusGood)
        #expect(!result.internetWarn)
        #expect(result.culpritHop == nil)
    }

    @Test func strongSignalWithRouterLagDoesNotFlagMacHardware() {
        // High router ping/jitter (177ms / ±139ms) on Wi-Fi without client packet loss.
        // Wi-Fi link is flagged laggy, but Mac hardware status remains good (green checkmark).
        let degraded = StageResolver.DegradedSnapshot(
            headline: "Unstable for calls & gaming",
            subtitle: "8% internet packet loss · 321ms Wi-Fi jitter",
            isCritical: true,
            affectedActivities: ["Calls", "Gaming"]
        )
        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: .degraded(degraded),
            firedCategories: [],
            gwLoss: 0.0,
            gwPing: 177.0,
            gwJitter: 139.0,
            inetLoss: 8.0,
            inetPing: 370.0,
            inetJitter: 321.0,
            hasRecentRoam: false
        )

        #expect(result.isWifiLaggy)
        #expect(result.macStatusGood)
        #expect(result.routerWarn)
        #expect(result.internetWarn)
    }

    @Test func distanceGuidanceFollowsTheCLIScaleNotItsOwnBoundaries() {
        func band(_ min: Int?, _ label: String) -> SignalScale.Band {
            var b = SignalScale.Band()
            b.minDBm = min
            b.label = label
            return b
        }
        var scale = SignalScale()
        scale.bands = [band(-55, "Excellent"), band(-70, "Good"),
                       band(-75, "Fair"), band(nil, "Weak")]

        #expect(SignalScale.distanceGuidance(forRSSI: -43, scale: scale) == "Near router")
        #expect(SignalScale.distanceGuidance(forRSSI: -55, scale: scale) == "Near router")
        // -60 is "Good range" here only because *this* scale says -55..-70
        // is the second band; a different scale moves the word with it.
        #expect(SignalScale.distanceGuidance(forRSSI: -60, scale: scale) == "Good range")
        #expect(SignalScale.distanceGuidance(forRSSI: -72, scale: scale) == "Medium range")
        #expect(SignalScale.distanceGuidance(forRSSI: -80, scale: scale) == "Too far from router")
        #expect(SignalScale.distanceGuidance(forRSSI: nil, scale: scale) == nil)

        var wider = SignalScale()
        wider.bands = [band(-65, "Excellent"), band(-70, "Good"),
                       band(-75, "Fair"), band(nil, "Weak")]
        #expect(SignalScale.distanceGuidance(forRSSI: -60, scale: wider) == "Near router")

        // No scale loaded: no phrase, never a Swift-authored one.
        #expect(SignalScale.distanceGuidance(forRSSI: -43) == nil)
        #expect(SignalScale.distanceGuidance(forRSSI: -43, scale: nil) == nil)
    }

    @Test func wifiOnlyScanWarningDoesNotBlameInternetHop() {
        let degraded = StageResolver.DegradedSnapshot(
            headline: "Calls & gaming may lag",
            subtitle: "38 ms ping · 1ms jitter (idle)",
            isCritical: false,
            affectedActivities: ["Calls", "Gaming"]
        )
        let result = RouteWarningResolver.resolve(
            linkUp: true,
            isWiFi: true,
            stage: .degraded(degraded),
            firedCategories: ["wifi"],
            gwLoss: 0.0,
            gwPing: 4.0,
            gwJitter: 1.0,
            inetLoss: 0.0,
            inetPing: 38.0,
            inetJitter: 1.0,
            hasRecentRoam: false,
            wifiRuleTint: .yellow
        )

        #expect(!result.internetWarn)
        #expect(!result.routerWarn)
        #expect(result.culpritHop == nil)
    }

    // MARK: - Unified 3-Tier Route Severity & Inline Wi-Fi Bottleneck Pill (V1)

    @Test func severeLossElevatesRouterAndInternetToCritical() {
        let route = RouteWarningResolver.Result(
            isWifiLaggy: true,
            macStatusGood: true,
            routerWarn: true,
            internetWarn: true,
            culpritHop: "router"
        )
        let health = RouteWarningResolver.resolveThreeTierHealth(
            route: route,
            linkDown: false,
            macKnown: true,
            routerMeasured: true,
            internetMeasured: true,
            isWiFi: true,
            gwLoss: 28.0,
            inetLoss: 30.0,
            wifiTxRateMbps: 433.0,
            wifiRSSI: -54,
            isCriticalStage: true,
            firedRules: ["L1", "G2"]
        )
        #expect(health.mac == .healthy)
        #expect(health.router == .critical)
        #expect(health.internet == .critical)
        #expect(health.wifiLegPill?.label == "Wi-Fi lag")
        #expect(health.wifiLegPill?.severity == .critical)
    }

    @Test func wifiTxCollapseSurfacesInlineLegPill() {
        let route = RouteWarningResolver.Result(
            isWifiLaggy: false,
            macStatusGood: true,
            routerWarn: false,
            internetWarn: false,
            culpritHop: nil
        )
        let health = RouteWarningResolver.resolveThreeTierHealth(
            route: route,
            linkDown: false,
            macKnown: true,
            routerMeasured: true,
            internetMeasured: true,
            isWiFi: true,
            gwLoss: 0.0,
            inetLoss: 0.0,
            wifiTxRateMbps: 6.0,
            wifiRSSI: -72,
            isCriticalStage: false,
            firedRules: ["W4"]
        )
        #expect(health.wifiLegPill?.label == "6 Mbps TX")
        #expect(health.wifiLegPill?.severity == .critical)
    }

    @Test func weakWifiSignalSurfacesInlineWeakSignalPill() {
        let route = RouteWarningResolver.Result(
            isWifiLaggy: true,
            macStatusGood: false,
            routerWarn: false,
            internetWarn: false,
            culpritHop: "wifi"
        )
        let health = RouteWarningResolver.resolveThreeTierHealth(
            route: route,
            linkDown: false,
            macKnown: true,
            routerMeasured: true,
            internetMeasured: true,
            isWiFi: true,
            gwLoss: 2.0,
            inetLoss: 2.0,
            wifiTxRateMbps: 72.0,
            wifiRSSI: -84,
            isCriticalStage: false,
            firedRules: ["W1"]
        )
        #expect(health.mac == .warning)
        #expect(health.wifiLegPill?.label == "Weak -84 dBm")
        #expect(health.wifiLegPill?.severity == .critical)
    }

    @Test func linkDownMarksMacDownAndRemoteHopsUnknownWithNoPill() {
        let route = RouteWarningResolver.Result(
            isWifiLaggy: false,
            macStatusGood: false,
            routerWarn: false,
            internetWarn: false,
            culpritHop: nil
        )
        let health = RouteWarningResolver.resolveThreeTierHealth(
            route: route,
            linkDown: true,
            macKnown: true,
            routerMeasured: false,
            internetMeasured: false,
            isWiFi: true,
            gwLoss: nil,
            inetLoss: nil,
            wifiTxRateMbps: nil,
            wifiRSSI: nil,
            isCriticalStage: true,
            firedRules: []
        )
        #expect(health.mac == .down)
        #expect(health.router == .unknown)
        #expect(health.internet == .unknown)
        #expect(health.wifiLegPill == nil)
    }

    @Test func filteredInternetLossDoesNotEscalateWarningToCritical() {
        let route = RouteWarningResolver.Result(
            isWifiLaggy: false,
            macStatusGood: true,
            routerWarn: false,
            internetWarn: true,
            culpritHop: "internet"
        )
        let health = RouteWarningResolver.resolveThreeTierHealth(
            route: route,
            linkDown: false,
            macKnown: true,
            routerMeasured: true,
            internetMeasured: true,
            isWiFi: true,
            gwLoss: 0.0,
            inetLoss: 100.0,
            wifiTxRateMbps: 433.0,
            wifiRSSI: -52,
            isCriticalStage: false,
            firedRules: ["ICMP-1", "D1"],
            gatewayPingFiltered: false,
            internetPingFiltered: true
        )
        #expect(health.internet == .warning)
    }
}
