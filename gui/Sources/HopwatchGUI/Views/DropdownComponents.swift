import SwiftUI
import AppKit

/// Building blocks for the dropdown's fixed sections. Dumb views over
/// CLI-sourced values: anything resembling a verdict arrived here as a
/// rule ID, a severity, or CLI prose.

// MARK: - Alert stage card

/// The dropdown's stage card for an alert that has crossed its dwell.
///
/// Lives here rather than inline in `DropdownView` so the `--verify`
/// harness can render *this exact view* for each severity instead of a
/// hand-maintained stand-in — the previous snapshot only ever drew the
/// critical case, which is precisely why every alert wearing critical-red
/// went unnoticed.
struct AlertStageCard: View {
    let alert: StageResolver.AlertSnapshot
    /// How many *other* alerts are active. Folded into the button's label
    /// rather than shown as a second caption: one more active alert is a
    /// fact about this button's destination, not a second thing competing
    /// for the attention the worst alert already has.
    var moreCount: Int = 0
    /// Nil where the card is already at the destination the button would
    /// navigate to — Activity's "Active now" list renders the same card and
    /// a "See all alerts" link pointing at itself would be furniture.
    var onOpen: (() -> Void)?
    var actionButtonTitle: String? = nil
    var onAction: (() -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: look.icon)
                    .foregroundStyle(look.tint)
                Text(alert.title)
                    .font(.callout).fontWeight(.semibold)
                    .lineLimit(2)
            }
            // CLI prose verbatim — the interim body until a scan enriches
            // it, then diagnosis[].summary.
            if !alert.body.isEmpty {
                Text(alert.body)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let actionButtonTitle, let onAction {
                Button(actionButtonTitle, action: onAction)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .padding(.vertical, 2)
            } else if isCaptivePortal {
                Button("Open Sign-In Page") {
                    if let onAction {
                        onAction()
                    } else if let url = URL(string: "http://captive.apple.com/hotspot-detect.html") {
                        NSWorkspace.shared.open(url)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .padding(.vertical, 2)
            }
            HStack {
                Text(attribution)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                // "See all alerts", not "See full report": the destination
                // is the Activity view, which lists what is firing now and
                // the change history behind it. It is not the report card
                // — that lives on Home — and a button promising "+2" more
                // findings has to land somewhere those two are actually
                // listed.
                if let onOpen {
                    Button(moreCount > 0 ? "See all alerts (+\(moreCount))" : "See all alerts",
                           action: onOpen)
                        .buttonStyle(.link)
                        .font(.caption)
                }
            }
        }
        .padding(Theme.Spacing.sm)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(look.tint.opacity(0.08),
                    in: RoundedRectangle(cornerRadius: Theme.Radius.card))
    }

    /// Icon and tint from the CLI's own severity for the firing rule.
    ///
    /// The `rules.isEmpty` branch is load-bearing: rank 0 means two
    /// different things, and only one of them is "not serious". The four
    /// event-driven alerts (VPN dropped, public IP changed, captive
    /// portal, different network) carry no rule *by construction* and are
    /// genuinely informational. A rule-backed alert can also rank 0 —
    /// transiently, before the rules catalog finishes loading, or for a
    /// rule this build has never heard of — and there the safe reading is
    /// the severe one, so it keeps the red it has always had.
    private var look: (icon: String, tint: Color) {
        if alert.rules.isEmpty { return ("info.circle.fill", .blue) }
        switch alert.severityRank {
        case 3:  return ("exclamationmark.triangle.fill", .red)
        case 2:  return ("exclamationmark.triangle", .orange)
        case 1:  return ("info.circle.fill", .blue)
        default: return ("exclamationmark.triangle.fill", .red)
        }
    }

    /// "rule G2 · 3m ago". Omits the rule segment cleanly for the alerts
    /// that carry none, rather than printing "rule  · 3m ago".
    private var attribution: String {
        guard let rule = alert.rules.min() else {
            return RelativeTime.string(from: alert.raisedAt)
        }
        return "rule \(rule) · \(RelativeTime.string(from: alert.raisedAt))"
    }

    private var isCaptivePortal: Bool {
        alert.id == "captive-portal"
            || alert.rules.contains("CP-1")
            || alert.title.localizedCaseInsensitiveContains("sign in")
            || alert.title.localizedCaseInsensitiveContains("captive")
    }
}

// MARK: - Instrument grid cell

struct InstrumentCell: View {
    let label: String
    let value: String
    var unit: String? = nil
    var tint: Color = .primary
    var help: String? = nil

    private var resolvedHelp: String {
        if let help, !help.isEmpty { return help }
        return MetricGlossary.entry(for: label)?.fullHelp ?? ""
    }

    var body: some View {
        VStack(spacing: 2) {
            Text(label)
                .font(.system(size: 9))
                .textCase(.uppercase)
                .kerning(0.5)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tint)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let unit {
                Text(unit)
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity)
        .help(resolvedHelp)
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Location cell (flag; hover reveals IP; click copies)

struct LocationCell: View {
    let countryISO: String?
    let publicIP: String?

    @State private var hovering = false
    @State private var copied = false

    var body: some View {
        VStack(spacing: 2) {
            Text("Location")
                .font(.system(size: 9))
                .textCase(.uppercase)
                .kerning(0.5)
                .foregroundStyle(.secondary)
            Text(Flag.emoji(forISOCode: countryISO) ?? "🌐")
                .font(.system(size: 15))
        }
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .onHover { hovering = $0 }
        .onTapGesture { copyIP() }
        .overlay(alignment: .top) {
            if hovering, let publicIP {
                Text(copied ? "Copied" : "\(publicIP) · click to copy")
                    .font(Theme.Font.compactMonospace)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.regularMaterial,
                                in: RoundedRectangle(cornerRadius: 6))
                    .fixedSize()
                    .offset(y: -26)
                    .transition(.opacity)
                    .allowsHitTesting(false)
            }
        }
        .help(publicIP == nil ? "Location unknown" : "Click to copy your public IP")
        .accessibilityLabel("Location" + (countryISO.map { ", \($0)" } ?? ", unknown"))
        .accessibilityAction(named: "Copy public IP") { copyIP() }
    }

    private func copyIP() {
        guard let publicIP else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(publicIP, forType: .string)
        copied = true
        Task { try? await Task.sleep(for: .seconds(1.5)); copied = false }
    }
}

// MARK: - Heartbeat strip

/// A thin live sparkline of fast-tier internet-side RTT. Its job is to
/// prove monitoring is alive, not to be read precisely — Live has the real
/// charts.
struct HeartbeatStrip: View {
    let samples: [MonitorSample]
    var flatlined = false

