import Foundation
import Testing
@testable import HopwatchGUI

@Suite struct HopAttributionTests {

    @Test func wifiDegradedVsGatewayLossAttributesToWifi() {
        // G1: Gateway loss caused by poor Wi-Fi link
        let result = HopAttributionResolver.resolve(
            rules: ["G1"],
            isWifi: true,
            wifiRSSI: -82,
            gatewayRTT: 12.0,
            gatewayLoss: 30.0,
            inetLoss: 30.0
        )
        #expect(result.culprit == .wifi)
        #expect(result.wifiHealth == .critical)
        #expect(result.reassurance.contains("Wi-Fi") || result.reassurance.contains("wireless"))
    }

    @Test func gatewayLossWithStrongWifiAttributesToRouter() {
        // G2: Gateway loss while Wi-Fi signal is strong
        let result = HopAttributionResolver.resolve(
            rules: ["G2"],
            isWifi: true,
            wifiRSSI: -45,
            gatewayRTT: 1.2,
            gatewayLoss: 25.0,
            inetLoss: 25.0
        )
        #expect(result.culprit == .router)
        #expect(result.wifiHealth == .healthy)
        #expect(result.routerHealth == .critical)
        #expect(result.reassurance.contains("router"))
    }

    @Test func routerHealthyAndInternetLossAttributesToISP() {
        // P1 / P2: Total or high packet loss past router
        let result = HopAttributionResolver.resolve(
            rules: ["P1"],
            isWifi: true,
            wifiRSSI: -48,
            gatewayRTT: 1.1,
            gatewayLoss: 0.0,
            inetLoss: 100.0
        )
        #expect(result.culprit == .isp)
        #expect(result.wifiHealth == .healthy)
        #expect(result.routerHealth == .healthy)
        #expect(result.ispHealth == .critical)
        #expect(result.reassurance.contains("Internet Service Provider") || result.reassurance.contains("ISP"))
    }

