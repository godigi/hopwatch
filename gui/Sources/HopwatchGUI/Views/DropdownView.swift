import SwiftUI
import AppKit
import CoreWLAN
import UniformTypeIdentifiers

/// Layer two of four: the dropdown status menu (redesigned per docs/design/hopwatch-menu.mockup.html).
///
/// Complete information in a cohesive, compact visual hierarchy:
/// 1. Header: Brand mark, title, status pill ("Watching" / "Degraded" / "Paused"), settings gear.
/// 2. Update banner: Conditional non-intrusive update bar when an update is available or downloading.
/// 3. Status hero: Bold headline and everyday consequence ("Connection is unstable", "All good — watching").
/// 4. Connection route: The 3-hop route (This Mac → Router → Internet with country flag and dual packet loss readings).
/// 5. Experience grid: 3-column "What this feels like" summary (Calls, Gaming, Streaming).
/// 6. Speed summary: Download & upload metrics with age and before-VPN context.
/// 7. Recent activity: Teaser of the most recent network incident with "View all" link to Activity.
/// 8. Primary actions: "Open dashboard" and "Run full check".
/// 9. Footer: SSID/interface name, Pause/Resume monitoring, Share diagnostics menu, Quit.
struct DropdownView: View {
    @Environment(HopwatchCoordinator.self) private var coordinator
    @Environment(AppSettings.self) private var appSettings
    @Environment(\.openWindow) private var openWindow

    @State private var coreWLANRSSI: Int?
    @State private var didShare = false
    @State private var shareFeedback: String?