    private var points: [Double] {
        samples.suffix(60).compactMap { $0.internet.rttAvgMs }
    }

    var body: some View {
        Canvas { context, size in
            let values = flatlined ? [] : points
            guard values.count > 1 else {
                var line = Path()
                line.move(to: CGPoint(x: 0, y: size.height / 2))
                line.addLine(to: CGPoint(x: size.width, y: size.height / 2))
                context.stroke(line, with: .color(.secondary.opacity(0.4)),
                               lineWidth: 1)
                return
            }
            let maxV = max(values.max() ?? 1, 1)
            let minV = values.min() ?? 0
            let span = max(maxV - minV, 1)
            var path = Path()
            for (i, v) in values.enumerated() {
                let x = size.width * CGFloat(i) / CGFloat(values.count - 1)
                let y = size.height - size.height *
                    CGFloat((v - minV) / span) * 0.8 - size.height * 0.1
                if i == 0 { path.move(to: CGPoint(x: x, y: y)) }
                else { path.addLine(to: CGPoint(x: x, y: y)) }
            }
            context.stroke(path, with: .color(.green.opacity(0.7)),
                           lineWidth: 1)
        }
        .frame(height: 12)
        .background(.quaternary.opacity(Theme.cardOpacity),
                    in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - Event row

struct EventRow: View {
    @Environment(HopwatchCoordinator.self) private var coordinator
    let event: NetworkEvent

    private var tint: Color {
        EventStyle.tint(for: event.kind,
                        severity: event.ruleID.flatMap {
                            coordinator.rulesCatalog.catalog?[$0]?.severity
                        })
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: EventStyle.symbol(for: event.kind))
                .font(.system(size: 10))
                .foregroundStyle(tint)
                .frame(width: 18, height: 18)
                .background(tint.opacity(0.12), in: Circle())
            Text(event.summary)
                .font(.caption)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            // Not a plain `Text(RelativeTime.string(...))`: see
            // `RelativeTimeText`'s header for why a static leaf view like
            // this row freezes at whatever age it first rendered otherwise.
            RelativeTimeText(date: event.date)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .layoutPriority(1)
        }
    }
}

// MARK: - Activity row

/// One folded episode, for the Activity screen.
///
/// The sibling of `EventRow`, not a replacement: the dropdown's teaser
/// shows the last few *transitions* on a 360pt panel, where "it just
/// cleared" is the useful thing. A full-screen history is read differently
/// — the question there is how long and how often, which is what
/// `ActivityEntry` folds for and this renders.
struct ActivityRow: View {
    @Environment(HopwatchCoordinator.self) private var coordinator
    let entry: ActivityEntry

    private var severity: String? {
        entry.ruleID.flatMap { coordinator.rulesCatalog.catalog?[$0]?.severity }
    }

    private var tint: Color {
        EventStyle.tint(for: entry.kind, severity: severity)
    }

    private var tagText: String? {
        if entry.kind == "rule-cleared" { return "Resolved" }
        if entry.kind == "repair" { return "Action" }
        if entry.kind == "gap" { return "Sleep" }
        if let sev = severity {
            switch sev {
            case "warn", "warning": return "Warning"
            case "critical": return "Disruption"
            case "info": return "Notice"
            default: return nil
            }
        }
        if entry.kind == "vpn-disconnected" { return "Warning" }
        if entry.kind.hasPrefix("vpn-") || entry.kind.hasPrefix("wifi-") { return "Change" }
        return nil
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: EventStyle.symbol(for: entry.kind))
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .background(tint.opacity(0.12), in: Circle())

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.displaySummary)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(entry.displaySummary.contains(" → ") || entry.kind.hasSuffix("-changed") ? .middle : .tail)

                    if let tag = tagText {
                        Text(tag)
                            .font(.system(size: 9, weight: .semibold))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(tint.opacity(0.15), in: Capsule())
                            .foregroundStyle(tint)
                    }
                }

                if let detail = entry.detail {
                    Text(detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                AppTrafficEvidenceView(entry: entry)
            }

            if entry.notified {
                Image(systemName: "bell.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
                    .help("You were notified about this")
            }

            Spacer(minLength: 8)

            RelativeTimeText(date: entry.latest)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .layoutPriority(1)
        }
        .padding(.vertical, 3)
    }
}

// MARK: - Kind → presentation mapping (identity, not judgment)

enum EventStyle {
    static func symbol(for kind: String) -> String {
        switch kind {
        case "vpn-connected", "vpn-disconnected", "vpn-name-changed":
            return "lock.fill"
        case "public-ip-changed", "country-changed", "isp-changed":
            return "globe"
        case "wifi-network-changed", "wifi-roamed":
            return "wifi"
        case "interface-changed":
            return "cable.connector"
        case "rule-fired", "alert":
            return "exclamationmark.triangle.fill"
        case "rule-cleared":
            return "checkmark.circle.fill"
        case "repair":
            return "wrench.and.screwdriver.fill"
        case "monitor-started":
            return "play.circle.fill"
        case "gap":
            return "moon.fill"
        default:
            return "circle.fill"
        }
    }

    /// `severity` is the CLI's own word for the rule behind this event
    /// (`RulesCatalog`'s `severity`), or nil when the event has no rule or
    /// the catalog has not loaded.
    ///
    /// Keying colour on `kind` alone — which is all this did — painted
    /// every `rule-fired` critical-red, so a warn-level "Minor packet loss
    /// to router" was indistinguishable from a critical "No network
    /// connection at all", and a history of the former read as a history
    /// of outages. This is the same defect `VerifyMode`'s alert-attribution
    /// note records fixing for `AlertStageCard`; the timeline rows kept it.
    ///
    /// An unknown severity stays red on purpose. The catalog resolving late
    /// is the common case at launch, and quietly greying out a real fault
    /// until a fetch completes is the worse of the two errors.
    static func tint(for kind: String, severity: String? = nil) -> Color {
        switch kind {
        case "rule-fired", "alert":
            switch severity {
            case "warn", "warning": return .orange
            case "info": return .blue
            default: return .red
            }
        case "rule-cleared": return .green
        case "repair": return .blue
        case "vpn-disconnected": return .orange
        default: return .secondary
        }
    }
}

