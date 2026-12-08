import SwiftUI

struct NetworkDetailCard: View {
    let memory: NetworkMemory
    let comparison: NetworkComparison?
    var showHeader: Bool
    var showCardTitle: Bool

    init(memory: NetworkMemory, comparison: NetworkComparison? = nil, showHeader: Bool = true, showCardTitle: Bool = false) {
        self.memory = memory
        self.comparison = comparison
        self.showHeader = showHeader
        self.showCardTitle = showCardTitle
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            // Header if enabled
            if showHeader {
                headerRow
            } else if showCardTitle {
                cardTitleRow
            }

            // Performance metrics grid
            metricsGrid

            // Today vs Typical comparison if available and at least one metric is present
            if let comp = comparison, hasAnyComparisonMetric(comp) {
                Divider()
                todayVsTypicalSection(comp)
            }
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.secondary.opacity(0.15), lineWidth: 1)
                )
        )
    }

    private func hasAnyComparisonMetric(_ comp: NetworkComparison) -> Bool {
        comp.currentGatewayLatencyMs != nil || comp.currentLossPct != nil || comp.currentDownMbps != nil
    }

    private var cardTitleRow: some View {
        HStack(spacing: 8) {
            Image(systemName: memory.isLearningBaseline ? "gauge.with.dots.needle.bottom.50percent" : "chart.xyaxis.line")
                .foregroundStyle(.blue)
                .font(.system(size: 13, weight: .semibold))
            Text(memory.isLearningBaseline ? "Performance Profile" : "Typical Performance Baseline")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
            if memory.isLearningBaseline && memory.checkCount > 0 {
                Text("Building baseline (\(memory.checkCount) of 10 checks)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            } else if let last = memory.lastSeenDate {
                Text("Last seen \(RelativeTime.string(from: last))")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var headerRow: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: "memorychip")
                    .foregroundStyle(.blue)
                    .font(.system(size: 14, weight: .semibold))
                Text("Network Memory")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if let last = memory.lastSeenDate {
                    Text("Last seen \(RelativeTime.string(from: last))")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            HStack(alignment: .center, spacing: 6) {
                Text(memory.displayName)
                    .font(.title3.weight(.bold))
                if memory.requiresPortal {
                    HStack(spacing: 3) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 9, weight: .semibold))
                        Text("Sign-in portal")
                            .font(.system(size: 10, weight: .medium))
                    }
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.orange.opacity(0.15))
                    .foregroundStyle(.orange)
                    .clipShape(Capsule())
                }
            }

            if !memory.gateways.isEmpty || !memory.isps.isEmpty {
                Text([memory.gateways.joined(separator: ", "),
                      memory.isps.joined(separator: ", ")]
                        .filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var metricsGrid: some View {
        HStack(alignment: .top, spacing: 12) {
            // Throughput
            metricTile(
                icon: "arrow.up.arrow.down",
                iconColor: .blue,
                label: "Throughput",
                primary: speedDisplay,
                secondary: peakSpeedDisplay
            )

            // Latency & Jitter
            metricTile(
                icon: "gauge.with.needle",
                iconColor: .purple,
                label: "Latency & Jitter",
                primary: latencyDisplay,
                secondary: jitterDisplay
            )

            // Reliability
            metricTile(
                icon: "shield.checkerboard",
                iconColor: reliabilityTint,
                label: "Reliability",
                primary: reliabilityDisplay,
                secondary: reliabilitySubcaption
            )
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private func metricTile(
        icon: String,
        iconColor: Color,
        label: String,
        primary: String,
        secondary: String?
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption2)
                    .foregroundStyle(iconColor)
                Text(label)
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            Text(primary)
                .font(.system(size: 15, weight: .bold, design: .rounded))
                .lineLimit(1)
            if let sec = secondary {
                Text(sec)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color.secondary.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Color.secondary.opacity(0.1), lineWidth: 1)
                )
        )
    }

    private func todayVsTypicalSection(_ comp: NetworkComparison) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.swap")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.blue)
                Text("Today vs Typical for this network")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer()
                Text("Live Comparison")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.blue)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.blue.opacity(0.12), in: Capsule())
            }

            HStack(alignment: .top, spacing: 10) {
                if let curGW = comp.currentGatewayLatencyMs {
                    comparisonChip(
                        icon: "gauge.with.needle",
                        title: "Latency",
                        value: String(format: "%.0f ms", curGW),
                        verdict: comp.gatewayLatencyVerdict,
                        detail: latencyDeltaText(comp)
                    )
                }

                if let curLoss = comp.currentLossPct {
                    comparisonChip(
                        icon: "antenna.radiowaves.left.and.right",
                        title: "Loss",
                        value: LossFormatter.formatPct(curLoss),
                        verdict: comp.lossVerdict,
                        detail: curLoss == 0 ? "Clean link" : "Loss detected"
                    )
                }

                if let curDown = comp.currentDownMbps {
                    comparisonChip(
                        icon: "arrow.down.circle",
                        title: "Download",
                        value: String(format: "%.0f Mbps", curDown),
                        verdict: comp.downSpeedVerdict ?? .normal,
                        detail: speedRatioText(comp)
                    )
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func comparisonChip(
        icon: String,
        title: String,
        value: String,
        verdict: NetworkComparison.MetricVerdict,
        detail: String?
    ) -> some View {
        HStack(spacing: 7) {
            Image(systemName: verdictIcon(for: verdict, defaultIcon: icon))
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(tint(for: verdict))

            VStack(alignment: .leading, spacing: 1) {
                Text("\(title): \(value)")
                    .font(.caption2.weight(.medium))
                if let d = detail {
                    Text(d)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(tint(for: verdict))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(tint(for: verdict).opacity(0.1))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(tint(for: verdict).opacity(0.2), lineWidth: 1)
                )
        )
    }

    private func verdictIcon(for verdict: NetworkComparison.MetricVerdict, defaultIcon: String) -> String {
        switch verdict {
        case .faster:   return "arrow.up.right.circle.fill"
        case .normal:   return "checkmark.circle.fill"
        case .slower:   return "arrow.down.right.circle.fill"
        case .degraded: return "exclamationmark.triangle.fill"
        }
    }

    private func tint(for verdict: NetworkComparison.MetricVerdict) -> Color {
        switch verdict {
        case .faster:   return .green
        case .normal:   return .blue
        case .slower:   return .orange
        case .degraded: return .red
        }
    }

    private func latencyDeltaText(_ comp: NetworkComparison) -> String? {
        guard let delta = comp.gatewayLatencyDeltaMs else { return nil }
        let rounded = max(1, Int(abs(round(delta))))
        switch comp.gatewayLatencyVerdict {
        case .faster:
            return "\(rounded) ms faster"
        case .slower, .degraded:
            return "\(rounded) ms slower"
        case .normal:
            if delta <= -3 { return "\(rounded) ms faster" }
            if delta >= 5 { return "\(rounded) ms slower" }
            return "Typical"
        }
    }

    private func speedRatioText(_ comp: NetworkComparison) -> String? {
        guard let cur = comp.currentDownMbps, let base = comp.baselineDownMbps, base > 0 else { return nil }
        let pct = Int(round((cur / base) * 100))
        return "\(pct)% of typical"
    }

    // Displays
    private var speedDisplay: String {
        if let down = memory.typicalDownMbps {
            if let up = memory.typicalUpMbps {
                return String(format: "%.0f / %.0f Mbps", down, up)
            }
            return String(format: "%.0f Mbps", down)
        }
        return "Unmeasured"
    }

    private var peakSpeedDisplay: String? {
        if let peak = memory.peakDownMbps, let typical = memory.typicalDownMbps, peak > typical {
            return String(format: "Peak: %.0f Mbps", peak)
        }
        if memory.speedTestCount > 0 {
            return memory.speedTestCount == 1 ? "1 test recorded" : "\(memory.speedTestCount) tests recorded"
        }
        return nil
    }

    private var latencyDisplay: String {
        if let lat = memory.typicalGatewayLatencyMs {
            return String(format: "%.1f ms", lat)
        }
        if let lat = memory.typicalInternetLatencyMs {
            return String(format: "%.1f ms (net)", lat)
        }
        return "—"
    }

    private var jitterDisplay: String? {
        if let j = memory.typicalGatewayJitterMs {
            return String(format: "±%.1f ms jitter", j)
        }
        return nil
    }

    var reliabilityDisplay: String {
        if memory.checkCount < 5 {
            if memory.checkCount == 0 { return "—" }
            if memory.incidentCount == 0 { return "All Clean" }
            let clean = max(0, memory.checkCount - memory.incidentCount)
            return "\(clean)/\(memory.checkCount) Clean"
        }
        if let rel = memory.reliabilityPercent {
            return String(format: "%.0f%%", rel)
        }
        return "—"
    }

    private var reliabilitySubcaption: String {
        if memory.checkCount < 5 && memory.checkCount > 0 {
            if memory.incidentCount == 0 {
                return "\(memory.checkCount) check\(memory.checkCount == 1 ? "" : "s") passed"
            }
            return "\(memory.incidentCount) issue\(memory.incidentCount == 1 ? "" : "s") in \(memory.checkCount) check\(memory.checkCount == 1 ? "" : "s")"
        }
        return "\(memory.checkCount) checks"
    }

    private var reliabilityTint: Color {
        if memory.isLearningBaseline || memory.checkCount < 5 {
            if memory.incidentCount == 0 { return .green }
            return .orange
        }
        switch memory.reliabilityGrade {
        case "Excellent", "Good": return .green
        case "Fair":              return .orange
        default:                  return .red
        }
    }
}