    var body: some View {
        VStack(spacing: 0) {
            headerSection

            updateBanner

            if let feedback = shareFeedback {
                HStack(spacing: 6) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Theme.ColorToken.green)
                        .font(.system(size: 11))
                    Text(feedback)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.ink)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Theme.ColorToken.nodeBackground)
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(Theme.ColorToken.line, lineWidth: 1))
                .shadow(color: Color.black.opacity(0.08), radius: 3, y: 1)
                .padding(.vertical, 4)
            }

            VStack(spacing: 12) {
                locationReminderBanner

                statusHeroSection

                if let verification = coordinator.recoveryVerification {
                    RecoveryVerificationBanner(
                        verification: verification,
                        onRetry: { coordinator.retryRecoveryVerification() },
                        onDismiss: { coordinator.dismissRecoveryVerification() }
                    )
                }

                connectionRouteSection

                heartbeatSection

                experienceSection

                speedSection

                activitySection

                actionsSection
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 15)

            footerSection
        }
        .frame(width: 420)
        .fixedSize(horizontal: false, vertical: true)
        .background(Theme.ColorToken.dropdownBackground)
        .background(DropdownWindowAnchor())
        .contextMenu {
            Button("Run Speed Test") {
                coordinator.runSpeedTest(reason: "dropdown context menu")
            }
            .disabled(coordinator.isScanning)

            Divider()

            Button("Copy Redacted Report") { copyShareableReport() }.disabled(!coordinator.supportsShare)
            Button("Copy for Support") { copySupportSummary() }
            Divider()
            Button("Save as Markdown (.md)…") { saveMarkdownReport() }.disabled(!coordinator.supportsShare)
            Button("Save Redacted JSON (.json)…") { saveJSONReport() }.disabled(!coordinator.supportsShare)
        }
        .task {
            coordinator.refreshLocationState()
            if coordinator.history.document.runs.isEmpty {
                await coordinator.history.load()
            }
        }
        .task(id: coordinator.liveSample?.seq) {
            refreshCoreWLANRSSIIfNeeded()
        }
        .onAppear {
            coordinator.refreshLocationState()
            if appSettings.monitoringEnabled && !coordinator.heartbeat.isRunning && !coordinator.heartbeat.isPaused {
                coordinator.heartbeat.start()
            }
        }
    }

    // MARK: - 1. Header

    private var headerSection: some View {
        MenuHeaderView(
            statusPillText: statusPillText,
            statusPillColor: statusPillColor,
            onOpenSettings: {
                coordinator.requestedDestination = .settings
                openWindow(id: WindowID.dashboard)
                NSApp.activate(ignoringOtherApps: true)
            }
        )
    }

    private var statusPill: StageResolver.StatusPill {
        StageResolver.statusPill(for: stage)
    }

    private var statusPillText: String { statusPill.text }

    private var statusPillColor: Color { statusPill.tone.color }

    // MARK: - 2. Update Banner

    @ViewBuilder
    private var locationReminderBanner: some View {
        if coordinator.linkIsWiFi && !coordinator.locationPermissions.isAuthorized && !appSettings.locationBannerDismissed {
            HStack(spacing: 8) {
                Image(systemName: "location.slash.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                Text("Enable Location Services for Wi-Fi names & radio details.")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(Theme.ColorToken.ink)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(coordinator.locationPermissions.isDeniedOrRestricted ? "Settings" : "Enable") {
                    if coordinator.locationPermissions.isDeniedOrRestricted {
                        coordinator.locationPermissions.openSystemSettings()
                    } else {
                        coordinator.locationPermissions.requestOrOpenSettings()
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                Button {
                    appSettings.locationBannerDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.muted)
                }
                .buttonStyle(.plain)
                .help("Dismiss")
                .accessibilityLabel("Dismiss location reminder")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.orange.opacity(0.25), lineWidth: 1)
            )
        }
    }

    @ViewBuilder
    private var updateBanner: some View {
        let checker = coordinator.updateChecker
        if checker.hasUpdate || checker.isDownloading {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Image(systemName: checker.isPreloaded ? "checkmark.circle.fill" : "arrow.up.circle.fill")
                        .foregroundStyle(checker.isPreloaded ? .green : .orange)
                        .font(.system(size: 13))
                    Text(checker.isDownloading ? checker.statusMessage : (checker.isPreloaded ? "Update ready: v\(checker.availableRelease?.cleanVersion ?? "")" : "Update available: v\(checker.availableRelease?.cleanVersion ?? "")"))
                        .font(.system(size: 11, weight: .semibold))
                    Spacer()
                    if !checker.isDownloading {
                        Button {
                            coordinator.showSoftwareUpdate()
                        } label: {
                            Text("Review…")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button {
                            checker.downloadAndInstallUpdate()
                        } label: {
                            Text(checker.isPreloaded ? "Restart" : "Update")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(checker.isPreloaded ? .green : .orange)
                        .controlSize(.small)
                    }
                }

                if checker.isDownloading {
                    VStack(alignment: .leading, spacing: 3) {
                        ProgressView(value: checker.downloadProgress)
                            .progressViewStyle(.linear)
                        HStack {
                            Text(checker.statusMessage)
                                .font(.system(size: 8))
                                .foregroundStyle(.secondary)
                            Spacer()
                            Text("\(Int(checker.downloadProgress * 100))%")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
                } else if let notes = checker.availableRelease?.shortReleaseNotes {
                    Button {
                        coordinator.showSoftwareUpdate()
                    } label: {
                        HStack(spacing: 4) {
                            Text(notes)
                                .font(.system(size: 9))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text("Details ›")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Theme.ColorToken.blue)
                        }
                    }
                    .buttonStyle(.plain)
                }

                if let err = checker.errorMessage {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                            .font(.system(size: 10))
                        Text(err)
                            .font(.system(size: 9))
                            .foregroundStyle(.red)
                        Spacer()
                        Button("Download Page") {
                            checker.openReleasePage()
                        }
                        .buttonStyle(.plain)
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.orange)
                    }
                }
            }
            .padding(Theme.Spacing.sm)
            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: Theme.Radius.card))
            .overlay(
                RoundedRectangle(cornerRadius: Theme.Radius.card)
                    .strokeBorder(Color.orange.opacity(0.3), lineWidth: 1)
            )
            .padding(.horizontal, 20)
            .padding(.bottom, 6)
        }
    }

    // MARK: - 3. Status Hero Section

    private var stage: StageResolver.Stage {
        coordinator.currentStage(monitoringEnabled: appSettings.monitoringEnabled)
    }

    private var backgroundInvestigatingNote: String? {
        guard coordinator.isBackgroundInvestigating else { return nil }
        if let step = coordinator.activeScanProgressSubtitle {
            return "Investigating issue: \(step)"
        }
        return "Investigating issue in background…"
    }

    @ViewBuilder
    private var statusHeroSection: some View {
        switch stage {
        case .healthy:
            MenuStatusHeroView(
                iconName: "checkmark.circle.fill",
                iconTint: Theme.ColorToken.green,
                iconBackground: Theme.ColorToken.greenWash,
                headline: "All good — watching",
                subtitle: quietLine,
                backgroundActivityText: backgroundInvestigatingNote
            )
        case .degraded(let deg):
            MenuStatusHeroView(
                iconName: deg.isCritical ? "exclamationmark.triangle.fill" : "exclamationmark.triangle",
                iconTint: deg.isCritical ? .red : Theme.ColorToken.amber,
                iconBackground: deg.isCritical ? Color.red.opacity(0.12) : Theme.ColorToken.amberWash,
                headline: deg.headline,
                subtitle: deg.subtitle,
                backgroundActivityText: backgroundInvestigatingNote
            )
        case .resolved(let res):
            MenuStatusHeroView(
                iconName: res.icon,
                iconTint: Theme.ColorToken.green,
                iconBackground: Theme.ColorToken.greenWash,
                headline: res.title,
                subtitle: res.message,
                backgroundActivityText: backgroundInvestigatingNote
            )
        case .noLink:
            let offline = coordinator.liveSample?.link.offline ?? coordinator.monitor.latest?.link.offline
            let rules = coordinator.monitor.latest?.status.rules ?? []
            let isPortal = rules.contains("CP-1")
                || (coordinator.currentNetworkRequiresPortal && (offline?.reason == "no-route" || rules.contains("N1c")))
                || coordinator.isSystemCaptiveActive()

            let headline: String = {
                if isPortal {
                    return coordinator.wifiDisplayName.map { "Sign in to \($0)" } ?? "Sign in to Wi-Fi network"
                } else if rules.contains("N1c") {
                    return coordinator.rulesCatalog.catalog?["N1c"]?.title ?? "No route to internet"
                } else if rules.contains("DH-3") {
                    return coordinator.rulesCatalog.catalog?["DH-3"]?.title ?? NoLinkCopy.headline
                } else if rules.contains("WJ-1") {
                    return coordinator.rulesCatalog.catalog?["WJ-1"]?.title ?? NoLinkCopy.headline
                } else if rules.contains("WF-1") {
                    return coordinator.rulesCatalog.catalog?["WF-1"]?.title ?? NoLinkCopy.headline
                } else {
                    return NoLinkCopy.headline
                }
            }()

            let subtitle: String = {
                if isPortal {
                    var text = "This network requires you to sign in before you can access the internet."
                    if coordinator.hasCustomDNS {
                        text += "\nCustom DNS is configured; if the portal doesn't open, your custom DNS may be blocking it."
                    }
                    return text
                }
                if rules.contains("N1c") {
                    var text = coordinator.rulesCatalog.catalog?["N1c"]?.blurb
                        ?? "Your Mac is associated with this network, but has no route to the internet."
                    if coordinator.hasCustomDNS {
                        text += "\nCustom DNS is configured; if this network has a captive portal, custom DNS may prevent the sign-in page from opening."
                    }
                    return text
                }
                var subtitleParts: [String] = []
                if let line = offline?.statusLine {
                    subtitleParts.append(line)
                }

                // The CLI's own sentence about what preceded the drop, or
                // nothing: it also decides when a more specific rule
                // (DH-3) makes that sentence the wrong one to show.
                if let summary = offline?.precursorSummary, !summary.isEmpty {
                    subtitleParts.append(summary)
                } else {
                    subtitleParts.append(coordinator.headline)
                }

                return subtitleParts.joined(separator: "\n")
            }()
            // The CLI decides which finding offers the repair (the catalog's
            // per-rule `repairs`); the card draws the button for whichever
            // firing rule that names, and only once the catalog has loaded.
            let reconnectRule = coordinator.reconnectRule(amongFiring: rules)
            let canReconnect = reconnectRule != nil
            let actionTitle: String = {
                if isPortal {
                    return "Open Sign-In Page"
                } else if canReconnect {
                    return coordinator.isRepairing ? "Reconnecting…" : "Reconnect Wi-Fi"
                } else {
                    return "Open Wi-Fi Settings"
                }
            }()
            let secTitle: String? = (isPortal || canReconnect) ? "Open Wi-Fi Settings" : nil

            MenuStatusHeroView(
                iconName: isPortal ? "lock.shield" : NoLinkCopy.icon,
                iconTint: isPortal ? Theme.ColorToken.amber : .red,
                iconBackground: isPortal ? Theme.ColorToken.amberWash : Color.red.opacity(0.12),
                headline: headline,
                subtitle: subtitle,
                actionTitle: actionTitle,
                onAction: {
                    if isPortal {
                        coordinator.openPortalPage()
                    } else if let reconnectRule {
                        coordinator.reconnectWiFi(ruleID: reconnectRule)
                    } else if let url = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension") ?? URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                },
                secondaryActionTitle: secTitle,
                onSecondaryAction: {
                    if let url = URL(string: "x-apple.systempreferences:com.apple.wifi-settings-extension") ?? URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                        NSWorkspace.shared.open(url)
                    }
                }
            )
        case .watching(let sev):
            let isCritical = sev == .critical
            if isCaptivePortalActive {
                let portalSubtitle: String = {
                    var text = "This network requires you to sign in before you can access the internet."
                    if coordinator.hasCustomDNS {
                        text += "\nCustom DNS is configured; if the portal doesn't open, your custom DNS may be blocking it."
                    }
                    return text
                }()
                MenuStatusHeroView(
                    iconName: "lock.shield",
                    iconTint: Theme.ColorToken.amber,
                    iconBackground: Theme.ColorToken.amberWash,
                    headline: coordinator.wifiDisplayName.map { "Sign in to \($0)" } ?? "Sign in to Wi-Fi network",
                    subtitle: portalSubtitle,
                    backgroundActivityText: backgroundInvestigatingNote,
                    actionTitle: "Open Sign-In Page",
                    onAction: { coordinator.openPortalPage() }
                )
            } else {
                MenuStatusHeroView(
                    iconName: isCritical ? "exclamationmark.triangle.fill" : "exclamationmark.triangle",
                    iconTint: isCritical ? .red : Theme.ColorToken.amber,
                    iconBackground: isCritical ? Color.red.opacity(0.12) : Theme.ColorToken.amberWash,
                    headline: isCritical ? "Connection is unstable" : "Connection needs attention",
                    subtitle: coordinator.headline.isEmpty
                        ? (isCritical ? "Confirming before notifying you…" : "Will alert if this keeps up.")
                        : coordinator.headline,
                    backgroundActivityText: backgroundInvestigatingNote
                )
            }
        case .alerted(let alert):
            let isCritical = alert.severityRank >= 3
            let isCaptive = isCaptivePortalAlert(alert)
            let isRouter = isRouterAlert(alert)

            let alertSubtitle: String = {
                if isCaptive {
                    var text = "This network requires you to sign in before you can access the internet."
                    if coordinator.hasCustomDNS {
                        text += "\nCustom DNS is configured; if the portal doesn't open, your custom DNS may be blocking it."
                    }
                    return text
                }
                let text = alert.body.isEmpty ? "Network problem detected" : alert.body
                return text
            }()

            MenuStatusHeroView(
                iconName: isCaptive ? "lock.shield" : (isCritical ? "exclamationmark.triangle.fill" : "exclamationmark.triangle"),
                iconTint: isCaptive ? Theme.ColorToken.amber : (isCritical ? .red : Theme.ColorToken.amber),
                iconBackground: isCaptive ? Theme.ColorToken.amberWash : (isCritical ? Color.red.opacity(0.12) : Theme.ColorToken.amberWash),
                headline: isCaptive ? (coordinator.wifiDisplayName.map { "Sign in to \($0)" } ?? "Sign in to Wi-Fi network") : alert.title,
                subtitle: alertSubtitle,
                backgroundActivityText: backgroundInvestigatingNote,
                actionTitle: isCaptive ? "Open Sign-In Page" : (isRouter && routerAdminURL != nil ? "Open Router Admin Page" : nil),
                onAction: isCaptive ? {
                    coordinator.openPortalPage()
                } : (isRouter && routerAdminURL != nil ? {
                    if let url = routerAdminURL {
                        NSWorkspace.shared.open(url)
                    }
                } : nil)
            )
        case .notReporting:
            MenuStatusHeroView(
                iconName: "exclamationmark.triangle",
                iconTint: Theme.ColorToken.amber,
                iconBackground: Theme.ColorToken.amberWash,
                headline: StaleSampleCopy.headline,
                subtitle: StaleSampleCopy.subtitle,
                actionTitle: "Restart Monitor",
                onAction: { coordinator.monitor.restart() }
            )
        case .checking:
            let hasLiveReading = coordinator.liveSample != nil
            let isNewNetworkSettling = hasLiveReading
                && coordinator.isSettling
                && coordinator.arrivalState == .unchecked
                && Defaults.scanOnNewNetwork
            let checkingHeadline: String = {
                if isNewNetworkSettling {
                    return coordinator.wifiDisplayName.map { "Connected to \($0)" } ?? "Connected to new network"
                }
                if hasLiveReading && coordinator.isSettling {
                    return "Stabilizing connection…"
                }
                return "Checking connection…"
            }()
            let checkingSubtitle: String = {
                if isNewNetworkSettling {
                    return "Stabilizing connection before running initial check…"
                }
                if hasLiveReading && coordinator.isSettling {
                    return coordinator.wifiDisplayName.map { "Confirming steady readings on \($0)" }
                        ?? "Confirming steady router and internet readings"
                }
                return "Waiting for a live router and internet reading"
            }()
            MenuStatusHeroView(
                iconName: "circle.dashed",
                iconTint: Theme.ColorToken.blue,
                iconBackground: Theme.ColorToken.blueWash,
                headline: checkingHeadline,
                subtitle: checkingSubtitle,
                isChecking: true
            )
        case .testing:
            MenuCheckProgressHeroView(
                headline: coordinator.isSpeedTestOnly ? "Running speed test" : "Running full check",
                eyebrow: nil,
                snapshot: ScanProgressSummary.snapshot(
                    from: coordinator.progress,
                    isWiFi: coordinator.linkIsWiFi,
                    isSpeedTestOnly: coordinator.isSpeedTestOnly
                )
            )
        case .arrived:
            MenuCheckProgressHeroView(
                headline: coordinator.wifiDisplayName ?? "Checking new network",
                eyebrow: coordinator.wifiDisplayName != nil ? "New network check" : nil,
                snapshot: ScanProgressSummary.snapshot(
                    from: coordinator.progress,
                    isWiFi: coordinator.linkIsWiFi,
                    isSpeedTestOnly: false
                )
            )
        case .paused(let reason):
            let friendlyReason: String = {
                guard let reason, !reason.isEmpty, reason.lowercased() != "user" else {
                    return "Live background checks are paused."
                }
                return "Paused (\(reason))."
            }()
            MenuStatusHeroView(
                iconName: "pause.circle.fill",
                iconTint: Theme.ColorToken.muted,
                iconBackground: Theme.ColorToken.neutralWash,
                headline: "Monitoring paused",
                subtitle: friendlyReason,
                actionTitle: !appSettings.monitoringEnabled ? "Resume Monitoring" : nil,
                onAction: !appSettings.monitoringEnabled ? { toggleMonitoring() } : nil
            )
        case .skewed(let msg):
            MenuStatusHeroView(
                iconName: "exclamationmark.triangle",
                iconTint: Theme.ColorToken.amber,
                iconBackground: Theme.ColorToken.amberWash,
                headline: "Hopwatch needs attention",
                subtitle: msg
            )
        }
    }

    private var isCaptivePortalActive: Bool {
        coordinator.liveSample?.publicInfo.captivePortal == true
            || (coordinator.liveSample?.status.rules.contains("CP-1") ?? false)
            || coordinator.alerts.active["captive-portal"] != nil
            || coordinator.isSystemCaptiveActive()
    }

    private func isCaptivePortalAlert(_ alert: StageResolver.AlertSnapshot) -> Bool {
        alert.id == "captive-portal"
            || alert.rules.contains("CP-1")
            || alert.title.localizedCaseInsensitiveContains("sign in")
            || alert.title.localizedCaseInsensitiveContains("captive")
            || (coordinator.liveSample?.publicInfo.captivePortal == true)
    }

    private var quietLine: String {
        var parts: [String] = []
        if let since = NetworkEvent.timeSinceLast(coordinator.currentNetworkEvents(withinHours: nil), now: .now) {
            if since < 60 {
                parts.append("Nothing has changed in under a minute")
            } else {
                let f = DateComponentsFormatter()
                f.allowedUnits = since >= 86_400 ? [.day, .hour]
                    : (since >= 3_600 ? [.hour, .minute] : [.minute])
                f.unitsStyle = .abbreviated
                if let s = f.string(from: since) {
                    parts.append("Nothing has changed in \(s)")
                }
            }
        } else {
            parts.append("Watching for changes")
        }
        if let name = coordinator.wifiDisplayName { parts.append("on \(name)") }
        return parts.joined(separator: " · ")
    }

    // MARK: - 4. Connection Route Section

    /// The newest monitor sample says there is no link. Every reading
    /// below that comes from the sample, an older sample or the last scan
    /// is void while this holds — a down link has no router ping, no
    /// internet ping, no jitter and no public-IP country.
    private var linkDown: Bool { coordinator.linkIsDown }

    private var routeWarningResult: RouteWarningResolver.Result {
        guard coordinator.liveSample != nil else {
            return .init(isWifiLaggy: false, macStatusGood: false, routerWarn: false, internetWarn: false)
        }
        // A monitor that has stopped reporting has no readings to judge; the
        // zeros below would read as a Wi-Fi fault (see HomeView).
        if coordinator.latestSampleIsStale && !linkDown {
            return .init(isWifiLaggy: false, macStatusGood: false,
                         routerWarn: false, internetWarn: false)
        }
        let isWiFi = coordinator.linkIsWiFi
        let linkUp = !linkDown
        let inetLoss = coordinator.liveSample?.internet.lossPct ?? 0
        let inetPing = coordinator.liveSample?.internet.rttAvgMs ?? 0
        let inetJitter = currentJitter ?? coordinator.liveSample?.internet.rttJitterMs ?? 0
        let gwLoss = coordinator.liveSample?.gateway.lossPct ?? 0
        let gwPing = coordinator.liveSample?.gateway.rttAvgMs ?? 0
        let gwJitter = coordinator.liveSample?.gateway.rttJitterMs ?? 0

        return RouteWarningResolver.resolve(
            linkUp: linkUp,
            isWiFi: isWiFi,
            stage: stage,
            firedCategories: firedCategories,
            gwLoss: gwLoss,
            gwPing: gwPing,
            gwJitter: gwJitter,
            inetLoss: inetLoss,
            inetPing: inetPing,
            inetJitter: inetJitter,
            hasRecentRoam: coordinator.hasRecentRoam,
            wifiRuleTint: wifiRuleTint,
            gatewayPingFiltered: lossFiltering.filters(.gateway),
            internetPingFiltered: lossFiltering.filters(.internet)
        )
    }

    private var isWifiLaggy: Bool {
        routeWarningResult.isWifiLaggy
    }

    private var macStatusGood: Bool {
        routeWarningResult.macStatusGood
    }

    private var resolvedBand: String? {
        if let band = coordinator.freshNetworkRunSnapshot?.wifiScan?.currentBand {
            return band
        }
        if let chStr = coordinator.liveSample?.wifi?.channel {
            if chStr.contains("2.4") { return "2.4 GHz" }
            if chStr.contains("5 GHz") || chStr.contains("5GHz") { return "5 GHz" }
            if chStr.contains("6 GHz") || chStr.contains("6GHz") { return "6 GHz" }
            let firstDigits = chStr.components(separatedBy: CharacterSet.decimalDigits.inverted).first { !$0.isEmpty }
            if let firstDigits, let ch = Int(firstDigits) {
                if ch <= 14 { return "2.4 GHz" }
                if ch >= 32 { return "5 GHz" }
            }
        }
        return nil
    }

    private var isMonitoringPaused: Bool {
        !appSettings.monitoringEnabled || coordinator.monitor.isPaused(besides: HopwatchCoordinator.scanPauseReason)
    }

    private var macDetailText: String {
        if linkDown {
            let offline = coordinator.liveSample?.link.offline ?? coordinator.monitor.latest?.link.offline
            // The CLI's caption for the reason, or the neutral one.
            return offline?.knownReasonLabel ?? NoLinkCopy.macDetail
        }
        if isMonitoringPaused { return "Paused" }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        guard coordinator.liveSample != nil else { return "Checking…" }
        let isWiFi = coordinator.liveSample?.link.isWiFi ?? true
        guard isWiFi else {
            return coordinator.liveSample?.link.ip ?? "Ethernet"
        }
        if let rssi = resolvedRSSI {
            let guidance = SignalScale.distanceGuidance(forRSSI: rssi)
            if let guidance {
                if let band = resolvedBand {
                    return "\(guidance) · \(band)"
                }
                return "\(guidance) · \(rssi) dBm"
            }
            if let band = resolvedBand {
                return "\(rssi) dBm · \(band)"
            }
            return "\(rssi) dBm"
        }
        return coordinator.liveSample?.link.ip ?? "Wi-Fi link"
    }

    private var isWifiSignalWeak: Bool {
        if let rssi = resolvedRSSI {
            return rssi < -75
        }
        return wifiRuleTint != nil && wifiRuleTint != .green
    }

    private var isGatewayJitterDominant: Bool {
        let gwJitter = coordinator.liveSample?.gateway.rttJitterMs ?? 0
        return gwJitter >= 20.0
    }

    private var isJitterWarning: Bool {
        guard !linkDown, let j = currentJitter else { return false }
        return j >= 30.0 || (isGatewayJitterDominant && j >= 20.0)
    }

    private var jitterLabel: String {
        "Jitter"
    }

    private var isStageCritical: Bool {
        switch stage {
        case .noLink:
            return true
        case .watching(let sev):
            return sev == .critical
        case .degraded(let deg):
            return deg.isCritical
        case .alerted(let alert):
            return alert.severityRank >= 3
        default:
            return false
        }
    }

    private var threeTierRouteHealth: RouteWarningResolver.ThreeTierHealth {
        let sample = coordinator.liveSample
        let freshSnap = coordinator.freshNetworkRunSnapshot
        let txRate: Double? = sample?.wifi?.txRate.map(Double.init) ?? freshSnap?.wifi?.txRate.flatMap(Double.init)
        return RouteWarningResolver.resolveThreeTierHealth(
            route: routeWarningResult,
            linkDown: linkDown,
            macKnown: sample != nil && !coordinator.latestSampleIsStale,
            routerMeasured: sample?.gateway.rttAvgMs != nil,
            internetMeasured: sample?.internet.rttAvgMs != nil || sample?.tcp.anyOk == true,
            isWiFi: coordinator.linkIsWiFi,
            gwLoss: sample?.gateway.lossPct,
            inetLoss: sample?.internet.lossPct,
            wifiTxRateMbps: txRate,
            wifiRSSI: resolvedRSSI,
            isCriticalStage: isStageCritical,
            firedRules: firedRules,
            gatewayPingFiltered: lossFiltering.filters(.gateway),
            internetPingFiltered: lossFiltering.filters(.internet)
        )
    }

    private func buildHopInspectors(health: RouteWarningResolver.ThreeTierHealth) -> (mac: HopInspectorModel, router: HopInspectorModel, internet: HopInspectorModel) {
        let sample = coordinator.liveSample
        let freshSnap = coordinator.freshNetworkRunSnapshot
        let isWiFi = coordinator.linkIsWiFi

        var macRows: [HopInspectorModel.Row] = []
        macRows.append(.init(label: "Interface", value: sample?.link.interface ?? (isWiFi ? "Wi-Fi" : "Ethernet")))
        if let ip = sample?.link.ip, !ip.isEmpty {
            macRows.append(.init(label: "Local IP", value: ip))
        }
        if isWiFi {
            if let ssid = coordinator.wifiDisplayName {
                macRows.append(.init(label: "Network", value: ssid))
            }
            if let rssi = resolvedRSSI {
                macRows.append(.init(label: "Signal", value: "\(rssi) dBm", isWarning: rssi <= DiagnosticThresholds.shared.wifiRssiWeakDbm, isCritical: rssi <= -82))
            }
            if let snr = sample?.wifi?.snr ?? freshSnap?.wifi?.snr {
                macRows.append(.init(label: "SNR", value: "\(snr) dB", isWarning: snr < DiagnosticThresholds.shared.snrLowDb))
            }
            if let tx = sample?.wifi?.txRate.map(Double.init) ?? freshSnap?.wifi?.txRate.flatMap(Double.init), tx > 0 {
                macRows.append(.init(label: "TX rate", value: "\(Int(tx.rounded())) Mbps", isWarning: tx <= Double(DiagnosticThresholds.shared.wifiTxCollapseMbps), isCritical: tx <= 10))
            }
            if let band = resolvedBand {
                macRows.append(.init(label: "Band", value: band))
            }
        }
        let macModel = HopInspectorModel(
            title: "This Mac",
            subtitle: isWiFi ? "Local wireless link" : "Local wired interface",
            icon: isWiFi ? "laptopcomputer" : "cable.connector",
            severity: health.mac,
            rows: macRows
        )

        var routerRows: [HopInspectorModel.Row] = []
        routerRows.append(.init(label: "Gateway IP", value: sample?.link.gateway ?? "—"))
        routerRows.append(.init(label: "Ping", value: routerPingText, isWarning: health.router == .warning, isCritical: health.router == .critical))
        if let gwLoss = sample?.gateway.lossPct, !lossFiltering.filters(.gateway) {
            routerRows.append(.init(label: "Packet loss", value: "\(Int(gwLoss.rounded()))%", isWarning: gwLoss >= DiagnosticThresholds.shared.lossWarnPct, isCritical: gwLoss >= DiagnosticThresholds.shared.lossCritPct))
        }
        if let gwJitter = sample?.gateway.rttJitterMs {
            routerRows.append(.init(label: "Jitter", value: "\(Int(gwJitter.rounded())) ms", isWarning: gwJitter >= DiagnosticThresholds.shared.jitterWarnMs))
        }
        let routerModel = HopInspectorModel(
            title: "Router",
            subtitle: "Local network gateway",
            icon: "network",
            severity: health.router,
            rows: routerRows,
            actionTitle: (!linkDown && coordinator.routerAdminAvailable && routerAdminURL != nil) ? "Open router admin" : nil,
            actionURL: (!linkDown && coordinator.routerAdminAvailable) ? routerAdminURL : nil
        )

        var inetRows: [HopInspectorModel.Row] = []
        inetRows.append(.init(label: "Ping", value: internetPingText, isWarning: health.internet == .warning, isCritical: health.internet == .critical))
        if let inetLoss = sample?.internet.lossPct, !lossFiltering.filters(.internet) {
            inetRows.append(.init(label: "Packet loss", value: "\(Int(inetLoss.rounded()))%", isWarning: inetLoss >= DiagnosticThresholds.shared.lossWarnPct, isCritical: inetLoss >= DiagnosticThresholds.shared.lossCritPct))
        }
        if let inetJitter = sample?.internet.rttJitterMs {
            inetRows.append(.init(label: "Jitter", value: "\(Int(inetJitter.rounded())) ms", isWarning: inetJitter >= DiagnosticThresholds.shared.jitterWarnMs))
        }
        if let dnsMs = sample?.dns.elapsedMs {
            inetRows.append(.init(label: "DNS lookup", value: "\(Int(dnsMs.rounded())) ms"))
        }
        if let ip = publicIP, !linkDown {
            inetRows.append(.init(label: "Public IP", value: ip))
        }
        if let isp = sample?.publicInfo.isp ?? coordinator.lastKnownPublicInfo?.isp, !isp.isEmpty, !linkDown {
            inetRows.append(.init(label: "ISP", value: isp))
        }
        let inetModel = HopInspectorModel(
            title: "Internet",
            subtitle: countryNameString ?? "Upstream broadband",
            icon: "globe",
            severity: health.internet,
            rows: inetRows
        )
        return (macModel, routerModel, inetModel)
    }

    private var connectionRouteSection: some View {
        let isWiFi = coordinator.linkIsWiFi
        let linkUp = !linkDown
        let cadence = coordinator.liveSample?.status.cadenceS ?? Defaults.fastInterval
        let health = threeTierRouteHealth
        let inspectors = buildHopInspectors(health: health)

        return ConnectionRouteView(
            wifiReadingLabel: !linkUp ? "Network link" : (isWiFi ? "Wi-Fi signal" : "Interface link"),
            wifiReadingValue: !linkUp ? NoLinkCopy.linkReading : (isWiFi ? wifiCell.value : (coordinator.liveSample == nil ? "—" : "Connected")),
            wifiReadingTint: !linkUp ? Theme.ColorToken.red : (isWiFi ? wifiCell.tint : (coordinator.liveSample == nil ? Theme.ColorToken.muted : Theme.ColorToken.green)),
            macIcon: !linkUp ? "laptopcomputer" : (isWiFi ? "laptopcomputer" : "cable.connector"),
            macStatusGood: macStatusGood && coordinator.liveSample != nil,
            macDetail: macDetailText,
            routerPingValue: routerPingText,
            routerPingTint: routerPingTint,
            routerStatusGood: !linkDown && !routerWarn && coordinator.liveSample?.gateway.rttAvgMs != nil,
            routerDetail: routerDetailText,
            routerWarn: !linkDown && routerWarn,
            internetPingValue: internetPingText,
            internetPingTint: internetPingTint,
            internetStatusGood: !linkDown && !internetWarn &&
                (coordinator.liveSample?.internet.rttAvgMs != nil || coordinator.liveSample?.tcp.anyOk == true),
            countryFlag: countryFlagEmoji,
            countryName: countryNameString,
            publicIP: linkDown ? nil : publicIP,
            internetDetail: internetDetailText,
            internetWarn: !linkDown && internetWarn,
            firstLinkLabel: !linkUp ? NoLinkCopy.nodeDetail : (isWiFi ? (isWifiLaggy ? "Wi-Fi (Laggy)" : "Wi-Fi") : "Wired"),
            secondLinkLabel: !linkUp ? "" : "Broadband",
            wifiWarning: !linkDown && isWiFi && isWifiSignalWeak,
            isWifiLaggy: !linkDown && isWiFi && isWifiLaggy,
            macStatusKnown: coordinator.liveSample != nil && !coordinator.latestSampleIsStale,
            routerAdminURL: linkDown ? nil : routerAdminURL,
            routerAdminAvailable: !linkDown && coordinator.routerAdminAvailable,
            jitterLabel: jitterLabel,
            jitterMs: (linkDown || (isCaptivePortalActive && coordinator.liveSample?.internet.rttAvgMs == nil)) ? nil : currentJitter,
            jitterWarn: isJitterWarning,
            jitterDescription: jitterDescriptionText,
            linkDown: linkDown,
            vpnActive: vpnActive,
            vpnKnown: coordinator.liveSample != nil && !isMonitoringPaused && !coordinator.latestSampleIsStale,
            vpnUnknownText: isMonitoringPaused ? "Paused" : (coordinator.latestSampleIsStale ? StaleSampleCopy.unknownValue : "VPN checking…"),
            vpnName: vpnName,
            vpnFreshness: coordinator.vpnFreshness,
            cadenceText: coordinator.latestSampleIsStale
                ? "Not reporting"
                : (coordinator.isScanning
                   ? (coordinator.isBackgroundInvestigating ? "Investigating issue" : "Paused during check")
                   : (coordinator.monitor.isPaused(besides: HopwatchCoordinator.scanPauseReason) || !appSettings.monitoringEnabled
                      ? "Monitoring paused"
                      : (coordinator.monitor.isRunning
                         ? "Live · every \(cadence) seconds"
                         : "Monitoring off"))),
            macSeverity: health.mac,
            routerSeverity: health.router,
            internetSeverity: health.internet,
            wifiLegPill: health.wifiLegPill,
            macInspector: inspectors.mac,
            routerInspector: inspectors.router,
            internetInspector: inspectors.internet
        )
    }

    private var routerPingText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        guard let sample = coordinator.liveSample else { return "—" }
        if lossFiltering.filters(.gateway) { return "—" }
        guard let rtt = sample.gateway.rttAvgMs else {
            if let loss = sample.gateway.lossPct, loss >= 100 { return "no reply" }
            return "—"
        }
        return "\(Int(rtt.rounded())) ms"
    }

    private var routerPingTint: Color {
        if linkDown { return Theme.ColorToken.muted }
        if lossFiltering.filters(.gateway) || coordinator.liveSample?.gateway.rttAvgMs == nil {
            return Theme.ColorToken.muted
        }
        if threeTierRouteHealth.router == .critical {
            return Theme.ColorToken.red
        }
        let rtt = coordinator.liveSample?.gateway.rttAvgMs ?? 0
        if routerWarn || rtt >= 25.0 {
            return Theme.ColorToken.amber
        }
        return Theme.ColorToken.ink
    }

    private var internetPingText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        guard !coordinator.monitor.isPaused(besides: HopwatchCoordinator.scanPauseReason) else { return "—" }
        if PingReadout.internetShowsTCPOk(rtt: coordinator.liveSample?.internet.rttAvgMs,
                                          filtering: lossFiltering) { return "TCP ok" }
        guard let rtt = coordinator.liveSample?.internet.rttAvgMs else {
            if let loss = coordinator.liveSample?.internet.lossPct, loss >= 100 { return "no reply" }
            return "—"
        }
        return "\(Int(rtt.rounded())) ms"
    }

    private var internetPingTint: Color {
        if linkDown { return Theme.ColorToken.muted }
        if threeTierRouteHealth.internet == .critical {
            return Theme.ColorToken.red
        }
        if internetWarn {
            return Theme.ColorToken.amber
        }
        return Theme.ColorToken.ink
    }

    private var routerWarn: Bool {
        routeWarningResult.routerWarn
    }

    private var internetWarn: Bool {
        routeWarningResult.internetWarn
    }

    private var routerDetailText: String {
        if linkDown { return NoLinkCopy.nodeDetail }
        if isMonitoringPaused { return "Paused" }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        guard coordinator.liveSample != nil else { return "Checking…" }
        if lossFiltering.filters(.gateway) {
            return "Ping blocked"
        }
        if coordinator.hasRecentRoam && (coordinator.liveSample?.gateway.lossPct ?? 0) < 10.0 {
            return "Wi-Fi roamed"
        }
        let inetLoss = coordinator.liveSample?.internet.lossPct
        if let loss = coordinator.liveSample?.gateway.lossPct, loss > 0 {
            // Not while a gateway finding (G1-G3) is firing: the measured loss
            // is what the finding is about and must stay visible.
            let gatewayRuleFiring = ["G1", "G2", "G3"].contains { firedRules.contains($0) }
            if !gatewayRuleFiring,
               EffectiveLoss.isIsolatedGatewayRateLimit(gatewayLoss: loss, internetLoss: inetLoss, gatewayFiltered: lossFiltering.filters(.gateway)) {
                return routerGatewayIP ?? "default gateway"
            }
            return EffectiveLoss.formatWindowDetail(
                windowLoss: loss,
                lastProbeLoss: coordinator.liveSample?.gateway.lastProbeLossPct
            )
        }
        if routerWarn {
            let gwJitter = coordinator.liveSample?.gateway.rttJitterMs ?? 0
            let gwRtt = coordinator.liveSample?.gateway.rttAvgMs ?? 0
            if gwJitter >= 20.0 {
                return String(format: "±%.0f ms jitter", gwJitter)
            }
            if gwRtt >= 30.0 {
                return String(format: "%.0f ms latency", gwRtt)
            }
            return "Router latency"
        }
        return routerGatewayIP ?? "default gateway"
    }

    private var internetDetailText: String {
        if linkDown { return NoLinkCopy.nodeDetail }
        if isMonitoringPaused { return "Paused" }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        if isCaptivePortalActive { return "Sign-in required" }
        guard coordinator.liveSample?.internet.lossPct != nil else {
            return coordinator.liveSample?.tcp.anyOk == true ? "Web reachable" : "Checking…"
        }
        let loss = coordinator.liveSample?.internet.lossPct ?? 0
        let jitter = currentJitter ?? coordinator.liveSample?.internet.rttJitterMs ?? 0
        let ping = coordinator.liveSample?.internet.rttAvgMs ?? 0

        // Only the filtered leg's hop says "Ping blocked"; its loss figure
        // describes the probe, not the link.
        if lossFiltering.filters(.internet) {
            return "Ping blocked"
        }
        if loss > 0 && jitter >= 30.0 && !isGatewayJitterDominant {
            if EffectiveLoss.isRecovering(windowLoss: loss, lastProbeLoss: coordinator.liveSample?.internet.lastProbeLossPct) {
                return "0% now · \(LossFormatter.formatPct(loss)) avg · \(Int(round(jitter)))ms jit"
            }
            return "\(LossFormatter.formatLoss(loss)) · \(Int(round(jitter)))ms jit"
        }
        if loss > 0 {
            return EffectiveLoss.formatWindowDetail(
                windowLoss: loss,
                lastProbeLoss: coordinator.liveSample?.internet.lastProbeLossPct
            )
        }
        if jitter >= 30.0 && !isGatewayJitterDominant {
            return String(format: "%.0f ms jitter", jitter)
        }
        if internetWarn {
            if ping >= 120.0 {
                return String(format: "%.0f ms latency", ping)
            }
            if jitter >= 20.0 {
                return String(format: "%.0f ms jitter", jitter)
            }
            if let degHeadline = coordinator.currentDegradedExperience?.headline {
                return degHeadline
            }
            return "Connection degraded"
        }
        return "0% packet loss"
    }

    private var countryFlagEmoji: String? {
        if linkDown { return nil }
        return Flag.emoji(forISOCode: countryISO)
    }

    private var countryNameString: String? {
        if linkDown { return nil }
        return coordinator.currentPublicInfo?.country
    }

    private var jitterDescriptionText: String {
        if linkDown { return NoLinkCopy.nodeDetail }
        if isMonitoringPaused { return "Paused" }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        if isCaptivePortalActive && coordinator.liveSample?.internet.rttAvgMs == nil {
            return "Sign-in required"
        }
        guard currentJitter != nil else { return "Checking…" }
        if isJitterWarning {
            return "Uneven response times"
        }
        return "Stable response times"
    }

    // MARK: - 4b. Heartbeat Section

    private var heartbeatSection: some View {
        PingHeartbeatView(heartbeat: coordinator.heartbeat)
    }

    // MARK: - 5. Experience Grid Section

    private var experienceSection: some View {
        ExperienceGridView(
            calls: callsExperience,
            gaming: gamingExperience,
            streaming: streamingExperience,
            browsing: browsingExperience
        )
    }

    private var suitabilityItems: [SuitabilityEngine.Item] {
        coordinator.currentSuitabilityItems
    }

    private var callsExperience: ExperienceGridView.ExperienceStatus {
        if let item = suitabilityItems.first(where: { $0.id == "calls" }) {
            return .init(label: item.status, tint: item.tint, metric: item.metric, helpText: item.helpText)
        }
        return .init(label: "Clear audio", tint: Theme.ColorToken.green, metric: "0% loss", helpText: "Clear audio for voice & video calls")
    }

    private var gamingExperience: ExperienceGridView.ExperienceStatus {
        if let item = suitabilityItems.first(where: { $0.id == "gaming" }) {
            return .init(label: item.status, tint: item.tint, metric: item.metric, helpText: item.helpText)
        }
        return .init(label: "Smooth", tint: Theme.ColorToken.green, metric: "Low ping", helpText: "Stable latency and jitter for online multiplayer gaming")
    }

    private var streamingExperience: ExperienceGridView.ExperienceStatus {
        if let item = suitabilityItems.first(where: { $0.id == "streaming" }) {
            return .init(label: item.status, tint: item.tint, metric: item.metric, helpText: item.helpText)
        }
        return .init(label: "HD ready", tint: Theme.ColorToken.green, metric: "Clean link", helpText: "Sufficient bandwidth for smooth streaming")
    }

    private var browsingExperience: ExperienceGridView.ExperienceStatus {
        if let item = suitabilityItems.first(where: { $0.id == "browsing" }) {
            return .init(label: item.status, tint: item.tint, metric: item.metric, helpText: item.helpText)
        }
        return .init(label: "Fast", tint: Theme.ColorToken.green, metric: "TCP 443 ok", helpText: "Fast DNS resolution and reliable HTTPS connectivity")
    }

    // MARK: - 6. Speed Test Section

    private var speedSection: some View {
        MenuSpeedView(
            downMbps: speedValues.down,
            upMbps: speedValues.up,
            meta: speedMetaText,
            isScanning: coordinator.isScanning,
            isSpeedTesting: coordinator.isSpeedTesting,
            isDisabled: linkDown || isCaptivePortalActive,
            speedProgress: coordinator.progress.speed,
            onRunSpeedTest: { coordinator.runSpeedTest(reason: "dropdown speed test") },
            onCancelSpeedTest: { coordinator.cancelScan() }
        )
    }

    private var speedMetaText: String {
        if let age = speedValues.age {
            if linkDown {
                return "\(age) · before outage"
            }
            if vpnActive {
                if coordinator.currentSpeedTestVPNActive == false {
                    return "\(age) · before VPN"
                } else if coordinator.currentSpeedTestVPNActive == true {
                    return "\(age) · via VPN"
                }
            }
            return age
        }
        return "not tested yet"
    }

    // MARK: - 7. Activity Section

    private var activitySection: some View {
        MenuActivitySnippetView(
            event: recentActivityEvent,
            onOpenActivity: { openActivity() }
        )
    }

    private var recentActivityEvent: ActivityEntry? {
        ActivityEntry.fold(timelineEvents).first
    }

    // MARK: - 8. Actions Section

    private var shouldShowSupportTicketButton: Bool {
        guard coordinator.currentHealth == .warning || coordinator.currentHealth == .critical else {
            return false
        }
        if stage == .notReporting || isCaptivePortalActive { return false }
        if linkDown {
            let reason = coordinator.liveSample?.link.offline?.reason
                ?? coordinator.monitor.latest?.link.offline?.reason
            if reason == "wifi-off" || reason == "wifi-not-joined" {
                return false
            }
        }
        return true
    }

    private var actionsSection: some View {
        VStack(spacing: 8) {
            if shouldShowSupportTicketButton {
                Button(action: { copySupportSummary() }) {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.on.clipboard")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Copy 1-Click IT / Support Ticket")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 7)
                    .background(Theme.ColorToken.amberWash)
                    .foregroundStyle(Theme.ColorToken.amber)
                    .clipShape(RoundedRectangle(cornerRadius: 8))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8)
                            .strokeBorder(Theme.ColorToken.amber.opacity(0.3), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }

            MenuActionsView(
                isScanning: coordinator.isScanning,
                isLinkDown: linkDown,
                onOpenDashboard: { openDashboard() },
                onRunFullCheck: { coordinator.runFullCheck() },
                onCancelScan: { coordinator.cancelScan() }
            )
        }
    }

    // MARK: - 9. Footer Section

    private var footerSection: some View {
        MenuFooterView(
            networkName: currentNetworkDisplayName,
            linkDown: linkDown,
            isWiFi: isWiFiConnection,
            monitoringEnabled: appSettings.monitoringEnabled,
            onToggleMonitoring: { toggleMonitoring() },
            onCopyReport: { copyShareableReport() },
            onCopySupport: { copySupportSummary() },
            onSaveMarkdown: { saveMarkdownReport() },
            onSaveJSON: { saveJSONReport() },
            onQuit: {
                coordinator.stop()
                NSApp.terminate(nil)
            },
            canShare: coordinator.supportsShare
        )
    }

    private var currentNetworkDisplayName: String? {
        // No link: no interface, so no "Ethernet" either. The monitor's
        // `link.type` in a down sample is only the CLI's default.
        if linkDown { return coordinator.wifiDisplayName }
        return coordinator.wifiDisplayName
            ?? (coordinator.liveSample?.link.isWiFi == false
                ? (coordinator.liveSample?.link.interface ?? "Ethernet")
                : nil)
    }

    private var isWiFiConnection: Bool {
        coordinator.linkIsWiFi
    }

    private func toggleMonitoring() {
        let enabled = !appSettings.monitoringEnabled
        appSettings.monitoringEnabled = enabled
        coordinator.setMonitoring(enabled: enabled)
    }

    private func openDashboard() {
        coordinator.requestedDestination = .home
        openWindow(id: WindowID.dashboard)
        NSApp.activate(ignoringOtherApps: true)
    }

    private func openActivity() {
        coordinator.requestedDestination = .activity
        openWindow(id: WindowID.dashboard)
        NSApp.activate(ignoringOtherApps: true)
    }

    // MARK: - Helpers & Models

    private var firedCategories: Set<String> {
        guard let catalog = coordinator.rulesCatalog.catalog else { return [] }
        return Set(firedRules.compactMap { ruleID in
            guard let entry = catalog[ruleID], entry.severity != "info" else { return nil }
            return entry.category
        })
    }

    private var firedRules: Set<String> {
        coordinator.activeFiredRules
    }

    private var currentJitter: Double? {
        coordinator.currentJitter
    }

    private var stability: ConnectionStability {
        coordinator.currentStability
    }

    /// Which ping legs the live sample says are unmeasurable. Empty while
    /// manually paused (cells show "—"), while preserving last readings during scans.
    private var lossFiltering: EffectiveLoss.Filtering {
        guard !coordinator.monitor.isPaused(besides: HopwatchCoordinator.scanPauseReason) else { return .none }
        return EffectiveLoss.filtering(sample: coordinator.liveSample)
    }

    private var resolvedRSSI: Int? {
        coordinator.liveSample?.wifi?.rssi ?? coreWLANRSSI
    }

    private var wifiCell: (value: String, unit: String?, tint: Color) {
        guard let sample = coordinator.liveSample else {
            return ("—", nil, Theme.ColorToken.muted)
        }
        if !sample.link.up {
            return ("disconnected", nil, .red)
        }
        guard sample.link.isWiFi else {
            return ("wired", nil, .secondary)
        }
        let content = SignalScale.cellContent(rssi: resolvedRSSI, scale: coordinator.signalScale.scale)
        let tint = resolvedRSSI != nil ? content.tint : (wifiRuleTint ?? content.tint)
        return (content.value, content.unit, tint)
    }

    private var wifiRuleTint: Color? {
        guard let catalog = coordinator.rulesCatalog.catalog else { return nil }
        let hits = firedRules.compactMap { catalog[$0] }
            .filter { $0.categories.contains("wifi") }
        guard !hits.isEmpty else { return nil }
        if hits.contains(where: { $0.severity == "critical" }) { return .red }
        if hits.contains(where: { $0.severity == "warn" }) { return .yellow }
        if hits.contains(where: { $0.severity == "varies" }) {
            return coordinator.liveSample?.status.severity == "critical" ? .red : .yellow
        }
        return nil
    }

    private func refreshCoreWLANRSSIIfNeeded() {
        guard coordinator.liveSample?.link.isWiFi == true,
              coordinator.liveSample?.wifi?.rssi == nil,
              coordinator.locationPermissions.isAuthorized,
              let live = CWWiFiClient.shared().interface()?.rssiValue(),
              live != 0 else {
            coreWLANRSSI = nil
            return
        }
        coreWLANRSSI = live
    }

    private var speedValues: (down: String, up: String, age: String?) {
        // Already scoped to this network by the coordinator (see
        // `currentSpeedTest`); the unscoped store lookup that used to follow
        // took the "newest anywhere" branch whenever no sample had arrived.
        if let current = coordinator.currentSpeedTest {
            let speed = current.speed
            let age = current.at.map { RelativeTime.string(from: $0) }
            return (speed.downMbps.map { String(Int($0.rounded())) } ?? "—",
                    speed.upMbps.map { String(Int($0.rounded())) } ?? "—",
                    age)
        }
        return ("—", "—", nil)
    }

    private var timelineEvents: [NetworkEvent] {
        let events = coordinator.currentNetworkEvents
        guard case .alerted(let alert) = stage else { return events }
        return events.filter { !($0.kind == "alert" && $0.summary == alert.title) }
    }

    private func copySupportSummary() {
        let text: String
        let sampleCandidate = coordinator.liveSample ?? coordinator.monitor.latest
        // Strictly scope fallback snapshot to the current network so a report
        // from a previous network can never bleed into the current one.
        let snapshotCandidate = coordinator.currentNetworkRun?.snapshot
        let owned = coordinator.isCurrentNetworkOwned
        let activeAlert: StageResolver.AlertSnapshot? = {
            if case .alerted(let stageAlert) = stage {
                return stageAlert
            }
            return coordinator.alerts.urgentActiveSorted.first.map {
                StageResolver.AlertSnapshot(
                    title: $0.title, body: $0.body,
                    raisedAt: $0.raisedAt, rules: $0.rules,
                    severityRank: $0.rules.map(coordinator.severityRank(forRuleID:)).max() ?? 0,
                    id: $0.id,
                    isUrgent: $0.isUrgent
                )
            }
        }()
        if let latestSample = sampleCandidate {
            text = SupportSummaryFormatter.format(
                sample: latestSample,
                alert: activeAlert,
                catalog: coordinator.rulesCatalog.catalog,
                networkIsOwned: owned,
                fallbackNetworkName: coordinator.wifiDisplayName,
                fallbackRSSI: resolvedRSSI,
                fallbackChannel: resolvedBand,
                fallbackSnapshot: snapshotCandidate
            )
        } else if let snapshot = snapshotCandidate {
            text = SupportSummaryFormatter.format(
                snapshot: snapshot,
                catalog: coordinator.rulesCatalog.catalog,
                networkIsOwned: owned
            )
        } else {
            text = SupportSummaryFormatter.format(
                SupportSummaryFormatter.Parameters(
                    networkName: coordinator.wifiDisplayName ?? "Unknown Network",
                    signalQuality: resolvedRSSI.flatMap {
                        SupportSummaryFormatter.describeSignal(rssi: $0, channel: resolvedBand)
                    },
                    observedProblem: activeAlert.map { "\($0.title): \($0.body)" } ?? "Network issue detected",
                    localVerification: "Local link is idle and healthy; issue is upstream on network/router",
                    concreteAction: owned
                        ? "Restart the router (unplug for 15 seconds, then plug back in)."
                        : "Please consider restarting the local Wi-Fi router / access point for this area."
                )
            )
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Task { @MainActor in
            shareFeedback = "Support summary copied"
            didShare = true
            try? await Task.sleep(for: .seconds(2))
            shareFeedback = nil
            didShare = false
        }
    }

    private func copyShareableReport() {
        Task { @MainActor in
            do {
                let text = try await coordinator.shareCurrentReportText()
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                shareFeedback = "Diagnostic report copied"
                didShare = true
                try? await Task.sleep(for: .seconds(2))
                shareFeedback = nil
                didShare = false
            } catch {
                shareFeedback = "Couldn't build report"
                try? await Task.sleep(for: .seconds(2))
                shareFeedback = nil
                didShare = false
            }
        }
    }

    private func saveMarkdownReport() {
        Task { @MainActor in
            do {
                let text = try await coordinator.shareCurrentReportText()
                let name = DiagnosticReportSharing.defaultFileName(extension: "md", timestamp: coordinator.latestRun?.snapshot.timestamp)
                let mdType = UTType(filenameExtension: "md") ?? .plainText
                DiagnosticReportSharing.saveFile(content: text, defaultName: name, contentType: mdType)
            } catch {}
        }
    }

    private func saveJSONReport() {
        Task { @MainActor in
            do {
                let json = try await coordinator.shareCurrentReportJSON()
                let name = DiagnosticReportSharing.defaultFileName(extension: "json", timestamp: coordinator.latestRun?.snapshot.timestamp)
                DiagnosticReportSharing.saveFile(content: json, defaultName: name, contentType: .json)
            } catch {}
        }
    }

    private var isNetworkOwned: Bool {
        coordinator.isCurrentNetworkOwned
    }

    private var routerGatewayIP: String? {
        coordinator.liveSample?.link.gateway
            ?? coordinator.freshNetworkRunSnapshot?.gateway.ip
    }

    private var routerAdminURL: URL? {
        guard isNetworkOwned else { return nil }
        return IPAddressValidation.routerAdminURL(for: routerGatewayIP)
    }

    private func isRouterAlert(_ alert: StageResolver.AlertSnapshot) -> Bool {
        alert.rules.contains {
            HopAttributionResolver.isRouterRule($0, catalog: coordinator.rulesCatalog.catalog)
        }
    }

    private var publicIP: String? {
        let ip = coordinator.currentPublicInfo?.ip
        return (ip?.isEmpty ?? true) ? nil : ip
    }

    private var countryISO: String? {
        coordinator.currentPublicInfo?.countryISO
    }

    private var vpnActive: Bool {
        coordinator.liveSample?.vpn.active
            ?? coordinator.freshNetworkRunSnapshot?.vpn.active ?? false
    }

    private var vpnName: String? {
        coordinator.liveSample?.vpn.name
            ?? coordinator.freshNetworkRunSnapshot?.vpn.name
    }
}