// MARK: - Redesign Menu Components (hopwatch-menu.mockup.html)

struct AppBrandMark: View {
    var size: CGFloat = 32

    var body: some View {
        if let appIcon = NSApp.applicationIconImage {
            Image(nsImage: appIcon)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else if let bundleIcon = Bundle.main.image(forResource: "AppIcon") {
            Image(nsImage: bundleIcon)
                .resizable()
                .scaledToFit()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: 6))
        } else {
            ZStack {
                RoundedRectangle(cornerRadius: 6)
                    .fill(Theme.ColorToken.blue)
                Image(systemName: "waveform.path.ecg")
                    .font(.system(size: size * 0.55, weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: size, height: size)
        }
    }
}

struct MenuHeaderView: View {
    let statusPillText: String
    let statusPillColor: Color
    let onOpenSettings: () -> Void

    var body: some View {
        HStack {
            HStack(spacing: 8) {
                AppBrandMark(size: 28)
                HStack(alignment: .firstTextBaseline, spacing: 5) {
                    Text("Hopwatch")
                        .font(.system(size: 17, weight: .bold))
                        .kerning(-0.5)
                        .foregroundStyle(Theme.ColorToken.ink)
                    Text("v\(AppVersion.display)")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.muted)
                }
            }

            Spacer()

            HStack(spacing: 8) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusPillColor)
                        .frame(width: 6, height: 6)
                    Text(statusPillText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.ink)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Theme.ColorToken.neutralWash, in: Capsule())

                Button(action: onOpenSettings) {
                    Image(systemName: "gearshape")
                        .font(.system(size: 15))
                        .foregroundStyle(Theme.ColorToken.muted)
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Settings")
                .accessibilityLabel("Open Settings")
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 14)
        .padding(.bottom, 11)
    }
}

struct MenuStatusHeroView: View {
    let iconName: String
    let iconTint: Color
    let iconBackground: Color
    let headline: String
    let subtitle: String
    var isChecking: Bool = false
    var backgroundActivityText: String? = nil
    var actionTitle: String? = nil
    var onAction: (() -> Void)? = nil
    var secondaryActionTitle: String? = nil
    var onSecondaryAction: (() -> Void)? = nil

    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: Theme.Radius.statusIcon)
                    .fill(iconBackground)
                    .frame(width: 30, height: 30)

                if isChecking {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: iconName)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(iconTint)
                }
            }
            .frame(width: 30, height: 30)

            VStack(alignment: .leading, spacing: 4) {
                Text(headline)
                    .font(.system(size: 18, weight: .semibold))
                    .kerning(-0.45)
                    .foregroundStyle(Theme.ColorToken.ink)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Text(subtitle)
                    .font(.system(size: 12))
                    .foregroundStyle(Theme.ColorToken.muted)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)

                if let backgroundActivityText {
                    HStack(spacing: 5) {
                        ProgressView()
                            .controlSize(.mini)
                        Text(backgroundActivityText)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(Theme.ColorToken.blue)
                    }
                    .padding(.top, 2)
                }

                if actionTitle != nil || secondaryActionTitle != nil {
                    HStack(spacing: 8) {
                        if let actionTitle, let onAction {
                            Button(actionTitle, action: onAction)
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                        }
                        if let secondaryActionTitle, let onSecondaryAction {
                            Button(secondaryActionTitle, action: onSecondaryAction)
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                        }
                    }
                    .padding(.top, 4)
                }
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 12)
        .overlay(alignment: .top) {
            Divider().foregroundStyle(Theme.ColorToken.line)
        }
    }
}

/// Unified, congruent top progress card rendered during new-network arrival
/// checks and user-initiated full / speed checks in the menu bar dropdown.
///
/// Centralizes the single spinner, plain-English active step, learned ETA (or
/// step count), determinate progress bar, and chronological milestone strip so
/// progress never leaks into unrelated cards below (like Ping Heartbeat).
struct MenuCheckProgressHeroView: View {
    let headline: String
    var eyebrow: String? = nil
    let snapshot: ScanProgressSummary.Snapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack(alignment: .center, spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: Theme.Radius.statusIcon)
                        .fill(Theme.ColorToken.blue.opacity(0.14))
                        .frame(width: 30, height: 30)
                    ProgressView()
                        .controlSize(.small)
                }
                .frame(width: 30, height: 30)

                VStack(alignment: .leading, spacing: 2) {
                    if let eyebrow, !eyebrow.isEmpty {
                        Text(eyebrow.uppercased())
                            .font(.system(size: 9, weight: .bold))
                            .kerning(0.6)
                            .foregroundStyle(Theme.ColorToken.blue)
                    }
                    Text(headline)
                        .font(.system(size: 16, weight: .semibold))
                        .kerning(-0.35)
                        .foregroundStyle(Theme.ColorToken.ink)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)
            }

            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(snapshot.activityText)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Theme.ColorToken.ink.opacity(0.85))
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 6)

                if let trailing = snapshot.trailingText {
                    Text(trailing)
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(Theme.ColorToken.muted)
                        .lineLimit(1)
                        .layoutPriority(1)
                }
            }

            if let fraction = snapshot.fraction {
                GeometryReader { geo in
                    let clamped = min(max(fraction, 0.04), 1.0)
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Theme.ColorToken.blue.opacity(0.15))
                        Capsule()
                            .fill(Theme.ColorToken.blue)
                            .frame(width: max(8, geo.size.width * CGFloat(clamped)))
                            .animation(.easeInOut(duration: 0.25), value: clamped)
                    }
                }
                .frame(height: 5)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
                    .tint(Theme.ColorToken.blue)
                    .controlSize(.mini)
            }

            if !snapshot.stages.isEmpty {
                HStack(spacing: 0) {
                    ForEach(Array(snapshot.stages.enumerated()), id: \.element.id) { idx, stage in
                        if idx > 0 {
                            Spacer(minLength: 4)
                        }
                        stageItem(stage)
                    }
                }
                .padding(.top, 1)
            }
        }
        .padding(12)
        .background(Theme.ColorToken.blueWash, in: RoundedRectangle(cornerRadius: Theme.Radius.routeCard))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.routeCard)
                .strokeBorder(Theme.ColorToken.blue.opacity(0.22), lineWidth: 1)
        )
    }

    private func stageItem(_ stage: ScanProgressSummary.Stage) -> some View {
        HStack(spacing: 4) {
            switch stage.state {
            case .done:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Theme.ColorToken.green)
            case .active:
                ZStack {
                    Circle()
                        .fill(Theme.ColorToken.blue.opacity(0.22))
                        .frame(width: 10, height: 10)
                    Circle()
                        .fill(Theme.ColorToken.blue)
                        .frame(width: 5.5, height: 5.5)
                }
            case .skipped:
                Image(systemName: "minus.circle")
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.ColorToken.quiet)
            case .pending:
                Image(systemName: "circle")
                    .font(.system(size: 9.5))
                    .foregroundStyle(Theme.ColorToken.quiet)
            }

            Text(stage.title)
                .font(.system(size: 10.5, weight: stage.state == .active ? .semibold : .medium))
                .foregroundStyle(
                    stage.state == .active ? Theme.ColorToken.blue
                    : (stage.state == .done ? Theme.ColorToken.ink.opacity(0.75) : Theme.ColorToken.quiet)
                )
                .lineLimit(1)
        }
        .help(stage.tooltip)
    }
}

