import Testing
import Foundation
@testable import HopwatchGUI

@Suite("ScanProgressTests")
struct ScanProgressTests {

    @Test("speed direction mapping and labels")
    func speedDirectionMapping() {
        let dl = ScanProgress.Speed(stage: "download", progress: 0.5, mbps: 200.0)
        #expect(dl.direction == .download)
        #expect(dl.directionSymbol == "↓")
        #expect(dl.directionLabel == "↓ Download")

        let ul = ScanProgress.Speed(stage: "upload", progress: 0.8, mbps: 50.0)
        #expect(ul.direction == .upload)
        #expect(ul.directionSymbol == "↑")
        #expect(ul.directionLabel == "↑ Upload")

        let ping = ScanProgress.Speed(stage: "ping", progress: 0.2, mbps: nil)
        #expect(ping.direction == .ping)
        #expect(ping.directionSymbol == "●")
        #expect(ping.directionLabel == "Ping")

        let prep = ScanProgress.Speed(stage: "testStart")
        #expect(prep.direction == .prep)
        #expect(prep.directionSymbol == "⋯")
        #expect(prep.directionLabel == "Preparing")

        let other = ScanProgress.Speed(stage: "custom_check")
        #expect(other.direction == .other)
        #expect(other.directionSymbol == nil)
        #expect(other.directionLabel == "Custom check")
    }