/// Menu-like hover highlight for dropdown rows.
struct HighlightingButtonStyle: ButtonStyle {
    @State private var hovering = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, Theme.Spacing.md)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: Theme.Radius.card)
                    .fill(hovering ? Color.accentColor.opacity(0.12) : .clear)
                    .padding(.horizontal, 4)
            )
            .contentShape(Rectangle())
            .onHover { hovering = $0 }
            .opacity(configuration.isPressed ? 0.7 : 1)
    }
}

/// Anchors the borderless `MenuBarExtra(.window)` panel to its exact SwiftUI fitting height
/// and keeps its top edge (`maxY`) pinned directly beneath the macOS menu bar when content height changes.
private struct DropdownWindowAnchor: NSViewRepresentable {
    func makeNSView(context: Context) -> DropdownWindowAnchorView {
        DropdownWindowAnchorView()
    }

    func updateNSView(_ nsView: DropdownWindowAnchorView, context: Context) {
        nsView.scheduleSync()
    }
}

final class DropdownWindowAnchorView: NSView {
    private var pinnedMaxY: CGFloat?
    private var isAdjusting = false
    private var syncScheduled = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        NotificationCenter.default.removeObserver(self)
        guard let window, !window.styleMask.contains(.titled) else { return }
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidChange(_:)),
            name: NSWindow.didResizeNotification,
            object: window
        )
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(windowDidChange(_:)),
            name: NSWindow.didMoveNotification,
            object: window
        )
        scheduleSync()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        scheduleSync()
    }

    func scheduleSync() {
        guard window != nil, !syncScheduled else { return }
        syncScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.syncScheduled = false
            self.syncWindowFrame()
        }
    }

    @objc private func windowDidChange(_ notification: Notification) {
        syncWindowFrame()
    }

    func syncWindowFrame() {
        guard let window, !window.styleMask.contains(.titled), !isAdjusting else { return }
        let fitting = window.contentView?.fittingSize ?? .zero
        let targetHeight = fitting.height > 100 ? fitting.height : bounds.height
        let targetWidth = fitting.width > 100 ? fitting.width : bounds.width
        guard targetHeight > 100, targetWidth > 100 else { return }

        if let screenMaxY = (window.screen ?? NSScreen.main)?.visibleFrame.maxY {
            pinnedMaxY = screenMaxY - 2
        } else if pinnedMaxY == nil {
            pinnedMaxY = window.frame.maxY
        }

        guard let topY = pinnedMaxY else { return }
        var frame = window.frame
        let heightChanged = abs(frame.size.height - targetHeight) > 0.5
        let widthChanged = abs(frame.size.width - targetWidth) > 0.5
        let topDrifted = abs(frame.maxY - topY) > 0.5
        guard heightChanged || widthChanged || topDrifted else { return }

        isAdjusting = true
        defer { isAdjusting = false }

        frame.size.width = targetWidth
        frame.size.height = targetHeight
        frame.origin.y = topY - targetHeight
        window.setFrame(frame, display: true)
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }
}