struct ConnectionRouteView: View {
    let wifiReadingLabel: String
    let wifiReadingValue: String
    let wifiReadingTint: Color
    let macIcon: String
    let macStatusGood: Bool
    let macDetail: String

    let routerPingValue: String
    let routerPingTint: Color
    let routerStatusGood: Bool
    let routerDetail: String
    let routerWarn: Bool

    let internetPingValue: String
    let internetPingTint: Color
    let internetStatusGood: Bool
    let countryFlag: String?
    let countryName: String?
    let publicIP: String?
    let internetDetail: String
    let internetWarn: Bool

    let firstLinkLabel: String
    let secondLinkLabel: String

    var wifiWarning: Bool = false
    var isWifiLaggy: Bool = false
    var macStatusKnown: Bool = true
    var routerAdminURL: URL? = nil
    var routerAdminAvailable: Bool = false
    var jitterLabel: String = "Jitter"

    let jitterMs: Double?
    let jitterWarn: Bool
    let jitterDescription: String

    /// The newest sample says there is no link. The router and internet
    /// nodes render as unknown — grey, no badge, no flag — rather than as
    /// "fine" (a green check) or as "a fault in that hop" (an amber one):
    /// with no link, nothing about either hop has been learned. The Mac
    /// node renders as down. The caller supplies the placeholder text.
    var linkDown: Bool = false

    let vpnActive: Bool
    var vpnKnown: Bool = true
    var vpnUnknownText: String = "VPN checking…"
    let vpnName: String?
    let vpnFreshness: String

    let cadenceText: String

    // Unified 3-tier hop severities, inline Wi-Fi bottleneck pill, and click-to-inspect models (V1)
    var macSeverity: RouteWarningResolver.HopSeverity? = nil
    var routerSeverity: RouteWarningResolver.HopSeverity? = nil
    var internetSeverity: RouteWarningResolver.HopSeverity? = nil
    var wifiLegPill: RouteWarningResolver.HopLegPill? = nil
    var macInspector: HopInspectorModel? = nil
    var routerInspector: HopInspectorModel? = nil
    var internetInspector: HopInspectorModel? = nil

    private enum InspectedHop: Equatable { case mac, router, internet }
    @State private var inspectedHop: InspectedHop? = nil

    private var effectiveMacSeverity: RouteWarningResolver.HopSeverity {
        if let macSeverity { return macSeverity }
        if linkDown { return .down }
        if !macStatusKnown { return .unknown }
        return macStatusGood ? .healthy : .warning
    }

    private var effectiveRouterSeverity: RouteWarningResolver.HopSeverity {
        if let routerSeverity { return routerSeverity }
        if linkDown || (!routerStatusGood && !routerWarn) { return .unknown }
        return routerWarn ? .warning : .healthy
    }

    private var effectiveInternetSeverity: RouteWarningResolver.HopSeverity {
        if let internetSeverity { return internetSeverity }
        if linkDown || (!internetStatusGood && !internetWarn) { return .unknown }
        return internetWarn ? .warning : .healthy
    }

    private var firstConnectorColor: Color {
        if linkDown { return Theme.ColorToken.line }
        if effectiveMacSeverity == .critical || effectiveRouterSeverity == .critical || wifiLegPill?.severity == .critical {
            return Theme.ColorToken.red
        }
        if effectiveMacSeverity == .warning || effectiveRouterSeverity == .warning || isWifiLaggy || wifiLegPill != nil {
            return Theme.ColorToken.amber
        }
        return Theme.ColorToken.line
    }

    private var secondConnectorColor: Color {
        if linkDown { return Theme.ColorToken.line }
        if effectiveInternetSeverity == .critical {
            return Theme.ColorToken.red
        }
        if effectiveInternetSeverity == .warning || internetWarn {
            return Theme.ColorToken.amber
        }
        return Theme.ColorToken.line
    }

    var body: some View {
        VStack(spacing: 0) {
            // Meta header row
            HStack {
                Text("Your connection")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.ColorToken.muted)
                Spacer()
                Text(cadenceText)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.ColorToken.muted)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 6)