    @Test("in-flight speed milestone accumulation and active testing state")
    @MainActor
    func speedMilestoneAccumulation() {
        let progress = ScanProgress()
        #expect(!progress.isSpeedTesting)

        // Ingest plan
        progress.ingest(line: #"{"t":"plan","mode":"full","phases":["gateway","speedtest","mtr"]}"#)
        #expect(!progress.isSpeedTesting)
        #expect(progress.plannedCount == 3)

        // Start speedtest phase
        progress.ingest(line: #"{"t":"phase","name":"speedtest","state":"start"}"#)
        #expect(progress.isSpeedTesting)

        // Download milestone
        progress.ingest(line: #"{"t":"speed","stage":"download","progress":0.45,"mbps":254.3}"#)
        #expect(progress.isSpeedTesting)
        #expect(progress.speed?.mbps == 254.3)
        #expect(progress.speed?.downloadMbps == 254.3)
        #expect(progress.speed?.uploadMbps == nil)
        #expect(progress.speed?.direction == .download)

        // Upload milestone (downloadMbps is preserved!)
        progress.ingest(line: #"{"t":"speed","stage":"upload","progress":0.8,"mbps":84.1}"#)
        #expect(progress.isSpeedTesting)
        #expect(progress.speed?.mbps == 84.1)
        #expect(progress.speed?.downloadMbps == 254.3)
        #expect(progress.speed?.uploadMbps == 84.1)
        #expect(progress.speed?.direction == .upload)

        // Finish speedtest phase -> reverts gracefully
        progress.ingest(line: #"{"t":"phase","name":"speedtest","state":"done","rc":0,"ms":24500}"#)
        #expect(!progress.isSpeedTesting)
        #expect(progress.speed == nil)
    }

    @Test("speedtest skipped reverts gracefully")
    @MainActor
    func speedtestSkippedReverts() {
        let progress = ScanProgress()
        progress.ingest(line: #"{"t":"plan","mode":"quick","phases":["gateway","speedtest"]}"#)
        progress.ingest(line: #"{"t":"phase","name":"speedtest","state":"start"}"#)
        #expect(progress.isSpeedTesting)

        progress.ingest(line: #"{"t":"phase","name":"speedtest","state":"skip","why":"--quick"}"#)
        #expect(!progress.isSpeedTesting)
        #expect(progress.speed == nil)
    }

    @Test("plain-English phase descriptions avoid raw CLI identifiers and verdict words")
    func friendlyPhaseDescriptions() {
        #expect(ScanProgressSummary.friendlyPhaseDescription("wifi_scan") == "Scanning nearby Wi-Fi channels…")
        #expect(ScanProgressSummary.friendlyPhaseDescription("mtu") == "Checking route packet size (MTU)…")
        #expect(ScanProgressSummary.friendlyPhaseDescription("traceroute") == "Tracing route to the internet…")
        #expect(ScanProgressSummary.friendlyPhaseDescription("mtr") == "Measuring per-hop packet loss…")
        #expect(ScanProgressSummary.friendlyPhaseDescription("wan_lb") == "Checking ISP routing stability…")
        #expect(ScanProgressSummary.friendlyPhaseDescription("bufferbloat") == "Testing latency under load…")
        #expect(ScanProgressSummary.friendlyPhaseDescription("parallel_batch", isWiFi: true) == "Checking DNS, Wi-Fi & web services…")
        #expect(ScanProgressSummary.friendlyPhaseDescription("parallel_batch", isWiFi: false) == "Checking DNS & web services…")
        // Unknown future CLI phase falls back gracefully to humanised identifier
        #expect(ScanProgressSummary.friendlyPhaseDescription("future_probe") == "Future probe…")

        // Mechanism only — never verdict words
        let allKnown = [
            "iface", "vpn", "wifi", "gateway", "arp", "netid", "dhcp", "public",
            "dns", "ipv6", "tcp_reach", "ntp", "hosts", "browser", "wifi_scan",
            "wifi_disconnect", "wan_lb", "wan_upnp", "path", "traffic", "parallel_batch",
            "internet_ping", "bufferbloat", "mtu", "traceroute", "nat", "mtr",
            "watchdog", "availability", "speedtest"
        ]
        let forbiddenVerdicts = ["healthy", "unhealthy", "broken", "degraded", "bad", "good", "slow", "fast"]
        for name in allKnown {
            let desc = ScanProgressSummary.friendlyPhaseDescription(name).lowercased()
            for word in forbiddenVerdicts {
                #expect(!desc.contains(word), "Phase \(name) description '\(desc)' should not contain verdict '\(word)'")
            }
        }
    }

    @Test("chronological stage progression stays strictly left-to-right across a full check")
    @MainActor
    func chronologicalStageProgression() {
        let progress = ScanProgress()
        let fullPlan = #"{"t":"plan","mode":"full","phases":["iface","vpn","wifi","gateway","arp","netid","dhcp","public","dns","ipv6","tcp_reach","wifi_scan","parallel_batch","internet_ping","bufferbloat","mtu","traceroute","nat","mtr","watchdog","availability","speedtest"]}"#
        progress.ingest(line: fullPlan)

        // Initial: all 5 stages pending on Wi-Fi
        var snap = ScanProgressSummary.snapshot(from: progress, isWiFi: true)
        #expect(snap.stages.map(\.title) == ["Wi-Fi", "Services", "Latency", "Route", "Speed"])
        #expect(snap.stages.allSatisfy { $0.state == .pending })

        // Wired uses "Link" instead of "Wi-Fi"
        let wiredSnap = ScanProgressSummary.snapshot(from: progress, isWiFi: false)
        #expect(wiredSnap.stages.first?.title == "Link")

        // Stage 1 active
        progress.ingest(line: #"{"t":"phase","name":"wifi","state":"start"}"#)
        snap = ScanProgressSummary.snapshot(from: progress, isWiFi: true)
        #expect(snap.stages.map(\.state) == [.active, .pending, .pending, .pending, .pending])
        #expect(snap.activityText == "Checking Wi-Fi signal & link…")

        // Complete stage 1, start parallel services batch
        for p in ["iface", "vpn", "wifi", "gateway", "arp", "netid", "dhcp"] {
            progress.ingest(line: #"{"t":"phase","name":"\#(p)","state":"done","rc":0,"ms":50}"#)
        }
        progress.ingest(line: #"{"t":"phase","name":"dns","state":"start"}"#)
        progress.ingest(line: #"{"t":"phase","name":"wifi_scan","state":"start"}"#)
        snap = ScanProgressSummary.snapshot(from: progress, isWiFi: true)
        #expect(snap.stages.map(\.state) == [.done, .active, .pending, .pending, .pending])
        #expect(snap.activityText == "Checking DNS, Wi-Fi & web services…")

        // Complete services + latency, enter Route (mtu done, between mtu & traceroute stays active!)
        for p in ["public", "dns", "ipv6", "tcp_reach", "wifi_scan", "parallel_batch", "internet_ping", "bufferbloat"] {
            progress.ingest(line: #"{"t":"phase","name":"\#(p)","state":"done","rc":0,"ms":120}"#)
        }
        progress.ingest(line: #"{"t":"phase","name":"mtu","state":"done","rc":0,"ms":200}"#)
        snap = ScanProgressSummary.snapshot(from: progress, isWiFi: true)
        #expect(snap.stages.map(\.state) == [.done, .done, .done, .active, .pending])
        #expect(snap.activityText == "Tracing route to the internet…")

        // Complete route, enter Speed with live download Mbps
        for p in ["traceroute", "nat", "mtr", "watchdog", "availability"] {
            progress.ingest(line: #"{"t":"phase","name":"\#(p)","state":"done","rc":0,"ms":200}"#)
        }
        progress.ingest(line: #"{"t":"phase","name":"speedtest","state":"start"}"#)
        progress.ingest(line: #"{"t":"speed","stage":"download","progress":0.42,"mbps":142.5}"#)
        snap = ScanProgressSummary.snapshot(from: progress, isWiFi: true)
        #expect(snap.stages.map(\.state) == [.done, .done, .done, .done, .active])
        #expect(snap.activityText == "Measuring download speed · 142.5 Mbps")
    }

    @Test("quick mode collapses to 2 stages and speed-only hides milestone strip")
    @MainActor
    func quickAndSpeedOnlySnapshots() {
        let quick = ScanProgress()
        quick.ingest(line: #"{"t":"plan","mode":"quick","phases":["iface","wifi","gateway","public","dns","internet_ping","speedtest"]}"#)
        quick.ingest(line: #"{"t":"phase","name":"dns","state":"start"}"#)
        let quickSnap = ScanProgressSummary.snapshot(from: quick, isWiFi: true)
        #expect(quickSnap.stages.map(\.title) == ["Wi-Fi", "Services"])

        let speedOnly = ScanProgress()
        speedOnly.ingest(line: #"{"t":"plan","mode":"speed-only","phases":["iface","public","speedtest"]}"#)
        speedOnly.ingest(line: #"{"t":"phase","name":"speedtest","state":"start"}"#)
        speedOnly.ingest(line: #"{"t":"speed","stage":"upload","progress":0.65,"mbps":48.2}"#)
        let speedSnap = ScanProgressSummary.snapshot(from: speedOnly, isWiFi: true, isSpeedTestOnly: true)
        #expect(speedSnap.stages.isEmpty)
        #expect(speedSnap.fraction == 0.65)
        #expect(speedSnap.trailingText == "65%")
        #expect(speedSnap.activityText == "Measuring upload speed · 48.2 Mbps")
    }

    @Test("friendly phase titles, skip reasons, and mode labels translate raw CLI flags")
    func friendlyDetailLabelsAndSkipReasons() {
        #expect(ScanProgressSummary.friendlyPhaseTitle("iface") == "Network interface")
        #expect(ScanProgressSummary.friendlyPhaseTitle("netid") == "Network identity")
        #expect(ScanProgressSummary.friendlyPhaseTitle("wan_lb") == "ISP routing")
        #expect(ScanProgressSummary.friendlyPhaseTitle("tcp_reach") == "Web reachability")
        #expect(ScanProgressSummary.friendlyPhaseTitle("mtu") == "Packet size (MTU)")
        #expect(ScanProgressSummary.friendlyPhaseTitle("future_check") == "Future check")

        #expect(ScanProgressSummary.friendlySkipReason("--quick") == "quick check")
        #expect(ScanProgressSummary.friendlySkipReason("--no-speed") == "not requested")
        #expect(ScanProgressSummary.friendlySkipReason("no event journal (netdiag --install-recorder)") == "no event log")
        #expect(ScanProgressSummary.friendlySkipReason("nettop not available") == "unavailable")

        #expect(ScanProgressSummary.friendlyModeLabel("full") == "full check")
        #expect(ScanProgressSummary.friendlyModeLabel("quick") == "quick check")
        #expect(ScanProgressSummary.friendlyModeLabel("speed-only") == "speed test")
    }
}