    @Test func localBufferbloatVsISPBufferbloat() {
        // B1: Local router bufferbloat
        let r1 = HopAttributionResolver.resolve(
            rules: ["B1"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 1.5,
            bufferbloatGW: 220.0,
            bufferbloatInet: 230.0
        )
        #expect(r1.culprit == .router)
        #expect(r1.routerHealth == .warning)

        // B2: Upstream ISP bufferbloat
        let r2 = HopAttributionResolver.resolve(
            rules: ["B2"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 1.5,
            bufferbloatGW: 10.0,
            bufferbloatInet: 250.0
        )
        #expect(r2.culprit == .isp)
        #expect(r2.routerHealth == .healthy)
        #expect(r2.ispHealth == .warning)
    }

    @Test func allClearWhenZeroFaults() {
        let result = HopAttributionResolver.resolve(
            rules: [],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 1.5,
            gatewayLoss: 0.0,
            inetRTT: 14.0,
            inetLoss: 0.0
        )
        #expect(result.culprit == .none)
        #expect(result.wifiHealth == .healthy)
        #expect(result.routerHealth == .healthy)
        #expect(result.ispHealth == .healthy)
        #expect(result.reassurance.contains("cleanly") || result.reassurance.contains("healthy"))
    }

    @Test func wifiRateCollapseAndAsymmetricLinkAttributeToWifi() {
        // W4: Transmit rate collapse
        let w4 = HopAttributionResolver.resolve(
            rules: ["W4"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 2.0
        )
        #expect(w4.culprit == .wifi)
        #expect(w4.wifiHealth == .warning)
        #expect(w4.reassurance.contains("rate has collapsed"))

        // W5: Asymmetric Wi-Fi return path loss
        let w5 = HopAttributionResolver.resolve(
            rules: ["W5"],
            isWifi: true,
            wifiRSSI: -60,
            gatewayRTT: 2.0,
            gatewayLoss: 15.0
        )
        #expect(w5.culprit == .wifi)
        #expect(w5.wifiHealth == .warning)
        #expect(w5.reassurance.contains("asymmetric link"))

        // AWDL-1: Apple Wireless Direct Link channel hopping
        let awdl = HopAttributionResolver.resolve(
            rules: ["AWDL-1"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 12.0
        )
        #expect(awdl.culprit == .wifi)
        #expect(awdl.wifiHealth == .warning)
        #expect(awdl.headline == "AirDrop Latency Spikes")
        #expect(awdl.badgeTitle == "Culprit: macOS AirDrop")
        #expect(awdl.reassurance.contains("Apple Wireless Direct Link"))

        // D5: Primary DNS unresponsive, falling back to secondary
        let d5 = HopAttributionResolver.resolve(
            rules: ["D5"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 1.5,
            gatewayLoss: 0.0,
            inetRTT: 15.0,
            inetLoss: 0.0
        )
        #expect(d5.culprit == .isp)
        #expect(d5.ispHealth == .warning)
        #expect(d5.reassurance.contains("primary DNS server is unresponsive"))

        // W6: Suboptimal 2.4 GHz band trapping
        let w6 = HopAttributionResolver.resolve(
            rules: ["W6"],
            isWifi: true,
            wifiRSSI: -55,
            gatewayRTT: 2.0
        )
        #expect(w6.culprit == .wifi)
        #expect(w6.wifiHealth == .warning)
        #expect(w6.headline == "Connected to 2.4 GHz Wi-Fi Band")
        #expect(w6.badgeTitle == "Advisory: 2.4 GHz Band")
        #expect(w6.reassurance.contains("slower 2.4 GHz band"))

        // WS-1: Crowded Wi-Fi channel with zero packet loss
        let ws1 = HopAttributionResolver.resolve(
            rules: ["WS-1"],
            isWifi: true,
            wifiRSSI: -56,
            gatewayRTT: 19.4,
            gatewayLoss: 0.0,
            inetRTT: 76.0,
            inetLoss: 0.0
        )
        #expect(ws1.culprit == .wifi)
        #expect(ws1.wifiHealth == .warning)
        #expect(ws1.headline == "Wi-Fi Channel Crowded")
        #expect(ws1.badgeTitle == "Advisory: Crowded Channel")
        #expect(!ws1.reassurance.contains("dropping packets"))
        #expect(ws1.reassurance.contains("crowded by neighboring networks"))

        // Upstream packet loss (12%) vs Outage (100%)
        let ispDegraded = HopAttributionResolver.resolve(
            rules: ["L2"],
            isWifi: true,
            wifiRSSI: -49,
            gatewayRTT: 8.0,
            gatewayLoss: 0.0,
            inetRTT: 54.0,
            inetLoss: 12.0
        )
        #expect(ispDegraded.culprit == .isp)
        #expect(ispDegraded.badgeTitle == "Culprit: Upstream Packet Loss")

        let ispOutage = HopAttributionResolver.resolve(
            rules: ["P1"],
            isWifi: true,
            wifiRSSI: -49,
            gatewayRTT: 8.0,
            gatewayLoss: 0.0,
            inetRTT: 0.0,
            inetLoss: 100.0
        )
        #expect(ispOutage.culprit == .isp)
        #expect(ispOutage.badgeTitle == "Culprit: ISP Outage")
    }

    @Test func browserDesyncAttributesToMac() {
        // BR-1 alone: browser updated in background, needs relaunch
        let brAlone = HopAttributionResolver.resolve(
            rules: ["BR-1"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 1.5,
            gatewayLoss: 0.0,
            inetRTT: 14.0,
            inetLoss: 0.0
        )
        #expect(brAlone.culprit == .mac)
        #expect(brAlone.macHealth == .warning)
        #expect(brAlone.wifiHealth == .healthy)
        #expect(brAlone.routerHealth == .healthy)
        #expect(brAlone.ispHealth == .healthy)
        #expect(brAlone.headline == "Browser Needs Relaunch")
        #expect(brAlone.badgeTitle == "Culprit: Browser App")
        #expect(brAlone.reassurance.contains("reopening the browser finishes the update"))

        // BR-1 co-occurring with advisory Wi-Fi channel crowding (WS-1):
        // BR-1 breaks browsing, so Mac app remains primary culprit rather than blaming router/Wi-Fi
        let brWithCrowding = HopAttributionResolver.resolve(
            rules: ["WS-1", "BR-1"],
            isWifi: true,
            wifiRSSI: -56,
            gatewayRTT: 15.0,
            gatewayLoss: 0.0,
            inetRTT: 40.0,
            inetLoss: 0.0
        )
        #expect(brWithCrowding.culprit == .mac)
        #expect(brWithCrowding.macHealth == .warning)
        #expect(brWithCrowding.wifiHealth == .warning)
        #expect(brWithCrowding.badgeTitle == "Culprit: Browser App")
        #expect(brWithCrowding.headline == "Browser Needs Relaunch")

        // BR-1 co-occurring with weak Wi-Fi (W1, RSSI -79 dBm):
        // Browser is broken on disk, so Mac app remains culprit rather than blaming weak Wi-Fi
        let brWithWeakWifi = HopAttributionResolver.resolve(
            rules: ["W1", "BR-1"],
            isWifi: true,
            wifiRSSI: -79,
            gatewayRTT: 10.0,
            gatewayLoss: 0.0,
            inetRTT: 25.0,
            inetLoss: 0.0
        )
        #expect(brWithWeakWifi.culprit == .mac)
        #expect(brWithWeakWifi.macHealth == .warning)
        #expect(brWithWeakWifi.wifiHealth == .warning)
        #expect(brWithWeakWifi.badgeTitle == "Culprit: Browser App")
        #expect(brWithWeakWifi.headline == "Browser Needs Relaunch")
    }

    @Test func icmpFilteredDoesNotAccuseISPOfOutage() {
        // ICMP-1: Internet ping blocked while TCP works; TCP-1 is gateway filtering.
        let result = HopAttributionResolver.resolve(
            rules: ["ICMP-1"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 1.5,
            gatewayLoss: 0.0,
            inetRTT: nil,
            inetLoss: 100.0
        )
        #expect(result.culprit == .none)
        #expect(result.wifiHealth == .healthy)
        #expect(result.routerHealth == .healthy)
        #expect(result.ispHealth == .healthy)
        #expect(result.badgeTitle == "All Hops Healthy")
        #expect(result.isRouterFirewallFiltered == false)
    }

    @Test func routerFirewallShieldBadgeDetected() {
        // TCP-1: Gateway ping blocked by router firewall while web traffic works
        let result = HopAttributionResolver.resolve(
            rules: ["TCP-1"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: nil,
            gatewayLoss: 100.0,
            inetRTT: 18.0,
            inetLoss: 0.0
        )
        #expect(result.isRouterFirewallFiltered == true)
        #expect(result.culprit == .none)
        #expect(result.wifiHealth == .healthy)
        #expect(result.routerHealth == .healthy)
        #expect(result.ispHealth == .healthy)
    }

    @Test func wifiHandoverDetectedAttributesToWifiNotice() {
        // Recent AP handoff with minor transient gateway loss
        let result = HopAttributionResolver.resolve(
            rules: [],
            isWifi: true,
            wifiRSSI: -58,
            gatewayRTT: 2.5,
            gatewayLoss: 5.0,
            inetRTT: 15.0,
            inetLoss: 5.0,
            recentRoamed: true
        )
        #expect(result.culprit == .wifi)
        #expect(result.badgeTitle == "Notice: Wi-Fi Roamed")
        #expect(result.routerHealth == .healthy)
        #expect(result.reassurance.contains("roamed between Wi-Fi access points"))
    }

    @Test func weakWifiPositionAttributesToWifiCulprit() {
        // Weak Wi-Fi based on physical position (-78 dBm)
        let result = HopAttributionResolver.resolve(
            rules: [],
            isWifi: true,
            wifiRSSI: -78,
            gatewayRTT: 15.0,
            gatewayLoss: 5.0,
            inetRTT: 35.0,
            inetLoss: 5.0
        )
        #expect(result.culprit == .wifi)
        #expect(result.badgeTitle == "Culprit: Weak Wi-Fi")
        #expect(result.reassurance.contains("physical position"))
    }

    @Test func nt1ClockDriftAttributesToMacCulprit() {
        let result = HopAttributionResolver.resolve(
            rules: ["NT-1"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 2.0,
            gatewayLoss: 0.0
        )
        #expect(result.culprit == .mac)
        #expect(result.macHealth == .critical)
        #expect(result.reassurance.contains("system clock has drifted significantly"))
    }

    @Test func strongWifiSignalDoesNotClaimWeakSignalOnInstability() {
        let result = HopAttributionResolver.resolve(
            rules: ["G1"],
            isWifi: true,
            wifiRSSI: -45,
            gatewayRTT: 20.0,
            gatewayLoss: 25.0
        )
        #expect(result.culprit == .wifi)
        #expect(!result.reassurance.contains("signal is weak (-45 dBm)"))
        #expect(result.reassurance.contains("dropping packets"))
    }

    @Test func ruleTablesFollowTheCatalogSeverityAndCategory() {
        // DI-2 (duplicate IP on the LAN) is critical and local: never an ISP warning.
        let di2 = HopAttributionResolver.resolve(rules: ["DI-2"], isWifi: true, wifiRSSI: -50, gatewayRTT: 2.0, gatewayLoss: 0.0, inetRTT: 20.0, inetLoss: 0.0)
        #expect(di2.routerHealth == .critical)
        #expect(di2.ispHealth == .healthy)
        #expect(di2.culprit == .router)
        #expect(di2.badgeTitle == "Culprit: Duplicate IP")

        // D1 (flaky resolver) is a warning, not a critical on the internet hop.
        let d1 = HopAttributionResolver.resolve(rules: ["D1"], isWifi: true, wifiRSSI: -50, gatewayRTT: 2.0, gatewayLoss: 0.0, inetRTT: 20.0, inetLoss: 0.0)
        #expect(d1.ispHealth == .warning)

        // WD-1 (flapping) is a warning and ETH-2 (half duplex) is critical.
        let wd1 = HopAttributionResolver.resolve(rules: ["WD-1"], isWifi: true, wifiRSSI: -50, gatewayRTT: 2.0, gatewayLoss: 0.0)
        #expect(wd1.wifiHealth == .warning)
        let eth2 = HopAttributionResolver.resolve(rules: ["ETH-2"], isWifi: false, gatewayRTT: 2.0, gatewayLoss: 0.0)
        #expect(eth2.routerHealth == .critical)

        // Info-only rules are notes, not faults: nothing escalates.
        for info in ["EDNS-1", "LAN-1", "DH-2", "SP-1"] {
            let r = HopAttributionResolver.resolve(rules: [info], isWifi: true, wifiRSSI: -50, gatewayRTT: 2.0, gatewayLoss: 0.0, inetRTT: 20.0, inetLoss: 0.0)
            #expect(r.macHealth == .healthy && r.wifiHealth == .healthy && r.routerHealth == .healthy && r.ispHealth == .healthy, "\(info) must not escalate any hop")
            #expect(r.culprit == .none)
        }

        // CONN-1's wording is the catalog's, not an invented cause.
        let conn = HopAttributionResolver.resolve(rules: ["CONN-1"], isWifi: true, wifiRSSI: -50, gatewayRTT: 2.0, gatewayLoss: 0.0, inetRTT: 20.0, inetLoss: 0.0)
        #expect(conn.culprit == .mac)
        #expect(conn.reassurance.contains("refused or dropped"))
        #expect(!conn.reassurance.contains("connection table"))
    }

    @Test func weakSignalCutoffIsStrictlyBelowTheCLIThreshold() {
        #expect(HopAttributionResolver.weakWifiSignalDBm == -75)
        #expect(HopAttributionResolver.resolve(rules: [], isWifi: true, wifiRSSI: -75).wifiHealth == .healthy)
        #expect(HopAttributionResolver.resolve(rules: [], isWifi: true, wifiRSSI: -76).wifiHealth == .warning)
    }

    @Test func routerAdminButtonFollowsTheCatalogNotTheRuleIDPrefix() throws {
        let json = #"""
        {"schema": 6, "rules": [
          {"id": "G3", "category": "router", "fix_target": "you"},
          {"id": "B1", "category": "load", "fix_target": "your_router"},
          {"id": "B2", "category": "load", "fix_target": "your_isp"},
          {"id": "BR-1", "category": "internet", "fix_target": "you"},
          {"id": "BL-1", "category": "baseline", "fix_target": "you"}
        ]}
        """#
        let catalog = try JSONDecoder().decode(RulesCatalog.self, from: Data(json.utf8))
        #expect(HopAttributionResolver.isRouterRule("G3", catalog: catalog))
        #expect(HopAttributionResolver.isRouterRule("B1", catalog: catalog))
        #expect(!HopAttributionResolver.isRouterRule("B2", catalog: catalog))
        #expect(!HopAttributionResolver.isRouterRule("BR-1", catalog: catalog))
        #expect(!HopAttributionResolver.isRouterRule("BL-1", catalog: catalog))
        // No catalog yet: only the gateway rules are assumed.
        #expect(HopAttributionResolver.isRouterRule("G2", catalog: nil))
        #expect(!HopAttributionResolver.isRouterRule("BR-1", catalog: nil))
    }

    @Test func doubleNatRuleDoesNotBlameRouter() {
        let result = HopAttributionResolver.resolve(
            rules: ["NAT-1"],
            isWifi: true,
            wifiRSSI: -50,
            gatewayRTT: 1.5,
            gatewayLoss: 0.0,
            inetRTT: 14.0,
            inetLoss: 0.0
        )
        #expect(result.culprit == .none)
        #expect(result.routerHealth == .healthy)
        #expect(result.wifiHealth == .healthy)
        #expect(result.ispHealth == .healthy)
    }
}