            // 3-Hop Route
            HStack(alignment: .top, spacing: 0) {
                // Hop 1: This Mac
                VStack(spacing: 4) {
                    VStack(spacing: 2) {
                        Text(wifiReadingLabel)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                        HStack(spacing: 4) {
                            if wifiWarning {
                                Image(systemName: "wifi.exclamationmark")
                                    .font(.system(size: 13, weight: .bold))
                                    .foregroundStyle(Theme.ColorToken.amber)
                            } else if wifiReadingLabel.contains("Wi-Fi") && wifiReadingValue != "—" {
                                Image(systemName: "wifi")
                                    .font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(wifiReadingTint)
                            }
                            Text(wifiReadingValue)
                                .font(.system(size: 16, weight: .bold))
                                .foregroundStyle(wifiReadingTint)
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                    }
                    .frame(height: 52)

                    inspectableHopNode(
                        target: .mac,
                        model: macInspector,
                        icon: macIcon,
                        severity: effectiveMacSeverity,
                        flag: nil
                    )

                    Text("This Mac")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.ink)
                        .padding(.top, 6)

                    Text(macDetail)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.ColorToken.muted)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity)

                // Hop 2: Router
                VStack(spacing: 4) {
                    VStack(spacing: 2) {
                        Text("Router ping")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                        pingReadingText(routerPingValue, tint: routerPingTint)
                    }
                    .frame(height: 52)

                    inspectableHopNode(
                        target: .router,
                        model: routerInspector,
                        icon: "network",
                        severity: effectiveRouterSeverity,
                        flag: nil
                    )

                    Text("Router")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.ink)
                        .padding(.top, 6)

                    if routerAdminAvailable, let routerAdminURL {
                        Button {
                            NSWorkspace.shared.open(routerAdminURL)
                        } label: {
                            HStack(spacing: 2) {
                                Text(routerDetail)
                                    .underline()
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 8))
                            }
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Color.accentColor)
                        }
                        .buttonStyle(.plain)
                        .help("Open router admin page (\(routerAdminURL.absoluteString))")
                    } else {
                        Text(routerDetail)
                            .font(.system(size: 10, weight: effectiveRouterSeverity.isFault ? .semibold : .regular))
                            .foregroundStyle(effectiveRouterSeverity.isFault ? effectiveRouterSeverity.tint : Theme.ColorToken.muted)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity)

                // Hop 3: Internet
                VStack(spacing: 4) {
                    VStack(spacing: 2) {
                        Text("Internet ping")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                        pingReadingText(internetPingValue, tint: internetPingTint)
                    }
                    .frame(height: 52)

                    let isUnknown = effectiveInternetSeverity == .unknown
                    inspectableHopNode(
                        target: .internet,
                        model: internetInspector,
                        icon: "globe",
                        severity: effectiveInternetSeverity,
                        flag: isUnknown ? nil : countryFlag
                    )

                    Text("Internet")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.ink)
                        .padding(.top, 6)

                    if effectiveInternetSeverity.isFault {
                        Text(internetDetail)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(effectiveInternetSeverity.tint)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        if let countryName, !countryName.isEmpty {
                            Text(countryName)
                                .font(.system(size: 8))
                                .foregroundStyle(Theme.ColorToken.muted)
                                .lineLimit(1)
                        }
                    } else if isUnknown {
                        Text(internetDetail)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                            .lineLimit(1)
                    } else {
                        if let countryName, !countryName.isEmpty {
                            Text(countryName)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(Theme.ColorToken.ink)
                                .lineLimit(1)
                            Text("Public IP country")
                                .font(.system(size: 8))
                                .foregroundStyle(Theme.ColorToken.muted)
                        } else {
                            Text(internetDetail)
                                .font(.system(size: 10))
                                .foregroundStyle(Theme.ColorToken.muted)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .background(alignment: .top) {
                // Connecting dashed lines and labels
                GeometryReader { geo in
                    let w = geo.size.width
                    let x1 = w * (1.0 / 6.0)
                    let x2 = w * (3.0 / 6.0)
                    let x3 = w * (5.0 / 6.0)
                    let lineY: CGFloat = 85

                    // Hop 1 -> Hop 2 line
                    Path { path in
                        path.move(to: CGPoint(x: x1 + 28, y: lineY))
                        path.addLine(to: CGPoint(x: x2 - 28, y: lineY))
                    }
                    .stroke(
                        firstConnectorColor,
                        style: StrokeStyle(lineWidth: 2, dash: [4, 4])
                    )

                    // Hop 2 -> Hop 3 line
                    Path { path in
                        path.move(to: CGPoint(x: x2 + 28, y: lineY))
                        path.addLine(to: CGPoint(x: x3 - 28, y: lineY))
                    }
                    .stroke(
                        secondConnectorColor,
                        style: StrokeStyle(lineWidth: 2, dash: [4, 4])
                    )

                    // First link label or inline Wi-Fi bottleneck pill
                    if let pill = wifiLegPill {
                        Text(pill.label)
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(pill.severity.tint)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(pill.severity.wash, in: Capsule())
                            .overlay(Capsule().strokeBorder(pill.severity.borderTint, lineWidth: 1))
                            .fixedSize()
                            .position(x: (x1 + x2) / 2.0, y: lineY + 15)
                    } else {
                        Text(firstLinkLabel)
                            .font(.system(size: 9, weight: .medium))
                            .foregroundStyle(isWifiLaggy ? Theme.ColorToken.amber : Theme.ColorToken.muted)
                            .position(x: (x1 + x2) / 2.0, y: lineY + 12)
                    }

                    // Second link label
                    Text(secondLinkLabel)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(effectiveInternetSeverity == .critical ? Theme.ColorToken.red : Theme.ColorToken.muted)
                        .position(x: (x2 + x3) / 2.0, y: lineY + 12)
                }
            }

            // Jitter line
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.system(size: 12))
                        .foregroundStyle(jitterWarn ? Theme.ColorToken.amber : Theme.ColorToken.muted)
                    Text(jitterLabel)
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.ColorToken.muted)
                    if let jitter = jitterMs {
                        Text(String(format: "%.0f ms", jitter))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(jitterWarn ? Theme.ColorToken.amber : Theme.ColorToken.ink)
                    } else {
                        Text("—")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.ColorToken.muted)
                    }
                }
                Spacer()
                Text(jitterDescription)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.ColorToken.muted)
            }
            .padding(.top, 11)
            .padding(.horizontal, 4)
            .overlay(alignment: .top) {
                Divider().foregroundStyle(Theme.ColorToken.line)
            }

            // VPN context line
            HStack {
                HStack(spacing: 6) {
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(vpnActive ? Theme.ColorToken.blue : Theme.ColorToken.muted)
                    if vpnActive {
                        Text("VPN on")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.ColorToken.blue)
                        if let name = vpnName, !name.isEmpty {
                            Text("· \(name)")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.ColorToken.muted)
                        }
                    } else {
                        Text(vpnKnown ? "VPN off" : vpnUnknownText)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Theme.ColorToken.muted)
                    }
                }
                Spacer()
                Text(vpnFreshness)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.ColorToken.muted)
            }
            .padding(.top, 9)
            .padding(.horizontal, 4)
            .overlay(alignment: .top) {
                Divider().foregroundStyle(Theme.ColorToken.line)
            }
        }
        .padding(12)
        .background(Theme.ColorToken.cardBackground, in: RoundedRectangle(cornerRadius: Theme.Radius.routeCard))
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Radius.routeCard)
                .strokeBorder(Theme.ColorToken.line, lineWidth: 1)
        )
    }

    private func pingReadingText(_ value: String, tint: Color) -> some View {
        Group {
            if value.hasSuffix(" ms"), let unitRange = value.range(of: " ms", options: .backwards) {
                HStack(alignment: .firstTextBaseline, spacing: 2) {
                    Text(value[..<unitRange.lowerBound])
                        .font(.system(size: 22, weight: .bold))
                        .kerning(-0.5)
                        .foregroundStyle(tint)
                    Text("ms")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.ColorToken.muted)
                }
            } else {
                Text(value)
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(tint)
            }
        }
        .lineLimit(1)
    }

    @ViewBuilder
    private func inspectableHopNode(
        target: InspectedHop,
        model: HopInspectorModel?,
        icon: String,
        severity: RouteWarningResolver.HopSeverity,
        flag: String?
    ) -> some View {
        let node = hopNode(icon: icon, severity: severity, flag: flag)
        if let model {
            Button {
                inspectedHop = (inspectedHop == target) ? nil : target
            } label: {
                node
            }
            .buttonStyle(.plain)
            .help("Click to inspect \(model.title) details")
            .accessibilityLabel("Inspect \(model.title)")
            .popover(
                isPresented: Binding(
                    get: { inspectedHop == target },
                    set: { if !$0 && inspectedHop == target { inspectedHop = nil } }
                ),
                arrowEdge: .bottom
            ) {
                HopInspectorPopover(model: model)
            }
        } else {
            node
        }
    }

    private func hopNode(icon: String, severity: RouteWarningResolver.HopSeverity, flag: String?) -> some View {
        ZStack {
            Circle()
                .fill(severity.wash)
                .frame(width: 56, height: 56)
                .shadow(color: Color.black.opacity(0.06), radius: 3, y: 1)
                .overlay(
                    Circle()
                        .strokeBorder(severity.borderTint, lineWidth: severity == .critical ? 1.5 : 1)
                )

            Image(systemName: icon)
                .font(.system(size: 24, weight: .medium))
                .foregroundStyle(severity.tint)

            // Status badge bottom-right. An unknown hop has no badge at all:
            // a green check says "verified fine" and an amber/red "!" says
            // "something is wrong here", and neither has been established.
            if severity != .unknown {
                Circle()
                    .fill(severity.tint)
                    .frame(width: 17, height: 17)
                    .overlay(
                        Circle().strokeBorder(Theme.ColorToken.cardBackground, lineWidth: 2)
                    )
                    .overlay(
                        Text(severity == .down ? "✕" : (severity == .healthy ? "✓" : "!"))
                            .font(.system(size: 10, weight: .black))
                            .foregroundStyle(.white)
                    )
                    .offset(x: 20, y: 20)
            }

            // Country flag badge top-right
            if let flag {
                Text(flag)
                    .font(.system(size: 14))
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                    .background(
                        RoundedRectangle(cornerRadius: 5)
                            .fill(Theme.ColorToken.nodeBackground)
                            .shadow(color: Color.black.opacity(0.1), radius: 2, y: 1)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 5)
                            .strokeBorder(Theme.ColorToken.line, lineWidth: 1)
                    )
                    .offset(x: 21, y: -20)
            }
        }
        .frame(width: 56, height: 56)
    }
}

