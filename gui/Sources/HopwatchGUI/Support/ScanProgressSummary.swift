import Foundation

/// Pure presentation model that translates low-level CLI `--progress` phase
/// events into a single, congruent, plain-English progress summary for the
/// menu bar dropdown (and hero subtitles across the app).
///
/// Design rules:
/// - **Mechanism only, never verdict.** Every string describes *which check is
///   running*, never whether the network is good or bad.
/// - **Strict chronological order.** The grouped stages match `bin/hopwatch`'s
///   exact execution sequence (`iface..dhcp` → `public..parallel_batch` →
///   `internet_ping..bufferbloat` → `mtu..availability` → `speedtest`) so the
///   milestone strip advances strictly left-to-right without jumping backward.
/// - **Graceful fallback.** Any future CLI phase name not in the lookup table
///   falls back to `PhaseLabel.humanised(_:)`.
enum ScanProgressSummary {

    enum StageState: Equatable, Sendable {
        case pending
        case active
        case done
        case skipped
    }

    struct Stage: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
        let state: StageState
        let tooltip: String
    }

    struct Snapshot: Equatable, Sendable {
        let activityText: String
        let trailingText: String?
        let fraction: Double?
        let stages: [Stage]
    }

    // Chronological phase groups matching `bin/hopwatch` lines 1144–1221.
    private static let linkPhases: Set<String> = [
        "iface", "vpn", "wifi", "gateway", "arp", "netid", "dhcp"
    ]
    private static let servicesPhases: Set<String> = [
        "public", "dns", "ipv6", "tcp_reach", "ntp", "hosts", "browser",
        "wifi_scan", "wifi_disconnect", "wan_lb", "wan_upnp", "path",
        "traffic", "parallel_batch"
    ]
    private static let latencyPhases: Set<String> = [
        "internet_ping", "bufferbloat"
    ]
    private static let routePhases: Set<String> = [
        "mtu", "traceroute", "nat", "mtr", "watchdog", "availability"
    ]
    private static let speedPhases: Set<String> = [
        "speedtest"
    ]

    /// Builds a complete snapshot for the unified top check progress card.
    @MainActor
    static func snapshot(
        from progress: ScanProgress,
        isWiFi: Bool,
        isSpeedTestOnly: Bool = false
    ) -> Snapshot {
        let activity = activityDescription(
            from: progress,
            isWiFi: isWiFi,
            isSpeedTestOnly: isSpeedTestOnly
        )

        let stages = buildStages(
            from: progress,
            isWiFi: isWiFi,
            isSpeedTestOnly: isSpeedTestOnly
        )

        let fraction: Double?
        let trailingText: String?

        if isSpeedTestOnly || progress.mode == "speed-only" {
            if let speedFrac = progress.speed?.progress {
                let clamped = min(max(speedFrac, 0), 1)
                fraction = clamped
                trailingText = "\(Int((clamped * 100).rounded()))%"
            } else if progress.hasPlan {
                let weighted = progress.weights.progress(
                    mode: progress.mode ?? "",
                    phases: progress.phases,
                    speedProgress: progress.speed?.progress,
                    bufferbloatProgress: progress.bufferbloat?.progress
                )
                fraction = weighted.fraction
                trailingText = formattedTrailing(weighted: weighted, progress: progress)
            } else {
                fraction = nil
                trailingText = nil
            }
        } else if progress.hasPlan {
            let weighted = progress.weights.progress(
                mode: progress.mode ?? "",
                phases: progress.phases,
                speedProgress: progress.speed?.progress,
                bufferbloatProgress: progress.bufferbloat?.progress
            )
            fraction = weighted.fraction
            trailingText = formattedTrailing(weighted: weighted, progress: progress)
        } else {
            fraction = nil
            trailingText = nil
        }

        return Snapshot(
            activityText: activity,
            trailingText: trailingText,
            fraction: fraction,
            stages: stages
        )
    }

    @MainActor
    private static func formattedTrailing(
        weighted: PhaseWeights.Progress,
        progress: ScanProgress
    ) -> String? {
        if weighted.isLearned {
            if let remaining = weighted.remainingSeconds, remaining > 2 {
                return "~\(ScanProgressView.formatted(seconds: remaining)) left"
            }
            return "Finishing up…"
        }
        guard progress.plannedCount > 0 else { return nil }
        return "\(progress.resolvedCount) of \(progress.plannedCount)"
    }

    /// Plain-English description of the current check activity, suitable for
    /// hero subtitles in both DropdownView and HomeView.
    @MainActor
    static func activityDescription(
        from progress: ScanProgress,
        isWiFi: Bool,
        isSpeedTestOnly: Bool = false
    ) -> String {
        if let text = optionalActivityDescription(from: progress, isWiFi: isWiFi) {
            return text
        }
        if isSpeedTestOnly || progress.mode == "speed-only" {
            return "Preparing speed test…"
        }
        return isWiFi
            ? "Starting Wi-Fi and internet checks…"
            : "Starting network and internet checks…"
    }

    /// Optional variant returning `nil` when no progress events have arrived yet.
    @MainActor
    static func optionalActivityDescription(
        from progress: ScanProgress,
        isWiFi: Bool
    ) -> String? {
        if progress.isSpeedTesting, let speed = progress.speed {
            switch speed.direction {
            case .download:
                if let mbps = speed.mbps {
                    return String(format: "Measuring download speed · %.1f Mbps", mbps)
                }
                return "Measuring download speed…"
            case .upload:
                if let mbps = speed.mbps {
                    return String(format: "Measuring upload speed · %.1f Mbps", mbps)
                }
                return "Measuring upload speed…"
            case .ping:
                return "Measuring speed test server latency…"
            case .prep:
                return "Connecting to speed test server…"
            case .other:
                if let mbps = speed.mbps {
                    return String(format: "Measuring speed · %.1f Mbps", mbps)
                }
                return "Measuring download & upload speed…"
            }
        }

        if let bb = progress.bufferbloat, !bb.stage.isEmpty {
            return "Testing latency under load…"
        }

        let running = progress.phases.filter { $0.state == .running }
        if running.count > 1 {
            let nonWrapper = running.filter { $0.name != "parallel_batch" }
            if nonWrapper.count > 1 {
                return isWiFi
                    ? "Checking DNS, Wi-Fi & web services…"
                    : "Checking DNS & web services…"
            }
            if let single = nonWrapper.first {
                return friendlyPhaseDescription(single.name, isWiFi: isWiFi)
            }
        }
        if let single = running.first {
            return friendlyPhaseDescription(single.name, isWiFi: isWiFi)
        }

        // Between phases: avoid flashing back to a generic "starting" string
        // once work is already underway.
        if progress.hasPlan && progress.resolvedCount > 0 {
            if progress.resolvedCount >= progress.plannedCount {
                return "Finishing up…"
            }
            if let nextPending = progress.phases.first(where: { $0.state == .pending }) {
                return friendlyPhaseDescription(nextPending.name, isWiFi: isWiFi)
            }
        }

        return nil
    }

    /// Maps each CLI phase identifier to calm, plain-English wording for end users.
    static func friendlyPhaseDescription(_ phaseName: String, isWiFi: Bool = true) -> String {
        switch phaseName {
        case "iface":
            return isWiFi ? "Checking Wi-Fi interface…" : "Checking network interface…"
        case "vpn":
            return "Checking VPN connection…"
        case "wifi":
            return "Checking Wi-Fi signal & link…"
        case "gateway":
            return "Checking local router…"
        case "arp":
            return "Checking local network devices…"
        case "netid":
            return "Identifying network…"
        case "dhcp":
            return "Checking router address lease…"
        case "public":
            return "Checking internet access & public IP…"
        case "dns":
            return "Checking DNS lookups…"
        case "ipv6":
            return "Checking IPv6 support…"
        case "tcp_reach":
            return "Checking web & HTTPS reachability…"
        case "ntp":
            return "Checking clock sync…"
        case "hosts":
            return "Checking local host entries…"
        case "browser":
            return "Checking web connectivity…"
        case "wifi_scan":
            return "Scanning nearby Wi-Fi channels…"
        case "wifi_disconnect":
            return "Checking recent Wi-Fi drops…"
        case "wan_lb":
            return "Checking ISP routing stability…"
        case "wan_upnp":
            return "Checking router port mapping…"
        case "path":
            return "Checking network path…"
        case "traffic":
            return "Checking active bandwidth usage…"
        case "parallel_batch":
            return isWiFi
                ? "Checking DNS, Wi-Fi & web services…"
                : "Checking DNS & web services…"
        case "internet_ping":
            return "Measuring internet latency & packet loss…"
        case "bufferbloat":
            return "Testing latency under load…"
        case "mtu":
            return "Checking route packet size (MTU)…"
        case "traceroute":
            return "Tracing route to the internet…"
        case "nat":
            return "Checking router NAT path…"
        case "mtr":
            return "Measuring per-hop packet loss…"
        case "watchdog":
            return "Checking background monitor…"
        case "availability":
            return "Reviewing connection reliability…"
        case "speedtest":
            return "Measuring download & upload speed…"
        default:
            return "\(PhaseLabel.humanised(phaseName))…"
        }
    }

    /// Short plain-English label for detailed phase grids (`ScanProgressView`),
    /// avoiding cryptic CLI identifiers like `iface`, `netid`, `wan_lb`, `tcp_reach`.
    static func friendlyPhaseTitle(_ phaseName: String) -> String {
        switch phaseName {
        case "iface":           return "Network interface"
        case "vpn":             return "VPN tunnel"
        case "wifi":            return "Wi-Fi link"
        case "gateway":         return "Local router"
        case "arp":             return "Local devices"
        case "netid":           return "Network identity"
        case "dhcp":            return "Router lease (DHCP)"
        case "public":          return "Public IP & access"
        case "dns":             return "DNS lookups"
        case "ipv6":            return "IPv6 support"
        case "tcp_reach":       return "Web reachability"
        case "ntp":             return "Clock sync"
        case "hosts":           return "Local hosts"
        case "browser":         return "Browser access"
        case "wifi_scan":       return "Nearby Wi-Fi"
        case "wifi_disconnect": return "Wi-Fi drops"
        case "wan_lb":          return "ISP routing"
        case "wan_upnp":        return "Router port mapping"
        case "path":            return "Network path"
        case "traffic":         return "Active traffic"
        case "parallel_batch":  return "Service checks"
        case "internet_ping":   return "Internet ping"
        case "bufferbloat":     return "Latency under load"
        case "mtu":             return "Packet size (MTU)"
        case "traceroute":      return "Traceroute"
        case "nat":             return "Router NAT"
        case "mtr":             return "Per-hop loss"
        case "watchdog":        return "Background monitor"
        case "availability":    return "Reliability log"
        case "speedtest":       return "Speed test"
        default:                return PhaseLabel.humanised(phaseName)
        }
    }

    /// Human-readable skip reason for detailed phase rows, translating raw CLI
    /// flags and legacy command hints into plain English.
    static func friendlySkipReason(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "skipped" }
        let lower = raw.lowercased()
        if lower == "--quick" { return "quick check" }
        if lower == "--no-speed" || lower == "speed test not requested" { return "not requested" }
        if lower == "--no-bufferbloat" { return "not requested" }
        if lower.contains("no event journal") { return "no event log" }
        if lower.contains("nettop not available") { return "unavailable" }
        if lower.contains("no speedtest cli") { return "tool not installed" }
        return raw.replacingOccurrences(of: "netdiag", with: "hopwatch")
    }

    /// Human-readable scan mode label for detailed progress headers.
    static func friendlyModeLabel(_ mode: String) -> String {
        switch mode {
        case "full":             return "full check"
        case "quick":            return "quick check"
        case "speed-only":       return "speed test"
        case "mtu-only":         return "MTU check"
        case "wifi-only":        return "Wi-Fi check"
        case "dns-only":         return "DNS check"
        case "ping-only":        return "ping check"
        case "bufferbloat-only": return "load check"
        default:                 return mode
        }
    }

    // MARK: - Chronological Stages

    @MainActor
    private static func buildStages(
        from progress: ScanProgress,
        isWiFi: Bool,
        isSpeedTestOnly: Bool
    ) -> [Stage] {
        guard !isSpeedTestOnly, progress.mode != "speed-only", progress.hasPlan else {
            return []
        }

        let phasesByName = Dictionary(
            progress.phases.map { ($0.name, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        if progress.mode == "quick" {
            let linkTitle = isWiFi ? "Wi-Fi" : "Link"
            let quickServiceNames = servicesPhases.union(["nat", "watchdog", "availability"])
            return [
                Stage(
                    id: "link",
                    title: linkTitle,
                    state: stageState(for: linkPhases, in: phasesByName),
                    tooltip: isWiFi
                        ? "Wi-Fi link, local router, DHCP lease, and VPN"
                        : "Network interface, local router, DHCP lease, and VPN"
                ),
                Stage(
                    id: "services",
                    title: "Services",
                    state: stageState(for: quickServiceNames, in: phasesByName),
                    tooltip: "Public IP, DNS lookups, HTTPS reachability, and routing"
                )
            ]
        }

        let linkTitle = isWiFi ? "Wi-Fi" : "Link"
        let defs: [(id: String, title: String, phases: Set<String>, tooltip: String)] = [
            (
                "link",
                linkTitle,
                linkPhases,
                isWiFi
                    ? "Wi-Fi link, local router, DHCP lease, and VPN"
                    : "Network interface, local router, DHCP lease, and VPN"
            ),
            (
                "services",
                "Services",
                servicesPhases,
                isWiFi
                    ? "Public IP, DNS lookups, nearby Wi-Fi channels, and web access"
                    : "Public IP, DNS lookups, and web access"
            ),
            (
                "latency",
                "Latency",
                latencyPhases,
                "Internet ping, packet loss, and latency under load (bufferbloat)"
            ),
            (
                "route",
                "Route",
                routePhases,
                "Path packet size (MTU), traceroute, per-hop loss, and NAT"
            ),
            (
                "speed",
                "Speed",
                speedPhases,
                "Download and upload throughput test"
            )
        ]

        return defs.compactMap { def in
            let present = def.phases.compactMap { phasesByName[$0] }
            guard !present.isEmpty else { return nil }
            return Stage(
                id: def.id,
                title: def.title,
                state: stageState(for: def.phases, in: phasesByName),
                tooltip: def.tooltip
            )
        }
    }

    private static func stageState(
        for names: Set<String>,
        in phasesByName: [String: ScanProgress.Phase]
    ) -> StageState {
        let matching = names.compactMap { phasesByName[$0] }
        guard !matching.isEmpty else { return .pending }

        if matching.contains(where: { $0.state == .running }) {
            return .active
        }
        if matching.allSatisfy({ $0.state == .skipped }) {
            return .skipped
        }
        if matching.allSatisfy({ $0.isResolved }) {
            return matching.contains(where: { $0.state == .done }) ? .done : .skipped
        }
        if matching.contains(where: { $0.state == .done }) {
            // Mid-stage gap between two sequential phases: stay active rather
            // than blinking back to pending.
            return .active
        }
        return .pending
    }
}