struct ExperienceGridView: View {
    let calls: ExperienceStatus
    let gaming: ExperienceStatus
    let streaming: ExperienceStatus
    var browsing: ExperienceStatus? = nil

    struct ExperienceStatus {
        let label: String
        let tint: Color
        var metric: String? = nil
        var helpText: String? = nil

        init(label: String, tint: Color, metric: String? = nil, helpText: String? = nil) {
            self.label = label
            self.tint = tint
            self.metric = metric
            self.helpText = helpText
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("What this feels like")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(Theme.ColorToken.ink)

            let dividerPadding: CGFloat = browsing != nil ? 6 : 8

            HStack(alignment: .top, spacing: 0) {
                item(title: "Calls", icon: "video", status: calls)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Divider()
                    .frame(height: 32)
                    .padding(.horizontal, dividerPadding)

                item(title: "Gaming", icon: "gamecontroller", status: gaming)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Divider()
                    .frame(height: 32)
                    .padding(.horizontal, dividerPadding)

                item(title: "Streaming", icon: "play.rectangle", status: streaming)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if let browsing {
                    Divider()
                        .frame(height: 32)
                        .padding(.horizontal, dividerPadding)

                    item(title: "Browsing", icon: "globe", status: browsing)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func item(title: String, icon: String, status: ExperienceStatus) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.ColorToken.muted)
                Text(title)
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.ColorToken.muted)
            }

            Text(status.label)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(status.tint)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)

            if let metric = status.metric {
                Text(metric)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(Theme.ColorToken.muted)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
        }
        .help(status.helpText ?? "\(title): \(status.label)")
    }
}

struct MenuSpeedView: View {
    let downMbps: String
    let upMbps: String
    let meta: String
    var isScanning: Bool = false
    var isSpeedTesting: Bool = false
    var isDisabled: Bool = false
    var speedProgress: ScanProgress.Speed? = nil
    var onRunSpeedTest: (() -> Void)? = nil
    var onCancelSpeedTest: (() -> Void)? = nil

    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .center) {
            if isSpeedTesting {
                HStack(spacing: 16) {
                    let liveDown = speedProgress?.downloadMbps
                        .map { $0 >= 10 ? String(format: "%.0f", $0) : String(format: "%.1f", $0) }
                        ?? (speedProgress?.direction == .download ? speedProgress?.mbps.map { $0 >= 10 ? String(format: "%.0f", $0) : String(format: "%.1f", $0) } : nil)
                        ?? "—"
                    let liveUp = speedProgress?.uploadMbps
                        .map { $0 >= 10 ? String(format: "%.0f", $0) : String(format: "%.1f", $0) }
                        ?? (speedProgress?.direction == .upload ? speedProgress?.mbps.map { $0 >= 10 ? String(format: "%.0f", $0) : String(format: "%.1f", $0) } : nil)
                        ?? "—"
                    let downActive = speedProgress?.direction == .download
                    let upActive = speedProgress?.direction == .upload

                    HStack(spacing: 3) {
                        Text("↓ \(liveDown)")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(downActive ? Theme.ColorToken.blue : Theme.ColorToken.ink)
                        Text("Mbps")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                    }
                    HStack(spacing: 3) {
                        Text("↑ \(liveUp)")
                            .font(.system(size: 13, weight: .semibold).monospacedDigit())
                            .foregroundStyle(upActive ? Theme.ColorToken.blue : Theme.ColorToken.ink)
                        Text("Mbps")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                    }
                }

                Spacer()

                Text(speedProgress?.direction == .download ? "Measuring download…"
                     : (speedProgress?.direction == .upload ? "Measuring upload…" : "Measuring speed…"))
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(Theme.ColorToken.blue)
            } else {
                HStack(spacing: 16) {
                    HStack(spacing: 3) {
                        Text("↓ \(downMbps)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.ColorToken.ink)
                        Text("Mbps")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                    }
                    HStack(spacing: 3) {
                        Text("↑ \(upMbps)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.ColorToken.ink)
                        Text("Mbps")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                    }
                }

                Spacer()

                HStack(spacing: 8) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text("Last speed test")
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                        Text(meta)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(Theme.ColorToken.ink)
                            .lineLimit(1)
                    }

                    if let onRunSpeedTest {
                        Button {
                            onRunSpeedTest()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "gauge.with.needle")
                                    .font(.system(size: 9, weight: .semibold))
                                Text("Test")
                                    .font(.system(size: 10, weight: .semibold))
                            }
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(isHovering ? Theme.ColorToken.blueWash : Theme.ColorToken.nodeBackground)
                            .foregroundStyle(isHovering ? Theme.ColorToken.blue : Theme.ColorToken.ink)
                            .clipShape(RoundedRectangle(cornerRadius: 5))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5)
                                    .strokeBorder(isHovering ? Theme.ColorToken.blue.opacity(0.4) : Theme.ColorToken.line, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                        .disabled(isScanning || isDisabled)
                        .opacity((isScanning || isDisabled) ? 0.5 : 1.0)
                        .onHover { isHovering = $0 }
                        .help(isDisabled ? "Connect and sign in to run a speed test" : "Run focused download & upload speed test")
                    }
                }
            }
        }
        .padding(.vertical, 10)
        .overlay(alignment: .top) {
            Divider().foregroundStyle(Theme.ColorToken.line)
        }
        .overlay(alignment: .bottom) {
            Divider().foregroundStyle(Theme.ColorToken.line)
        }
    }
}

struct MenuActivitySnippetView: View {
    @Environment(HopwatchCoordinator.self) private var coordinator
    let event: ActivityEntry?
    let onOpenActivity: () -> Void

    private func severity(for entry: ActivityEntry) -> String? {
        entry.ruleID.flatMap { coordinator.rulesCatalog.catalog?[$0]?.severity }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Recent activity")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.ColorToken.ink)
                Spacer()
                Button("View all") {
                    onOpenActivity()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(Theme.ColorToken.blue)
            }

            if let event {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(EventStyle.tint(for: event.kind, severity: severity(for: event)))
                            .frame(width: 7, height: 7)
                        Text(event.displaySummary)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Theme.ColorToken.ink)
                            .lineLimit(1)
                        Spacer()
                        RelativeTimeText(date: event.latest)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                    }
                    if let detail = event.detail {
                        Text(detail)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                            .padding(.leading, 15)
                    }
                    AppTrafficEvidenceView(entry: event, limit: 2)
                        .padding(.leading, 15)
                }
            } else {
                Text("No recorded activity on this network")
                    .font(.system(size: 11))
                    .foregroundStyle(Theme.ColorToken.muted)
                    .padding(.vertical, 2)
            }
        }
        .padding(.vertical, 4)
    }
}

struct MenuActionsView: View {
    let isScanning: Bool
    var isLinkDown: Bool = false
    let onOpenDashboard: () -> Void
    let onRunFullCheck: () -> Void
    let onCancelScan: () -> Void

    var body: some View {
        HStack(spacing: 9) {
            Button(action: onOpenDashboard) {
                HStack(spacing: 7) {
                    Image(systemName: "rectangle.on.rectangle")
                        .font(.system(size: 13, weight: .semibold))
                    Text("Open dashboard")
                        .font(.system(size: 12, weight: .semibold))
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(Theme.ColorToken.blue, in: RoundedRectangle(cornerRadius: 8))
                .foregroundStyle(.white)
            }
            .buttonStyle(.plain)

            if isScanning {
                Button(action: onCancelScan) {
                    HStack(spacing: 6) {
                        Image(systemName: "xmark.circle")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(Theme.ColorToken.muted)
                        Text("Cancel check")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(Theme.ColorToken.ink)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Theme.ColorToken.nodeBackground)
                            .shadow(color: Color.black.opacity(0.04), radius: 2, y: 1)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Theme.ColorToken.line, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            } else {
                Button(action: onRunFullCheck) {
                    HStack(spacing: 7) {
                        Image(systemName: "stethoscope")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Theme.ColorToken.muted)
                        Text("Run full check")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(isLinkDown ? Theme.ColorToken.muted : Theme.ColorToken.ink)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 9)
                    .background(
                        RoundedRectangle(cornerRadius: 8)
                            .fill(Theme.ColorToken.nodeBackground)
                            .shadow(color: Color.black.opacity(0.04), radius: 2, y: 1)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Theme.ColorToken.line, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(isLinkDown)
                .opacity(isLinkDown ? 0.55 : 1.0)
                .help(isLinkDown ? "Connect to a network to run a full check" : "Run a full diagnostic check")
            }
        }
    }
}

struct MenuFooterView: View {
    let networkName: String?
    var linkDown: Bool = false
    let isWiFi: Bool
    let monitoringEnabled: Bool
    let onToggleMonitoring: () -> Void
    let onCopyReport: () -> Void
    let onCopySupport: () -> Void
    let onSaveMarkdown: () -> Void
    let onSaveJSON: () -> Void
    let onQuit: () -> Void
    var canShare: Bool = true

    var body: some View {
        HStack(spacing: 8) {
            HStack(spacing: 5) {
                Image(systemName: isWiFi ? "wifi" : "cable.connector")
                    .font(.system(size: 11))
                Text(networkName ?? (linkDown ? "Disconnected" : (isWiFi ? "Wi-Fi network" : "Ethernet")))
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Theme.ColorToken.muted)

            Spacer()

            HStack(spacing: 10) {
                Button(action: onToggleMonitoring) {
                    HStack(spacing: 4) {
                        Image(systemName: monitoringEnabled ? "pause.fill" : "play.fill")
                            .font(.system(size: 9))
                        Text(monitoringEnabled ? "Pause" : "Resume")
                            .font(.system(size: 10))
                    }
                    .foregroundStyle(Theme.ColorToken.muted)
                }
                .buttonStyle(.plain)

                Menu {
                    Button("Copy Redacted Report", action: onCopyReport).disabled(!canShare)
                    Button("Copy for Support", action: onCopySupport)
                    Divider()
                    Button("Save as Markdown (.md)…", action: onSaveMarkdown).disabled(!canShare)
                    Button("Save Redacted JSON (.json)…", action: onSaveJSON).disabled(!canShare)
                } label: {
                    Image(systemName: "square.and.arrow.up")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.ColorToken.muted)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                Button("Quit", action: onQuit)
                    .buttonStyle(.plain)
                    .font(.system(size: 10))
                    .foregroundStyle(Theme.ColorToken.muted)
            }
        }
        .padding(.horizontal, 17)
        .padding(.vertical, 10)
        .background(Theme.ColorToken.footerBackground)
        .overlay(alignment: .top) {
            Divider().foregroundStyle(Theme.ColorToken.line)
        }
    }
}

// MARK: - Guided Post-Action Recovery Banner

struct RecoveryVerificationBanner: View {
    let verification: RecoveryVerification
    let onRetry: () -> Void
    let onDismiss: () -> Void

    private var tint: Color {
        switch verification.phase {
        case .probing:   return Theme.ColorToken.blue
        case .recovered: return Theme.ColorToken.green
        case .timedOut:  return Theme.ColorToken.amber
        }
    }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            switch verification.phase {
            case .probing:
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.75)
                    .frame(width: 16, height: 16)
            case .recovered:
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Theme.ColorToken.green)
            case .timedOut:
                Image(systemName: "clock.badge.exclamationmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.ColorToken.amber)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(verification.title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(Theme.ColorToken.ink)
                if let detail = verification.detail {
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundStyle(Theme.ColorToken.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Spacer(minLength: 4)

            if case .timedOut = verification.phase {
                Button(verification.kind == .captivePortal ? "Open Page" : "Retry", action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }

            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.ColorToken.muted)
                    .frame(width: 18, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(verification.isProbing ? "Stop checking" : "Dismiss")
            .accessibilityLabel(verification.isProbing ? "Stop checking recovery" : "Dismiss recovery notice")
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(tint.opacity(0.09), in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(tint.opacity(0.28), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Click-to-Inspect Hop Popover (V1)

struct HopInspectorModel: Equatable, Sendable {
    struct Row: Equatable, Sendable, Identifiable {
        let label: String
        let value: String
        var isWarning: Bool = false
        var isCritical: Bool = false

        var id: String { "\(label)-\(value)" }
    }

    let title: String
    let subtitle: String?
    let icon: String
    let severity: RouteWarningResolver.HopSeverity
    let rows: [Row]
    var actionTitle: String? = nil
    var actionURL: URL? = nil
}

struct HopInspectorPopover: View {
    let model: HopInspectorModel

    private var statusBadgeText: String {
        switch model.severity {
        case .healthy:  return "Healthy"
        case .warning:  return "Degraded"
        case .critical: return "Critical"
        case .down:     return "Offline"
        case .unknown:  return "Checking"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: model.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(model.severity.tint)
                    .frame(width: 24, height: 24)
                    .background(model.severity.wash, in: RoundedRectangle(cornerRadius: 6))
                VStack(alignment: .leading, spacing: 1) {
                    Text(model.title)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.ink)
                    if let subtitle = model.subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 10))
                            .foregroundStyle(Theme.ColorToken.muted)
                    }
                }
                Spacer(minLength: 8)
                Text(statusBadgeText)
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(model.severity.tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2.5)
                    .background(model.severity.wash, in: Capsule())
            }

            Divider().foregroundStyle(Theme.ColorToken.line)

            VStack(alignment: .leading, spacing: 6) {
                ForEach(model.rows) { row in
                    HStack(alignment: .firstTextBaseline, spacing: 8) {
                        Text(row.label)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.ColorToken.muted)
                        Spacer(minLength: 8)
                        Text(row.value)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(
                                row.isCritical ? Theme.ColorToken.red
                                    : (row.isWarning ? Theme.ColorToken.amber : Theme.ColorToken.ink)
                            )
                            .multilineTextAlignment(.trailing)
                    }
                }
            }

            if let actionTitle = model.actionTitle, let actionURL = model.actionURL {
                Divider().foregroundStyle(Theme.ColorToken.line)
                Button {
                    NSWorkspace.shared.open(actionURL)
                } label: {
                    HStack(spacing: 4) {
                        Text(actionTitle)
                        Image(systemName: "arrow.up.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(Theme.ColorToken.blue)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(14)
        .frame(width: 248)
        .background(Theme.ColorToken.cardBackground)
    }
}
