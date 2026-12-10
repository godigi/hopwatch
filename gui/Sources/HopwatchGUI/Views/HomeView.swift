import SwiftUI
import AppKit
import CoreWLAN
import UniformTypeIdentifiers

/// The main dashboard overview: "is my internet OK, and why?" — redesigned
/// per docs/design/hopwatch-dashboard.mockup.html and hopwatch-redesign-notes.md.
///
/// Features a comprehensive two-column layout:
/// 1. Page Heading: Breadcrumb, Share diagnostics menu, Run full check button.
/// 2. Status Hero Banner: Prominent condition headline, explanation, and detection age.
/// 3. Connection Path: 3-hop interactive route (This Mac → Router → Internet) with
///    live readings, country flag, route metrics, and VPN context.
/// 4. Main Analysis Grid:
///    - Left: Live Ping Chart (15m/1h range, legend, min/avg/max, latency test toggle) + Findings & Next Steps.
///    - Right: Check Details Table (comparing current measurements against "Usual" medians).
/// 5. Connection Reliability Strip: Availability, outages, downtime, longest outage.
/// 6. Bottom Grid: Network Details Panel (with speed test context) + Recent Activity Panel.
/// 7. Saved Activity Suitability Strip: 5-category suitability row.
/// 8. Technical Details Disclosure Panel: Collapsible 4-section drawer with raw JSON viewer.
/// 9. Dashboard Footer: Privacy disclaimer.
struct HomeView: View {
    @Environment(HopwatchCoordinator.self) private var coordinator
    @Environment(AppSettings.self) private var appSettings
    @Environment(\.openWindow) private var openWindow

    @State private var chartWindowMinutes: Int = 15
    @State private var showRawJSONSheet: Bool = false
    @State private var coreWLANRSSI: Int?
    @State private var shareFeedback: String?

    var body: some View {
        let routeWarning = routeWarningResult
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // 1. Page Heading
                DashboardHeadingView(
                    networkName: currentNetworkName,
                    isWiFi: isConnectedToWiFi,
                    isScanning: coordinator.isScanning && !coordinator.isBackgroundInvestigating,
                    isLinkDown: linkDown,
                    onRunFullCheck: { coordinator.runFullCheck() },
                    onCancelScan: { coordinator.cancelScan() },
                    onCopyRedacted: { copyShareableReport() },
                    onCopySupport: { copySupportSummary() },
                    onSaveMarkdown: { saveMarkdownReport() },
                    onSaveJSON: { saveJSONReport() },
                    canShare: coordinator.supportsShare
                )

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
                    .padding(.vertical, 6)
                    .background(Theme.ColorToken.nodeBackground)
                    .clipShape(Capsule())
                    .overlay(Capsule().strokeBorder(Theme.ColorToken.line, lineWidth: 1))
                }

                // Location Banner (if location permissions are restricted on Wi-Fi)
                locationWarningBanner

                // Arrival Card (shown when a new network was declined or needs
                // manual start — suppressed during active arrival checks where
                // DashboardCheckProgressHeroView owns progress, and suppressed
                // when the status hero already renders the Captive Portal CTA).
                if !(coordinator.isScanning && coordinator.isArrivalCheck) && !isCaptivePortal {
                    ArrivalCard(
                        state: coordinator.arrivalState,
                        network: arrivalNetworkName,
                        progress: nil,
                        intent: coordinator.arrivalIntent,
                        onRunFullCheck: { coordinator.runDeclinedFullCheck() },
                        isCaptivePortal: false,
                        onOpenLoginPage: { coordinator.openPortalPage() }
                    )
                }

                // Error banner if last check failed
                if let error = coordinator.lastRunError {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(error)
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.ColorToken.ink)
                        Spacer()
                        Button("Try Again") {
                            coordinator.runFullCheck(reason: "retry after failure")
                        }
                        .controlSize(.small)
                    }
                    .padding(Theme.Spacing.sm)
                    .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
                }

                // 2. Status Hero Banner
                statusHeroSection

                if let verification = coordinator.recoveryVerification {
                    RecoveryVerificationBanner(
                        verification: verification,
                        onRetry: { coordinator.retryRecoveryVerification() },
                        onDismiss: { coordinator.dismissRecoveryVerification() }
                    )
                }

                // 3. Key Vitals Row (Speed & Connection Reliability)
                keyVitalsSection

                // 4. What Should Work (Suitability Strip)
                suitabilityStripSection

                // 5. Connection Path Panel
                let threeTierHealth = threeTierRouteHealth
                let hopInspectors = buildHopInspectors(health: threeTierHealth)
                DashboardRouteView(
                    wifiSignalText: wifiSignalText,
                    wifiSignalDetail: wifiSignalDetail,
                    wifiSignalTint: wifiSignalTint,
                    wifiPHY: currentRunResult?.snapshot.wifi?.phy,
                    wifiSNR: currentRunResult?.snapshot.wifi?.snr.map { "\($0) dB" },
                    macIP: macIPString,
                    routerPingText: routerPingText,
                    routerPingTint: routerPingTint,
                    routerWarn: routeWarning.routerWarn,
                    routerIP: routerGatewayIP ?? "—",
                    routerLossText: routerLossText,
                    routerJitterText: routerJitterText,
                    routerLoadedDelta: currentRunResult?.snapshot.bufferbloat.gwDeltaMs.map { String(format: "+%.0f ms", $0) },
                    internetPingText: internetPingText,
                    internetPingTint: internetPingTint,
                    internetWarn: routeWarning.internetWarn,
                    countryFlag: countryFlagEmoji,
                    countryName: countryNameString,
                    ispName: ispNameText,
                    internetLossText: internetLossText,
                    internetJitterText: internetJitterText,
                    internetLoadedDelta: currentRunResult?.snapshot.bufferbloat.inetDeltaMs.map { String(format: "+%.0f ms", $0) },
                    bandChannelText: bandChannelText,
                    vpnActive: vpnActive,
                    vpnKnown: !isMonitoringPaused && !coordinator.latestSampleIsStale && (coordinator.liveSample != nil || coordinator.freshNetworkRunSnapshot != nil),
                    vpnUnknownText: vpnUnknownText,
                    vpnProvider: vpnProviderName,
                    publicIP: publicIPString,
                    pingTarget: pingTargetString,
                    pingTargetAlt: pingTargetAltString,
                    culpritHop: routeWarning.culpritHop,
                    routerAdminURL: routerAdminURL,
                    routerAdminAvailable: coordinator.routerAdminAvailable,
                    internetDetailText: internetDetailText,
                    routerDetailText: routerDetailText,
                    isCritical: isStageCritical,
                    isWiFi: isConnectedToWiFi,
                    macStatusGood: routeWarning.macStatusGood,
                    isWifiLaggy: routeWarning.isWifiLaggy,
                    linkDown: linkDown,
                    cadenceText: routeCadenceText,
                    macSeverity: threeTierHealth.mac,
                    routerSeverity: threeTierHealth.router,
                    internetSeverity: threeTierHealth.internet,
                    wifiLegPill: threeTierHealth.wifiLegPill,
                    macInspector: hopInspectors.mac,
                    routerInspector: hopInspectors.router,
                    internetInspector: hopInspectors.internet
                )

                // 6. Main 2-Column Dashboard Grid (Ping Chart, Findings & Recent Activity vs Graded Check Details)
                HStack(alignment: .top, spacing: 16) {
                    VStack(spacing: 16) {
                        DashboardLiveChartPanel(
                            samples: coordinator.currentSamples,
                            selectedWindowMinutes: $chartWindowMinutes,
                            isBursting: coordinator.monitor.isBursting,
                            burstUntil: coordinator.monitor.burstUntil,
                            onToggleBurst: {
                                if coordinator.monitor.isBursting {
                                    coordinator.monitor.endBurst()
                                } else {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        chartWindowMinutes = 15
                                    }
                                    coordinator.monitor.beginBurst(
                                        interval: Defaults.latencyTestInterval,
                                        duration: Defaults.latencyTestDuration
                                    )
                                }
                            }
                        )

                        DashboardFindingsPanel(
                            checkTime: checkTimeSubtitle,
                            findings: activeFindings,
                            emptyState: findingsEmptyState,
                            outcome: coordinator.repairOutcome,
                            repairsBusy: coordinator.isRepairing || coordinator.isScanning,
                            onRepair: { item, repair in
                                coordinator.runRepair(repair, forRule: item.ruleID ?? "")
                            },
                            onDismissOutcome: { coordinator.dismissRepairOutcome() }
                        )

                        DashboardRecentActivityPanel(
                            events: ActivityEntry.fold(coordinator.currentNetworkEvents),
                            onOpenActivity: { openActivity() }
                        )
                    }
                    .frame(maxWidth: .infinity)

                    DashboardCheckTable(
                        checkSubtitle: lastCheckedCaption ?? "Awaiting check",
                        hasSavedResult: currentRunResult != nil,
                        networkSSID: currentNetworkName,
                        vpnActive: vpnActive,
                        rows: checkTableRows
                    )
                    .frame(maxWidth: .infinity)
                }

                // 7. Deep Configuration & Telemetry Grid (Network Details & Technical Details Side-by-Side)
                HStack(alignment: .top, spacing: 16) {
                    DashboardNetworkDetailsPanel(
                        interface: interfaceDetailText,
                        publicCountry: publicCountryDetailText,
                        localIP: macIPString,
                        publicIP: linkDown ? NoLinkCopy.unknownValue : (publicIPString ?? "Checking…"),
                        gatewayIP: routerGatewayIP ?? "—",
                        ispName: ispNameText,
                        dnsServer: dnsServerText,
                        vpnName: vpnDetailText,
                        wifiSecurity: wifiSecurityText,
                        connectionCost: connectionCostText,
                        routerAdminURL: routerAdminURL,
                        routerAdminAvailable: coordinator.routerAdminAvailable,
                        onOpenNetworkSettings: {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.Network-Settings.extension") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    )
                    .frame(maxWidth: .infinity)

                    DashboardTechnicalPanel(
                        tracerouteHops: currentRunResult.flatMap { $0.snapshot.traceroute.hops.isEmpty ? nil : $0.snapshot.traceroute.hops.count },
                        isIPv6: currentRunResult?.snapshot.measuredIPv6,
                        isDoubleNAT: currentRunResult?.snapshot.measuredDoubleNAT,
                        wifiBandChannel: bandChannelText,
                        wifiSignal: currentRunResult?.snapshot.wifi?.rssi.map { "\($0) dBm" } ?? "—",
                        wifiNoise: currentRunResult?.snapshot.wifi?.noise.map { "\($0) dBm" } ?? "—",
                        wifiSNR: currentRunResult?.snapshot.wifi?.snr.map { "\($0) dB" },
                        dhcpRemaining: dhcpRemainingText,
                        ipConflict: currentRunResult?.snapshot.measuredIPConflict,
                        neighborCount: currentRunResult?.snapshot.wifiScan?.neighbourCount,
                        loadedRTT: loadedRTTText,
                        appVersion: AppVersion.display,
                        onViewRawJSON: { showRawJSONSheet = true },
                        onCopyRedacted: { copyShareableReport() },
                        onSaveMarkdown: { saveMarkdownReport() },
                        canShare: coordinator.supportsShare,
                        canViewRawJSON: currentRunResult?.rawJSON != nil
                    )
                    .frame(maxWidth: .infinity)
                }
                .fixedSize(horizontal: false, vertical: true)

                // 8. Dashboard Footer
                DashboardFooterView()
            }
            .padding(24)
        }
        .background(Theme.ColorToken.detailBackground)
        .sheet(isPresented: $showRawJSONSheet) {
            rawJSONSheet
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
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            coordinator.refreshLocationState()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            coordinator.refreshLocationState()
        }
    }

    // MARK: - Status Hero Section

    private var stage: StageResolver.Stage {
        coordinator.currentStage(monitoringEnabled: appSettings.monitoringEnabled)
    }

    @ViewBuilder
    private var statusHeroSection: some View {
        switch stage {
        case .healthy:
            DashboardStatusHeroView(
                iconName: "checkmark.circle.fill",
                iconTint: Theme.ColorToken.green,
                iconBackground: Theme.ColorToken.greenWash,
                headline: "All good — watching",
                subtitle: "Network is responsive with zero packet loss and low jitter to your router and the internet.",
                statusPillText: "All systems nominal",
                statusPillTint: Theme.ColorToken.green,
                statusPillBackground: Theme.ColorToken.greenWash
            )
        case .degraded(let deg):
            DashboardStatusHeroView(
                iconName: deg.isCritical ? "exclamationmark.triangle.fill" : "exclamationmark.triangle",
                iconTint: deg.isCritical ? Theme.ColorToken.red : Theme.ColorToken.amber,
                iconBackground: deg.isCritical ? Theme.ColorToken.redWash : Theme.ColorToken.amberWash,
                headline: deg.headline,
                subtitle: deg.subtitle,
                statusPillText: deg.isCritical ? "Critical issue" : "Issue detected",
                statusPillTint: deg.isCritical ? Theme.ColorToken.red : Theme.ColorToken.amber,
                statusPillBackground: deg.isCritical ? Theme.ColorToken.redWash : Theme.ColorToken.amberWash,
                detectedTime: "Live"
            )
        case .resolved(let res):
            DashboardStatusHeroView(
                iconName: res.icon,
                iconTint: Theme.ColorToken.green,
                iconBackground: Theme.ColorToken.greenWash,
                headline: res.title,
                subtitle: res.message,
                statusPillText: "Resolved",
                statusPillTint: Theme.ColorToken.green,
                statusPillBackground: Theme.ColorToken.greenWash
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

            DashboardStatusHeroView(
                iconName: isPortal ? "lock.shield" : NoLinkCopy.icon,
                iconTint: isPortal ? Theme.ColorToken.amber : Theme.ColorToken.red,
                iconBackground: isPortal ? Theme.ColorToken.amberWash : Theme.ColorToken.redWash,
                headline: headline,
                subtitle: subtitle,
                statusPillText: isPortal ? "Sign-in required" : "Offline",
                statusPillTint: isPortal ? Theme.ColorToken.amber : Theme.ColorToken.red,
                statusPillBackground: isPortal ? Theme.ColorToken.amberWash : Theme.ColorToken.redWash,
                detectedTime: "Live",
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
            if isCaptivePortal {
                let portalSubtitle: String = {
                    var text = "This network requires you to sign in before you can access the internet."
                    if coordinator.hasCustomDNS {
                        text += "\nCustom DNS is configured; if the portal doesn't open, your custom DNS may be blocking it."
                    }
                    return text
                }()
                DashboardStatusHeroView(
                    iconName: "lock.shield",
                    iconTint: Theme.ColorToken.amber,
                    iconBackground: Theme.ColorToken.amberWash,
                    headline: coordinator.wifiDisplayName.map { "Sign in to \($0)" } ?? "Sign in to Wi-Fi network",
                    subtitle: portalSubtitle,
                    statusPillText: "Sign-in required",
                    statusPillTint: Theme.ColorToken.amber,
                    statusPillBackground: Theme.ColorToken.amberWash,
                    actionTitle: "Open Sign-In Page",
                    onAction: { coordinator.openPortalPage() }
                )
            } else {
                DashboardStatusHeroView(
                    iconName: isCritical ? "exclamationmark.triangle.fill" : "exclamationmark.triangle",
                    iconTint: isCritical ? Theme.ColorToken.red : Theme.ColorToken.amber,
                    iconBackground: isCritical ? Theme.ColorToken.redWash : Theme.ColorToken.amberWash,
                    headline: isCritical ? "Connection is unstable" : "Connection needs attention",
                    subtitle: coordinator.headline.isEmpty
                        ? "Replies are being lost from your router or internet. Calls may cut out."
                        : coordinator.headline,
                    statusPillText: isCritical ? "Connection unstable" : "Needs attention",
                    statusPillTint: isCritical ? Theme.ColorToken.red : Theme.ColorToken.amber,
                    statusPillBackground: isCritical ? Theme.ColorToken.redWash : Theme.ColorToken.amberWash,
                    detectedTime: "Monitoring"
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

            DashboardStatusHeroView(
                iconName: isCaptive ? "lock.shield" : (isCritical ? "exclamationmark.triangle.fill" : "exclamationmark.triangle"),
                iconTint: isCaptive ? Theme.ColorToken.amber : (isCritical ? Theme.ColorToken.red : Theme.ColorToken.amber),
                iconBackground: isCaptive ? Theme.ColorToken.amberWash : (isCritical ? Theme.ColorToken.redWash : Theme.ColorToken.amberWash),
                headline: isCaptive ? (coordinator.wifiDisplayName.map { "Sign in to \($0)" } ?? "Sign in to Wi-Fi network") : alert.title,
                subtitle: alertSubtitle,
                statusPillText: isCaptive ? "Sign-in required" : (isCritical ? "Critical alert" : "Active alert"),
                statusPillTint: isCaptive ? Theme.ColorToken.amber : (isCritical ? Theme.ColorToken.red : Theme.ColorToken.amber),
                statusPillBackground: isCaptive ? Theme.ColorToken.amberWash : (isCritical ? Theme.ColorToken.redWash : Theme.ColorToken.amberWash),
                detectedTime: "Detected \(RelativeTime.string(from: alert.raisedAt))",
                actionTitle: isCaptive ? "Open Sign-In Page" : (isRouter && routerAdminURL != nil ? "Open Router Admin Page" : nil),
                onAction: isCaptive ? {
                    coordinator.openPortalPage()
                } : (isRouter && routerAdminURL != nil ? {
                    if let url = routerAdminURL {
                        NSWorkspace.shared.open(url)
                    }
                } : nil)
            )
        case .testing:
            DashboardCheckProgressHeroView(
                headline: coordinator.isSpeedTestOnly ? "Running speed test" : "Running full check",
                eyebrow: coordinator.isSpeedTestOnly ? "Speed test" : "Diagnostic check",
                snapshot: ScanProgressSummary.snapshot(
                    from: coordinator.progress,
                    isWiFi: isConnectedToWiFi,
                    isSpeedTestOnly: coordinator.isSpeedTestOnly
                ),
                progress: coordinator.progress,
                showPhaseDetailsToggle: !coordinator.isSpeedTestOnly,
                onCancel: { coordinator.cancelScan() }
            )
        case .arrived:
            DashboardCheckProgressHeroView(
                headline: coordinator.wifiDisplayName ?? "Checking new network",
                eyebrow: coordinator.wifiDisplayName != nil ? "New network check" : nil,
                snapshot: ScanProgressSummary.snapshot(
                    from: coordinator.progress,
                    isWiFi: isConnectedToWiFi,
                    isSpeedTestOnly: false
                ),
                progress: coordinator.progress,
                showPhaseDetailsToggle: true,
                onCancel: { coordinator.cancelScan() }
            )
        case .notReporting:
            // The monitor's process is up and its last line is old (a hung
            // probe). Not green, not a fault: the app cannot say.
            DashboardStatusHeroView(
                iconName: "exclamationmark.triangle",
                iconTint: Theme.ColorToken.amber,
                iconBackground: Theme.ColorToken.amberWash,
                headline: StaleSampleCopy.headline,
                subtitle: StaleSampleCopy.subtitle,
                statusPillText: "Not reporting",
                statusPillTint: Theme.ColorToken.amber,
                statusPillBackground: Theme.ColorToken.amberWash,
                detectedTime: "No recent reading",
                actionTitle: "Restart Monitor",
                onAction: { coordinator.monitor.restart() }
            )
        case .checking:
            let hasLiveReading = coordinator.liveSample != nil
            let isNewNetworkSettling = hasLiveReading
                && coordinator.isSettling
                && coordinator.arrivalState == .unchecked
                && Defaults.scanOnNewNetwork
            DashboardStatusHeroView(
                iconName: "circle.dashed",
                iconTint: Theme.ColorToken.blue,
                iconBackground: Theme.ColorToken.blueWash,
                headline: isNewNetworkSettling
                    ? (coordinator.wifiDisplayName.map { "Connected to \($0)" } ?? "Connected to new network")
                    : (hasLiveReading && coordinator.isSettling ? "Stabilizing connection…" : "Checking connection…"),
                subtitle: isNewNetworkSettling
                    ? "Stabilizing connection before running initial check…"
                    : (hasLiveReading && coordinator.isSettling
                       ? (coordinator.wifiDisplayName.map { "Confirming steady readings on \($0)" } ?? "Confirming steady router and internet readings")
                       : "Waiting for a live router and internet reading…")
            )
        case .paused(let reason):
            let friendlyReason: String = {
                guard let reason, !reason.isEmpty, reason.lowercased() != "user" else {
                    return "Live background checks are paused. Resume monitoring to watch your connection."
                }
                return "Monitoring is paused (\(reason))."
            }()
            DashboardStatusHeroView(
                iconName: "pause.circle.fill",
                iconTint: Theme.ColorToken.muted,
                iconBackground: Theme.ColorToken.neutralWash,
                headline: "Monitoring is paused",
                subtitle: friendlyReason,
                actionTitle: !appSettings.monitoringEnabled ? "Resume Monitoring" : nil,
                onAction: !appSettings.monitoringEnabled ? {
                    appSettings.monitoringEnabled = true
                    coordinator.setMonitoring(enabled: true)
                } : nil
            )
        case .skewed(let msg):
            DashboardStatusHeroView(
                iconName: "exclamationmark.triangle.fill",
                iconTint: Theme.ColorToken.amber,
                iconBackground: Theme.ColorToken.amberWash,
                headline: "Hopwatch needs attention",
                subtitle: msg
            )
        }
    }

    private var quietLine: String {
        var parts: [String] = []
        // Scoped to the network the Mac is on, but not capped at 24 h: a
        // quiet two days is exactly what this line should say, and another
        // network's event must never reset it.
        if let since = NetworkEvent.timeSinceLast(coordinator.currentNetworkEvents(withinHours: nil), now: .now) {
            if since < 60 {
                parts.append("Nothing has changed in under a minute")
            } else {
                let f = DateComponentsFormatter()
                f.allowedUnits = since >= 86_400 ? [.day, .hour]
                    : since >= 3600 ? [.hour, .minute] : [.minute]
                f.unitsStyle = .abbreviated
                if let s = f.string(from: since) {
                    parts.append("Nothing has changed in \(s)")
                }
            }
        } else {
            parts.append("Watching for changes")
        }
        if let name = coordinator.wifiDisplayName ?? currentNetworkName { parts.append("on \(name)") }
        return parts.joined(separator: " · ")
    }

    // MARK: - Key Vitals Section

    private var reliabilityDisplay: (outages: String, downtime: String, longest: String, summary: String) {
        let avail = coordinator.liveAvailability
        if linkDown && avail.outages == 0 {
            let offlineS = coordinator.liveSample?.link.offline?.downDurationS
                ?? coordinator.monitor.latest?.link.offline?.downDurationS
                ?? 0
            let formatted = AvailabilityEngine.formatSeconds(max(0, offlineS))
            return (
                outages: "Offline now",
                downtime: offlineS > 0 ? formatted : "—",
                longest: offlineS > 0 ? formatted : "—",
                summary: "No active network connection"
            )
        }
        return (
            outages: avail.outageCountText,
            downtime: avail.totalDowntimeText,
            longest: avail.longestOutageText,
            summary: avail.observationSummary
        )
    }

    private var routeCadenceText: String {
        if linkDown { return "Offline · no active link" }
        if isMonitoringPaused { return "Monitoring paused" }
        if coordinator.latestSampleIsStale { return "Not reporting" }
        if coordinator.isScanning && !coordinator.isBackgroundInvestigating { return "Paused during check" }
        return "Live readings · loss over the last 60 seconds"
    }

    private var suitabilityStatusLabel: String {
        if linkDown { return "Offline" }
        if isMonitoringPaused { return "Monitoring paused" }
        if coordinator.latestSampleIsStale { return "Not reporting" }
        if coordinator.isScanning && !coordinator.isBackgroundInvestigating { return "Paused during check" }
        return "Updated continuously"
    }

    private var keyVitalsSection: some View {
        let rel = reliabilityDisplay
        return ViewThatFits(in: .horizontal) {
            HStack(alignment: .top, spacing: 16) {
                DashboardSpeedCard(
                    downMbps: speedValues.down,
                    upMbps: speedValues.up,
                    testedMeta: lastSpeedMetaText,
                    isScanning: coordinator.isScanning && !coordinator.isBackgroundInvestigating,
                    isSpeedTesting: coordinator.isSpeedTesting,
                    isSpeedTestOnly: coordinator.isSpeedTestOnly,
                    isLinkDown: linkDown,
                    isCaptivePortal: isCaptivePortal,
                    speedProgress: coordinator.progress.speed,
                    onRunSpeedTest: { coordinator.runSpeedTest(reason: "speed test requested") },
                    onCancelSpeedTest: { coordinator.cancelScan() }
                )
                .frame(maxWidth: .infinity)

                DashboardReliabilityCard(
                    observationSummary: rel.summary,
                    outageCount: rel.outages,
                    totalDowntime: rel.downtime,
                    longestOutage: rel.longest
                )
                .frame(maxWidth: .infinity)
            }
            .fixedSize(horizontal: false, vertical: true)

            VStack(spacing: 16) {
                DashboardSpeedCard(
                    downMbps: speedValues.down,
                    upMbps: speedValues.up,
                    testedMeta: lastSpeedMetaText,
                    isScanning: coordinator.isScanning && !coordinator.isBackgroundInvestigating,
                    isSpeedTesting: coordinator.isSpeedTesting,
                    isSpeedTestOnly: coordinator.isSpeedTestOnly,
                    isLinkDown: linkDown,
                    isCaptivePortal: isCaptivePortal,
                    speedProgress: coordinator.progress.speed,
                    onRunSpeedTest: { coordinator.runSpeedTest(reason: "speed test requested") },
                    onCancelSpeedTest: { coordinator.cancelScan() }
                )

                DashboardReliabilityCard(
                    observationSummary: rel.summary,
                    outageCount: rel.outages,
                    totalDowntime: rel.downtime,
                    longestOutage: rel.longest
                )
            }
        }
    }

    // MARK: - Suitability Strip Section

    private var suitabilityStripSection: some View {
        DashboardSuitabilityStrip(
            items: suitabilityItems,
            subtitle: checkTimeSubtitle,
            statusLabel: suitabilityStatusLabel
        )
    }

    private var suitabilityItems: [SuitabilityEngine.Item] {
        coordinator.currentSuitabilityItems
    }

    // MARK: - Findings Computation

    private var findingsEmptyState: DashboardFindingsPanel.EmptyState {
        if (!coordinator.isScanning || coordinator.isBackgroundInvestigating),
           let live = coordinator.liveSample,
           live.status.measurement == "measured",
           live.gateway.rttAvgMs != nil,
           live.internet.rttAvgMs != nil || live.tcp.anyOk == true {
            return .liveClear
        }
        return currentRunResult == nil ? .awaiting : .savedClear
    }

    private var activeFindings: [DashboardFindingsPanel.FindingItem] {
        var items: [DashboardFindingsPanel.FindingItem] = []

        let catalog = coordinator.rulesCatalog.catalog
        let liveRules = coordinator.liveSample?.status.rules ?? []
        let liveRuleSet = Set(liveRules)
        var seenRuleIDs: Set<String> = []

        // From current network's latest diagnostic report. When live monitoring
        // is active, drop monitor-scoped rules that have since cleared live so
        // resolved outages don't linger, while preserving scan-only findings
        // (e.g. bufferbloat, path MTU, Wi-Fi channel interference).
        if let diags = currentRunResult?.snapshot.diagnosis {
            let hasLiveMonitor = coordinator.liveSample != nil
            for (idx, diag) in diags.enumerated() {
                if hasLiveMonitor, let ruleID = diag.rule {
                    if HopwatchCoordinator.isMonitoredRule(ruleID, catalog: catalog) && !liveRuleSet.contains(ruleID) {
                        continue
                    }
                }
                let isWarn = diag.severity == "warn" || diag.severity == "critical"
                let rule = diag.rule.flatMap { catalog?[$0] }
                let advice = rule?.fix ?? rule?.fixAway ?? diag.action?.label ?? diag.action?.hint
                // Buttons only for the network you are on now: see
                // `repairsAreCurrent` for why a stored report never gets any.
                let repairs = coordinator.repairsAreCurrent(forRule: diag.rule)
                    ? (diag.repairs ?? []) : []
                if let ruleID = diag.rule { seenRuleIDs.insert(ruleID) }
                items.append(.init(
                    id: "diag-\(idx)-\(diag.summary)",
                    title: diag.summary,
                    explanation: "",
                    nextStep: advice,
                    isWarning: isWarn,
                    ruleID: diag.rule,
                    repairs: repairs
                ))
            }
        }

        // Also incorporate any active alerts
        for alert in coordinator.alerts.activeSorted {
            for r in alert.rules { seenRuleIDs.insert(r) }
            if !items.contains(where: { $0.title == alert.title }) {
                let rank = alert.rules.map(coordinator.severityRank(forRuleID:)).max() ?? 0
                let isWarn = rank >= 2
                items.append(.init(
                    id: "alert-\(alert.id)",
                    title: alert.title,
                    explanation: alert.body,
                    nextStep: "Run a full check to investigate root cause.",
                    isWarning: isWarn,
                    ruleID: alert.rules.first
                ))
            }
        }

        // Surface live monitor-detected issues (e.g. W4, L2, D1) that haven't yet
        // crossed an alert dwell or produced a full-scan diagnosis, so Findings
        // never contradicts a degraded Hero banner with "No active issues detected".
        let informationalFallbackRules: Set<String> = ["VPN-1", "FW-1", "PX-1", "DH-2", "W3", "W6", "TCP-1", "ICMP-1"]
        for ruleID in liveRules where !seenRuleIDs.contains(ruleID) {
            let rule = catalog?[ruleID]
            if let sev = rule?.severity {
                if sev == "info" && ruleID != "AV-2" { continue }
            } else if informationalFallbackRules.contains(ruleID) {
                continue
            }
            let fallback = PlainEnglishTranslator.translate(ruleId: ruleID)
            let title = rule?.title ?? fallback.title
            let explanation = rule?.blurb ?? fallback.explanation
            let advice = rule?.fix ?? rule?.fixAway ?? fallback.action
            let isWarn = rule.map { $0.severity == "warn" || $0.severity == "critical" } ?? true
            seenRuleIDs.insert(ruleID)
            items.append(.init(
                id: "live-\(ruleID)",
                title: title,
                explanation: explanation,
                nextStep: advice,
                isWarning: isWarn,
                ruleID: ruleID
            ))
        }

        // When live telemetry degrades everyday activities (e.g. residual 10%
        // rolling-window loss or high jitter) without a CLI rule firing, keep
        // Findings aligned with the degraded Hero banner instead of claiming
        // "No active issues detected".
        if items.isEmpty, let deg = coordinator.currentDegradedExperience {
            items.append(.init(
                id: "live-degraded-\(deg.headline)",
                title: deg.headline,
                explanation: deg.subtitle,
                nextStep: "Keep watching as the window settles, or run a full check to isolate the affected hop.",
                isWarning: true
            ))
        }

        return items
    }

    // MARK: - Check Table Computation

    private var checkTableRows: [DashboardCheckTable.Row] {
        let snap = currentRunResult?.snapshot
        let freshSnap = coordinator.freshNetworkRunSnapshot
        let mem = currentNetworkMemory

        var rows: [DashboardCheckTable.Row] = []

        let gwRtt = coordinator.liveSample?.gateway.rttAvgMs ?? freshSnap?.gateway.rttAvgMs
        let measuredGwLoss = coordinator.liveSample?.gateway.lossPct ?? freshSnap?.gateway.lossPct
        let gwLoss = measuredGwLoss ?? 0
        let isRoamBlip = coordinator.hasRecentRoam && gwLoss < 10.0
        let inetRtt = coordinator.liveSample?.internet.rttAvgMs ?? freshSnap?.internetLatency.rttAvgMs
        let measuredJitter = coordinator.currentJitter ?? freshSnap?.internetLatency.rttJitterMs
        let measuredInetLoss = coordinator.liveSample?.internet.lossPct ?? freshSnap?.internetLatency.lossPct
        let loss1 = measuredInetLoss ?? 0
        // Do not mix a live primary loss reading with a historical full-scan alternate reading.
        let measuredInetLossAlt: Double? = coordinator.liveSample != nil
            ? coordinator.liveSample?.internet.lossPctAlt
            : freshSnap?.internetLatency.lossPctAlt
        let rssi = resolvedRSSI
        let txRate: Int? = coordinator.liveSample?.wifi?.txRate ?? freshSnap?.wifi?.txRate.flatMap { Int($0) }
        let snr = snap?.wifi?.snr
        let noise = snap?.wifi?.noise
        let channel = coordinator.liveSample?.wifi?.channel
            ?? snap?.wifi?.channel
            ?? snap?.wifiScan?.currentChannel

        let isFilteredGateway = coordinator.lossFiltering.gatewayLeg || lossFiltering.gatewayLeg
        let isFilteredInternet = coordinator.lossFiltering.internetLeg || lossFiltering.internetLeg

        // The cutoffs in this table are the CLI's (lib/thresholds.sh, mirrored in
        // `SuitabilityEngine.Cutoff` and `HopAttributionResolver.weakWifiSignalDBm`):
        // a row never turns amber or red over a number the CLI does not call a
        // finding. Where the CLI has no verdict at all (latency, noise, absolute
        // speed) the row shows the value with a neutral badge.
        // 1. Jitter (Matching user mockup)
        let (jitterMeasured, jitterBadge, jitterIsWarning, jitterIsGood): (String, DashboardCheckTable.GradeBadge, Bool, Bool) = {
            guard let j = measuredJitter else {
                return ("Measuring…", .init(label: "Measuring", tone: .neutral), false, false)
            }
            let overCutoff = j >= SuitabilityEngine.Cutoff.jitterWarnMs
            let b: DashboardCheckTable.GradeBadge = overCutoff
                ? .init(label: "Degraded", tone: .warn)
                : .init(label: "Good", tone: .good)
            return ("\(Int(round(j))) ms", b, overCutoff, !overCutoff)
        }()
        let jitterUsual = mem?.typicalGatewayJitterMs.map { String(format: "%.1f ms", $0) } ?? "—"
        rows.append(.init(
            id: "jitter",
            icon: "waveform.path",
            label: "Jitter",
            measured: jitterMeasured,
            subvalue: nil,
            usual: jitterUsual,
            badge: jitterBadge,
            isWarning: jitterIsWarning,
            isGood: jitterIsGood
        ))

        // 2. Packet loss to router (Matching user mockup)
        let gatewayRuleFiring = ["G1", "G2", "G3"].contains { firedRules.contains($0) }
        let isGwRateLimited = !isFilteredGateway && !isRoamBlip && !gatewayRuleFiring
            && EffectiveLoss.isIsolatedGatewayRateLimit(
                gatewayLoss: measuredGwLoss,
                internetLoss: measuredInetLoss,
                gatewayFiltered: isFilteredGateway
            )
        let gwRecovering = !isFilteredGateway && !isRoamBlip && !isGwRateLimited
            && EffectiveLoss.isRecovering(
                windowLoss: measuredGwLoss,
                lastProbeLoss: coordinator.liveSample?.gateway.lastProbeLossPct
            )
        let gwLossBadge: DashboardCheckTable.GradeBadge = {
            if isFilteredGateway {
                return .init(label: "Declined by router", tone: .neutral)
            } else if isRoamBlip {
                return .init(label: "Roamed", tone: .good)
            } else if isGwRateLimited {
                return .init(label: "Good", tone: .good)
            } else if gwLoss >= SuitabilityEngine.Cutoff.lossCritPct {
                return .init(label: "Unstable", tone: .critical)
            } else if gwLoss >= SuitabilityEngine.Cutoff.lossWarnPct {
                return .init(label: "Degraded", tone: .warn)
            } else {
                return .init(label: "Good", tone: .good)
            }
        }()
        let gwLossSubvalue: String? = {
            if isGwRateLimited && gwLoss >= 1.0 {
                return "\(LossFormatter.formatPct(gwLoss)) ping rate-limited (internet clean)"
            }
            if gwRecovering {
                return "0% last probe · clearing"
            }
            return nil
        }()
        rows.append(.init(
            id: "gw-loss",
            icon: isFilteredGateway ? "slash.circle" : ((!isRoamBlip && !isGwRateLimited && gwLoss >= SuitabilityEngine.Cutoff.lossWarnPct) ? "exclamationmark.triangle.fill" : "network"),
            label: "Packet loss to router",
            measured: isFilteredGateway ? "Blocked" : (isGwRateLimited ? "0%" : LossFormatter.formatPct(gwLoss)),
            subvalue: gwLossSubvalue,
            usual: "0%",
            badge: gwLossBadge,
            isWarning: !isFilteredGateway && !isRoamBlip && !isGwRateLimited && gwLoss >= SuitabilityEngine.Cutoff.lossWarnPct,
            isGood: isFilteredGateway || isRoamBlip || isGwRateLimited || gwLoss < 1.0
        ))

        // 3. Wi-Fi channel (Matching user mockup)
        if isConnectedToWiFi {
            rows.append(DashboardCheckEvidence.wifiChannel(snapshot: snap, channel: channel, fallbackChannel: bandChannelText))
        }

        // 4. Signal (Matching user mockup)
        let netID = coordinator.confirmedNetworkID ?? snap?.network.id
        let rssiUsual = netID.flatMap { coordinator.history.median(metric: "wifi_rssi_dbm", networkID: $0) }
            .map { "\(Int(round($0))) dBm" } ?? "—"
        let snrUsual = netID.flatMap { coordinator.history.median(metric: "wifi_snr_db", networkID: $0) }
            .map { "\(Int(round($0))) dB" } ?? "—"

        if isConnectedToWiFi {
            // One verdict drives the badge, the icon and the colour. "Weak" is
            // exactly where the CLI's W1 fires (below -75 dBm) and it is a
            // warning there, so it is never red; the band above it ("Fair") is
            // not a finding and is neither amber nor green.
            let hasW4 = firedRules.contains("W4")
            let weakCutoff = HopAttributionResolver.weakWifiSignalDBm
            let signalBadge: DashboardCheckTable.GradeBadge = {
                if hasW4 { return .init(label: "Slow TX rate", tone: .warn) }
                guard let r = rssi else { return .init(label: "Good", tone: .good) }
                if r >= -55 { return .init(label: "Excellent", tone: .good) }
                if r >= -68 { return .init(label: "Good", tone: .good) }
                if r >= weakCutoff { return .init(label: "Fair", tone: .neutral) }
                return .init(label: "Weak", tone: .warn)
            }()
            rows.append(.init(
                id: "wifi-signal",
                icon: "wifi",
                label: "Signal",
                measured: rssi.map { "\($0) dBm" } ?? "Connected",
                subvalue: txRate.map { "\($0) Mbps TX" },
                usual: rssiUsual,
                badge: signalBadge,
                isWarning: hasW4 || (rssi != nil && rssi! < weakCutoff),
                isGood: !hasW4 && rssi != nil && rssi! >= -68
            ))
        }

        // 5. Noise (Matching user mockup)
        if isConnectedToWiFi, let n = noise {
            // The CLI judges interference through SNR (W2), not noise alone, so
            // an elevated noise floor is shown but never raised as a warning.
            let noiseBadge = DashboardCheckTable.GradeBadge(
                label: n <= -85 ? "Good" : "Elevated",
                tone: n <= -85 ? .good : .neutral
            )
            rows.append(.init(
                id: "wifi-noise",
                icon: "waveform.badge.magnifyingglass",
                label: "Noise",
                measured: "\(n) dBm",
                subvalue: nil,
                usual: "—",
                badge: noiseBadge,
                isWarning: false,
                isGood: n <= -85
            ))
        }

        // 6. SNR (Matching user mockup)
        if isConnectedToWiFi, let s = snr {
            // W2 fires strictly below the CLI's SNR cutoff and is a warning.
            let snrIsLow = s < SuitabilityEngine.Cutoff.snrLowDb
            let snrBadge: DashboardCheckTable.GradeBadge = snrIsLow
                ? .init(label: "Low", tone: .warn)
                : .init(label: "Good", tone: .good)
            rows.append(.init(
                id: "wifi-snr",
                icon: "chart.bar.fill",
                label: "SNR",
                measured: "\(s) dB",
                subvalue: nil,
                usual: snrUsual,
                badge: snrBadge,
                isWarning: snrIsLow,
                isGood: !snrIsLow
            ))
        }

        // 7. Router Ping
        let gwUsual = mem?.typicalGatewayLatencyMs.map { String(format: "%.1f ms", $0) } ?? "—"
        let gwPingBadge: DashboardCheckTable.GradeBadge = {
            if isFilteredGateway {
                return .init(label: "Blocked", tone: .neutral)
            }
            guard gwRtt != nil else { return .init(label: "—", tone: .neutral) }
            // The CLI has no latency-only rule: the value is shown, not graded.
            return .init(label: "Measured", tone: .neutral)
        }()
        rows.append(.init(
            id: "router",
            icon: isFilteredGateway ? "slash.circle" : "network",
            label: "Router latency",
            measured: isFilteredGateway ? "Blocked" : (gwRtt != nil ? "\(Int(round(gwRtt!))) ms" : "—"),
            subvalue: nil,
            usual: gwUsual,
            badge: gwPingBadge,
            isWarning: false,
            isGood: !isFilteredGateway && gwRtt != nil
        ))

        // 8. Internet Ping
        let inetUsual = mem?.typicalInternetLatencyMs.map { String(format: "%.1f ms", $0) } ?? "—"
        let inetPingBadge: DashboardCheckTable.GradeBadge = {
            if isFilteredInternet {
                return .init(label: "TCP ok", tone: .good)
            }
            guard inetRtt != nil else { return .init(label: "—", tone: .neutral) }
            // The CLI has no latency-only rule: the value is shown, not graded.
            return .init(label: "Measured", tone: .neutral)
        }()
        rows.append(.init(
            id: "internet",
            icon: "globe",
            label: "Internet latency",
            measured: isFilteredInternet ? "TCP ok" : (inetRtt != nil ? "\(Int(round(inetRtt!))) ms" : "—"),
            subvalue: nil,
            usual: inetUsual,
            badge: inetPingBadge,
            isWarning: false,
            isGood: isFilteredInternet || inetRtt != nil
        ))

        // 9. Internet packet loss
        let lossText: String = {
            if isFilteredInternet { return "Filtered (TCP ok)" }
            if let loss2 = measuredInetLossAlt {
                return "\(LossFormatter.formatPct(loss1)) / \(LossFormatter.formatPct(loss2))"
            }
            return LossFormatter.formatPct(loss1)
        }()
        let inetRecovering = !isFilteredInternet
            && EffectiveLoss.isRecovering(
                windowLoss: measuredInetLoss,
                lastProbeLoss: coordinator.liveSample?.internet.lastProbeLossPct
            )
        let lossBadge: DashboardCheckTable.GradeBadge = {
            if isFilteredInternet {
                return .init(label: "Filtered", tone: .neutral)
            }
            if loss1 >= SuitabilityEngine.Cutoff.lossCritPct { return .init(label: "Unstable", tone: .critical) }
            if loss1 >= SuitabilityEngine.Cutoff.lossWarnPct { return .init(label: "Degraded", tone: .warn) }
            if loss1 > 0 { return .init(label: "Minor", tone: .neutral) }
            return .init(label: "Good", tone: .good)
        }()
        rows.append(.init(
            id: "loss",
            icon: (!isFilteredInternet && loss1 >= SuitabilityEngine.Cutoff.lossWarnPct) ? "exclamationmark.triangle.fill" : "checkmark",
            label: "Internet packet loss",
            measured: lossText,
            subvalue: inetRecovering ? "0% last probe · clearing" : nil,
            usual: "0%",
            badge: lossBadge,
            isWarning: !isFilteredInternet && loss1 >= SuitabilityEngine.Cutoff.lossWarnPct,
            isGood: isFilteredInternet || loss1 < 1.0
        ))

        // 10. DNS
        rows.append(DashboardCheckEvidence.dns(snapshot: snap))

        // 11. Lag under load (Bufferbloat)
        rows.append(DashboardCheckEvidence.bufferbloat(snapshot: snap))

        // 12. Packet size (MTU)
        // M1 fires strictly below the CLI's standard MTU. An MTU that was not
        // measured (a quick check) is "not measured", never "reduced".
        let mtuValue = snap?.mtu.effective ?? snap?.mtu.pathSize
        let mtuMeasured = (mtuValue ?? 0) > 0
        let mtu = mtuValue ?? 0
        let mtuReduced = mtuMeasured && mtu < SuitabilityEngine.Cutoff.mtuStandard
        let mtuBadge = DashboardCheckTable.GradeBadge(
            label: !mtuMeasured ? "Not measured" : (mtuReduced ? "Reduced" : "Standard"),
            tone: !mtuMeasured ? .neutral : (mtuReduced ? .warn : .good)
        )
        rows.append(.init(
            id: "mtu",
            icon: mtuReduced ? "exclamationmark.triangle.fill" : "checkmark",
            label: "Packet size (MTU)",
            measured: mtuMeasured ? "\(mtu) bytes" : "—",
            subvalue: nil,
            usual: "—",
            badge: mtuBadge,
            isWarning: mtuReduced,
            isGood: mtuMeasured && !mtuReduced
        ))

        // 13. IPv6
        let ipv6Avail = snap?.ipv6.available ?? false
        let ipv6Badge = DashboardCheckTable.GradeBadge(
            label: ipv6Avail ? "Active" : "IPv4 only",
            tone: ipv6Avail ? .good : .neutral
        )
        rows.append(.init(
            id: "ipv6",
            icon: "globe",
            label: "IPv6",
            measured: ipv6Avail ? "Available" : "Not available",
            subvalue: ipv6Avail ? nil : "IPv4-only connection",
            usual: "—",
            badge: ipv6Badge,
            isWarning: false,
            isGood: ipv6Avail
        ))

        // 14. Web connections
        rows.append(DashboardCheckEvidence.web(snapshot: snap))

        // 15. Speed test
        let speedDown = snap?.speedtest?.downMbps ?? coordinator.currentSpeedTest?.speed.downMbps
        let speedUp = snap?.speedtest?.upMbps ?? coordinator.currentSpeedTest?.speed.upMbps
        let speedText: String = {
            if let d = speedDown, let u = speedUp {
                return String(format: "↓\u{00A0}%.0f · ↑\u{00A0}%.0f\u{00A0}Mbps", d, u)
            }
            if let d = speedDown {
                return String(format: "↓\u{00A0}%.0f\u{00A0}Mbps", d)
            }
            return "Skipped in this check"
        }()
        let speedBadge: DashboardCheckTable.GradeBadge = {
            guard let d = speedDown else { return .init(label: "Skipped", tone: .neutral) }
            if d >= 100 { return .init(label: "Fast", tone: .good) }
            if d >= 25 { return .init(label: "Good", tone: .good) }
            // The CLI judges speed against this network's own history (BL-1),
            // not an absolute floor, so a slow figure is labelled, not warned.
            return .init(label: "Slow", tone: .neutral)
        }()
        let speedUsual: String = {
            if let d = mem?.typicalDownMbps, let u = mem?.typicalUpMbps {
                return String(format: "↓\u{00A0}%.0f · ↑\u{00A0}%.0f\u{00A0}Mbps", d, u)
            }
            if let d = mem?.typicalDownMbps {
                return String(format: "↓\u{00A0}%.0f\u{00A0}Mbps", d)
            }
            return "—"
        }()
        rows.append(.init(
            id: "speed",
            icon: "waveform.path.ecg",
            label: "Throughput / Speed",
            measured: speedText,
            subvalue: nil,
            usual: speedUsual,
            badge: speedBadge,
            isWarning: false,
            isGood: speedDown != nil
        ))

        let evidence: [String: Bool] = [
            "jitter": measuredJitter != nil,
            "gw-loss": isFilteredGateway || measuredGwLoss != nil,
            "wifi-signal": rssi != nil,
            "router": isFilteredGateway || gwRtt != nil,
            "internet": isFilteredInternet || inetRtt != nil,
            "loss": isFilteredInternet || measuredInetLoss != nil,
            "mtu": snap?.mtu.effective != nil || snap?.mtu.pathSize != nil,
            "ipv6": snap?.measuredIPv6 != nil,
            "speed": snap != nil || speedDown != nil
        ]
        return rows.map {
            DashboardCheckEvidence.requiringMeasurement($0, hasMeasurement: evidence[$0.id] ?? true,
                                                       usual: mem == nil ? "—" : nil)
        }
    }

    // MARK: - Route Properties

    private var currentNetworkName: String? {
        coordinator.wifiDisplayName
            ?? coordinator.liveSample?.link.ssid
            ?? coordinator.freshNetworkRunSnapshot?.wifi?.ssid
    }

    private var arrivalNetworkName: String? {
        if let live = coordinator.wifiDisplayName, !live.isEmpty { return live }
        guard let id = coordinator.arrivalNetworkID else { return nil }
        let resolved = coordinator.history.displayName(for: id)
        return resolved.isEmpty ? nil : resolved
    }

    /// The newest monitor sample says there is no link. While it holds, no
    /// live reading below may come from that sample, an older one, or the
    /// last scan: a down link has no router ping, no jitter, no public IP.
    private var linkDown: Bool { coordinator.linkIsDown }

    private var isConnectedToWiFi: Bool {
        // With no link the sample's `link.type` is only the CLI's default
        // ("wired" — there is no interface to ask), which is how a Wi-Fi
        // Mac came to be captioned "Ethernet". `linkIsWiFi` asks the radio.
        if linkDown { return coordinator.linkIsWiFi }
        if let live = coordinator.liveSample?.link.isWiFi {
            return live
        }
        if let run = coordinator.currentNetworkRun {
            return run.snapshot.wifi != nil
        }
        return CWWiFiClient.shared().interface()?.powerOn() ?? true
    }

    private var isWifiLaggy: Bool {
        routeWarningResult.isWifiLaggy
    }

    private var macStatusGood: Bool {
        routeWarningResult.macStatusGood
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

    private var wifiSignalText: String {
        if linkDown {
            let offline = coordinator.liveSample?.link.offline ?? coordinator.monitor.latest?.link.offline
            // The CLI's caption for the reason, or the neutral one.
            return offline?.knownReasonLabel ?? NoLinkCopy.linkReading
        }
        if coordinator.liveSample == nil && resolvedRSSI == nil { return "—" }
        if !isConnectedToWiFi { return "Ethernet" }
        guard let rssi = resolvedRSSI else { return "—" }
        return SignalScale.cellContent(rssi: rssi, scale: coordinator.signalScale.scale).value
    }

    private var isMonitoringPaused: Bool {
        !appSettings.monitoringEnabled || coordinator.monitor.isPaused(besides: HopwatchCoordinator.scanPauseReason)
    }

    private var vpnUnknownText: String {
        if isMonitoringPaused { return "Monitoring paused" }
        if coordinator.latestSampleIsStale { return "Not reporting" }
        return "VPN checking…"
    }

    private var wifiSignalDetail: String {
        if linkDown || isMonitoringPaused || coordinator.latestSampleIsStale { return "" }
        if coordinator.liveSample == nil && resolvedRSSI == nil { return "No reading" }
        if !isConnectedToWiFi { return "Wired connection" }
        guard let rssi = resolvedRSSI else { return "No reading" }
        let raw = "\(rssi) dBm"
        return wifiSignalText == raw ? "" : raw
    }

    private var wifiSignalTint: Color {
        if linkDown { return Theme.ColorToken.red }
        if coordinator.liveSample == nil && resolvedRSSI == nil { return Theme.ColorToken.muted }
        if !isConnectedToWiFi { return Theme.ColorToken.green }
        guard let rssi = resolvedRSSI else { return Theme.ColorToken.muted }
        let content = SignalScale.cellContent(rssi: rssi, scale: coordinator.signalScale.scale)
        return content.tint
    }

    private var macIPString: String {
        if linkDown { return NoLinkCopy.unknownValue }
        return coordinator.liveSample?.link.ip
            ?? coordinator.freshNetworkRunSnapshot?.interfaceInfo.ip
            ?? "—"
    }

    private var routerPingText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        if lossFiltering.filters(.gateway) { return "—" }
        // A live reading or nothing: the scan's figure is from some other
        // moment and, beside a "Live" card, reads as now.
        guard let sample = coordinator.liveSample else { return "—" }
        let loss = sample.gateway.lossPct ?? 0
        if loss >= 100 { return "no reply" }
        guard let rtt = sample.gateway.rttAvgMs else { return "—" }
        return "\(Int(round(rtt)))"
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

    private var routerPingTint: Color {
        if linkDown { return Theme.ColorToken.muted }
        if routerPingText == "—" || routerPingText == "no reply" || lossFiltering.filters(.gateway) {
            return Theme.ColorToken.muted
        }
        if routerWarn {
            return isStageCritical ? Theme.ColorToken.red : Theme.ColorToken.amber
        }
        return Theme.ColorToken.green
    }

    private var firedRules: Set<String> {
        coordinator.activeFiredRules
    }

    private var firedCategories: Set<String> {
        guard let catalog = coordinator.rulesCatalog.catalog else { return [] }
        return Set(firedRules.compactMap { ruleID in
            guard let entry = catalog[ruleID], entry.severity != "info" else { return nil }
            return entry.category
        })
    }

    private var routeWarningResult: RouteWarningResolver.Result {
        guard coordinator.liveSample != nil || coordinator.freshNetworkRunSnapshot != nil else {
            return .init(isWifiLaggy: false, macStatusGood: false, routerWarn: false, internetWarn: false)
        }
        // With no link nothing about either hop has been learned. The
        // inputs below fall back to the last scan's numbers, which would
        // otherwise colour a hop amber for a fault from an hour ago.
        // The same for a monitor that has stopped reporting: with no
        // readings the resolver would read the zeros as a Wi-Fi fault and
        // name This Mac as the "issue source".
        if linkDown || coordinator.latestSampleIsStale {
            return .init(isWifiLaggy: false, macStatusGood: false,
                         routerWarn: false, internetWarn: false)
        }
        let isWiFi = coordinator.liveSample?.link.isWiFi ?? true
        let linkUp = coordinator.liveSample?.link.up ?? true
        let inetLoss = coordinator.liveSample?.internet.lossPct ?? coordinator.freshNetworkRunSnapshot?.internetLatency.lossPct ?? 0
        let gwLoss = coordinator.liveSample?.gateway.lossPct ?? coordinator.freshNetworkRunSnapshot?.gateway.lossPct ?? 0
        let inetPing = coordinator.liveSample?.internet.rttAvgMs ?? coordinator.freshNetworkRunSnapshot?.internetLatency.rttAvgMs ?? 0
        let gwPing = coordinator.liveSample?.gateway.rttAvgMs ?? coordinator.freshNetworkRunSnapshot?.gateway.rttAvgMs ?? 0
        let inetJitter = coordinator.liveSample?.internet.rttJitterMs ?? coordinator.freshNetworkRunSnapshot?.internetLatency.rttJitterMs ?? coordinator.currentJitter ?? 0
        let gwJitter = coordinator.liveSample?.gateway.rttJitterMs ?? coordinator.freshNetworkRunSnapshot?.gateway.rttJitterMs ?? 0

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

    private var routerWarn: Bool {
        routeWarningResult.routerWarn
    }

    private var threeTierRouteHealth: RouteWarningResolver.ThreeTierHealth {
        let sample = coordinator.liveSample
        let freshSnap = coordinator.freshNetworkRunSnapshot
        let txRate: Double? = sample?.wifi?.txRate.map(Double.init) ?? freshSnap?.wifi?.txRate.flatMap(Double.init)
        return RouteWarningResolver.resolveThreeTierHealth(
            route: routeWarningResult,
            linkDown: linkDown,
            macKnown: (sample != nil || freshSnap != nil) && !coordinator.latestSampleIsStale,
            routerMeasured: routerPingText != "—" && routerPingText != "no reply",
            internetMeasured: internetPingText != "—" && internetPingText != "no reply",
            isWiFi: isConnectedToWiFi,
            gwLoss: sample?.gateway.lossPct ?? freshSnap?.gateway.lossPct,
            inetLoss: sample?.internet.lossPct ?? freshSnap?.internetLatency.lossPct,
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
        let isWiFi = isConnectedToWiFi

        var macRows: [HopInspectorModel.Row] = [
            .init(label: "Interface", value: interfaceDetailText),
            .init(label: "Local IP", value: macIPString),
        ]
        if isWiFi {
            if let rssi = resolvedRSSI {
                macRows.append(.init(label: "Signal", value: "\(rssi) dBm", isWarning: rssi <= DiagnosticThresholds.shared.wifiRssiWeakDbm, isCritical: rssi <= -82))
            }
            if let snr = sample?.wifi?.snr ?? freshSnap?.wifi?.snr {
                macRows.append(.init(label: "SNR", value: "\(snr) dB", isWarning: snr < DiagnosticThresholds.shared.snrLowDb))
            }
            if let tx = sample?.wifi?.txRate.map(Double.init) ?? freshSnap?.wifi?.txRate.flatMap(Double.init), tx > 0 {
                macRows.append(.init(label: "TX rate", value: "\(Int(tx.rounded())) Mbps", isWarning: tx <= Double(DiagnosticThresholds.shared.wifiTxCollapseMbps), isCritical: tx <= 10))
            }
            macRows.append(.init(label: "Band", value: bandChannelText))
        }
        let macModel = HopInspectorModel(
            title: "This Mac",
            subtitle: currentNetworkName,
            icon: isWiFi ? "laptopcomputer" : "cable.connector",
            severity: health.mac,
            rows: macRows
        )

        let routerRows: [HopInspectorModel.Row] = [
            .init(label: "Gateway IP", value: routerGatewayIP ?? "—"),
            .init(label: "Ping", value: routerPingText == "—" || routerPingText == "no reply" ? routerPingText : "\(routerPingText) ms", isWarning: health.router == .warning, isCritical: health.router == .critical),
            .init(label: "Packet loss", value: routerLossText, isWarning: health.router == .warning, isCritical: health.router == .critical),
            .init(label: "Jitter", value: routerJitterText),
        ]
        let routerModel = HopInspectorModel(
            title: "Router",
            subtitle: "Local network gateway",
            icon: "network",
            severity: health.router,
            rows: routerRows,
            actionTitle: (!linkDown && coordinator.routerAdminAvailable && routerAdminURL != nil) ? "Open router admin" : nil,
            actionURL: (!linkDown && coordinator.routerAdminAvailable) ? routerAdminURL : nil
        )

        var inetRows: [HopInspectorModel.Row] = [
            .init(label: "Ping", value: (internetPingText == "—" || internetPingText == "no reply" || internetPingText == "TCP ok") ? internetPingText : "\(internetPingText) ms", isWarning: health.internet == .warning, isCritical: health.internet == .critical),
            .init(label: "Packet loss", value: internetLossText, isWarning: health.internet == .warning, isCritical: health.internet == .critical),
            .init(label: "Jitter", value: internetJitterText),
        ]
        if let dnsMs = sample?.dns.elapsedMs {
            inetRows.append(.init(label: "DNS lookup", value: "\(Int(dnsMs.rounded())) ms"))
        }
        if let ip = publicIPString, !ip.isEmpty, !linkDown {
            inetRows.append(.init(label: "Public IP", value: ip))
        }
        if !ispNameText.isEmpty, ispNameText != "—", !linkDown {
            inetRows.append(.init(label: "ISP", value: ispNameText))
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

    /// Which ping legs the live sample says are unmeasurable (TCP-1 gateway,
    /// ICMP-1 internet). Live sample only: a filter seen in an older run says
    /// nothing about the readings shown here.
    private var lossFiltering: EffectiveLoss.Filtering {
        EffectiveLoss.filtering(sample: coordinator.liveSample)
    }

    private var routerGatewayIP: String? {
        if linkDown { return nil }
        return coordinator.liveSample?.link.gateway
            ?? coordinator.freshNetworkRunSnapshot?.gateway.ip
    }

    private var routerLossText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        guard let loss = coordinator.liveSample?.gateway.lossPct
            ?? coordinator.freshNetworkRunSnapshot?.gateway.lossPct
        else { return "—" }
        if coordinator.lossFiltering.gatewayLeg { return "Not measured" }
        if coordinator.hasRecentRoam && loss < 10.0 {
            return "roamed"
        }
        let inetLoss = coordinator.liveSample?.internet.lossPct
            ?? coordinator.freshNetworkRunSnapshot?.internetLatency.lossPct
        // A confirmed gateway finding (G1-G3) is the verdict, and the measured
        // loss is what it is about: never rewritten to "0%" under it. Without
        // one, an isolated router drop over a clean internet leg is ICMP rate
        // limiting, and the monitor has not called it a fault.
        let gatewayRuleFiring = ["G1", "G2", "G3"].contains { coordinator.activeFiredRules.contains($0) }
        if !gatewayRuleFiring, let inetLoss, inetLoss <= 1.0 && loss < 20.0 {
            // Downstream internet is clean; isolated router drop is ICMP rate limiting
            return "0%"
        }
        return LossFormatter.formatPct(loss)
    }

    private var routerJitterText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        guard let jitter = coordinator.liveSample?.gateway.rttJitterMs
            ?? coordinator.freshNetworkRunSnapshot?.gateway.rttJitterMs
        else { return "—" }
        return "\(Int(round(jitter))) ms"
    }

    private var internetPingText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        guard let sample = coordinator.liveSample else { return "—" }
        let measuredRtt = sample.internet.rttAvgMs
        if PingReadout.internetShowsTCPOk(rtt: measuredRtt, filtering: lossFiltering) { return "TCP ok" }
        let loss = coordinator.liveSample?.internet.lossPct
            ?? coordinator.freshNetworkRunSnapshot?.internetLatency.lossPct
            ?? 0
        if loss >= 100 { return "no reply" }
        guard let rtt = measuredRtt else { return "—" }
        return "\(Int(round(rtt)))"
    }

    private var internetPingTint: Color {
        if linkDown { return Theme.ColorToken.muted }
        if internetPingText == "—" { return Theme.ColorToken.muted }
        if internetPingText == "no reply" {
            return internetWarn ? (isStageCritical ? Theme.ColorToken.red : Theme.ColorToken.amber) : Theme.ColorToken.muted
        }
        if internetWarn {
            return isStageCritical ? Theme.ColorToken.red : Theme.ColorToken.amber
        }
        return Theme.ColorToken.green
    }

    private var isGatewayJitterDominant: Bool {
        let gwJitter = coordinator.liveSample?.gateway.rttJitterMs
            ?? coordinator.freshNetworkRunSnapshot?.gateway.rttJitterMs ?? 0
        return gwJitter >= 20.0
    }

    private var routerDetailText: String {
        if linkDown { return NoLinkCopy.nodeDetail }
        if isMonitoringPaused { return "Paused" }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        guard coordinator.liveSample != nil || coordinator.freshNetworkRunSnapshot != nil else { return "Checking…" }
        if lossFiltering.filters(.gateway) {
            return "Ping blocked"
        }
        let loss = coordinator.liveSample?.gateway.lossPct
            ?? coordinator.freshNetworkRunSnapshot?.gateway.lossPct
            ?? 0
        if coordinator.hasRecentRoam && loss < 10.0 {
            return "Wi-Fi roamed"
        }
        let inetLoss = coordinator.liveSample?.internet.lossPct
            ?? coordinator.freshNetworkRunSnapshot?.internetLatency.lossPct
        let gatewayRuleFiring = ["G1", "G2", "G3"].contains { coordinator.activeFiredRules.contains($0) }
        if !gatewayRuleFiring,
           EffectiveLoss.isIsolatedGatewayRateLimit(gatewayLoss: loss, internetLoss: inetLoss, gatewayFiltered: lossFiltering.filters(.gateway)) {
            return routerGatewayIP ?? "default gateway"
        }
        if loss > 0 {
            return EffectiveLoss.formatWindowDetail(
                windowLoss: loss,
                lastProbeLoss: coordinator.liveSample?.gateway.lastProbeLossPct
            )
        }
        if routerWarn {
            let gwJitter = coordinator.liveSample?.gateway.rttJitterMs
                ?? coordinator.freshNetworkRunSnapshot?.gateway.rttJitterMs ?? 0
            let gwRtt = coordinator.liveSample?.gateway.rttAvgMs
                ?? coordinator.freshNetworkRunSnapshot?.gateway.rttAvgMs ?? 0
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
        guard coordinator.liveSample?.internet.lossPct != nil
                || coordinator.freshNetworkRunSnapshot?.internetLatency.lossPct != nil else {
            return coordinator.liveSample?.tcp.anyOk == true ? "Web reachable" : "Checking…"
        }
        let loss = coordinator.liveSample?.internet.lossPct
            ?? coordinator.freshNetworkRunSnapshot?.internetLatency.lossPct
            ?? 0
        let jitter = coordinator.currentJitter
            ?? coordinator.liveSample?.internet.rttJitterMs
            ?? coordinator.freshNetworkRunSnapshot?.internetLatency.rttJitterMs
            ?? 0
        let ping = coordinator.liveSample?.internet.rttAvgMs
            ?? coordinator.freshNetworkRunSnapshot?.internetLatency.rttAvgMs
            ?? 0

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
            if case .degraded(let deg) = stage {
                return deg.headline
            }
            return "Connection degraded"
        }
        return internetLossText == "0%" ? "0% packet loss" : "Checking…"
    }

    private var internetWarn: Bool {
        routeWarningResult.internetWarn
    }

    private var countryFlagEmoji: String? {
        if linkDown { return nil }
        return Flag.emoji(forISOCode: countryISO)
    }

    private var countryISO: String? {
        coordinator.currentPublicInfo?.countryISO
    }

    private var countryNameString: String? {
        if linkDown { return nil }
        return coordinator.currentPublicInfo?.country
    }

    private var internetLossText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        guard let loss = coordinator.liveSample?.internet.lossPct
            ?? coordinator.freshNetworkRunSnapshot?.internetLatency.lossPct
        else { return "—" }
        if coordinator.lossFiltering.internetLeg { return "Not measured" }
        return LossFormatter.formatPct(loss)
    }

    private var internetJitterText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        guard let jitter = coordinator.liveSample?.internet.rttJitterMs
            ?? coordinator.freshNetworkRunSnapshot?.internetLatency.rttJitterMs
            ?? coordinator.currentJitter
        else { return "—" }
        return "\(Int(round(jitter))) ms"
    }

    private var bandChannelText: String {
        if linkDown { return NoLinkCopy.nodeDetail }
        let band = currentRunResult?.snapshot.wifiScan?.currentBand
        let channel = coordinator.liveSample?.wifi?.channel
            ?? currentRunResult?.snapshot.wifi?.channel
            ?? currentRunResult?.snapshot.wifiScan?.currentChannel
        if !isConnectedToWiFi { return "Ethernet wired link" }
        return [band, channel.map { "Channel \($0)" }].compactMap { $0 }.joined(separator: " · ")
    }

    private var vpnActive: Bool {
        coordinator.liveSample?.vpn.active
            ?? coordinator.freshNetworkRunSnapshot?.vpn.active ?? false
    }

    private var vpnProviderName: String? {
        coordinator.liveSample?.vpn.name
            ?? coordinator.freshNetworkRunSnapshot?.vpn.name
    }

    private var publicIPString: String? {
        coordinator.currentPublicInfo?.ip
    }

    private var pingTargetString: String? {
        currentRunResult?.snapshot.internetLatency.target ?? "1.1.1.1"
    }

    private var pingTargetAltString: String? {
        currentRunResult?.snapshot.internetLatency.targetAlt ?? "8.8.8.8"
    }

    private var culpritHop: String? {
        routeWarningResult.culpritHop
    }

    private var checkTimeSubtitle: String? {
        // Scoped like everything else on Home: a check from another network
        // is not "the" saved check, and is not captioned as one.
        if let run = coordinator.currentNetworkRun {
            return "Saved check · \(run.finishedAt.formatted(date: .omitted, time: .shortened))"
        }
        return nil
    }

    // MARK: - Network Details Key-Values

    private var interfaceDetailText: String {
        if linkDown { return NoLinkCopy.nodeDetail }
        let iface = coordinator.liveSample?.link.interface
            ?? coordinator.freshNetworkRunSnapshot?.interfaceInfo.name
            ?? "—"
        return "\(iface) · \(isConnectedToWiFi ? "Wi-Fi" : "Ethernet")"
    }

    private var publicCountryDetailText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        if let flag = countryFlagEmoji, let name = countryNameString {
            return "\(flag) \(name)"
        } else if let name = countryNameString {
            return name
        }
        return "Unknown"
    }

    private var ispNameText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        return coordinator.currentPublicInfo?.isp
            ?? "—"
    }

    private var dnsServerText: String {
        if linkDown { return NoLinkCopy.unknownValue }
        guard let resolver = coordinator.liveSample?.dns.resolver ?? currentRunResult?.snapshot.dns.first?.resolver else {
            return "—"
        }
        if let ms = coordinator.liveSample?.dns.elapsedMs {
            return "\(resolver) (\(Int(ms.rounded())) ms)"
        }
        return resolver
    }

    private var vpnDetailText: String {
        if isMonitoringPaused { return "Paused" }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        if vpnActive {
            return "On · \(vpnProviderName ?? "VPN tunnel")"
        }
        guard coordinator.liveSample != nil || coordinator.freshNetworkRunSnapshot != nil else { return "Awaiting reading" }
        return "Off"
    }

    private var wifiSecurityText: String {
        currentRunResult?.snapshot.wifi?.security ?? "—"
    }

    private var connectionCostText: String {
        if isMonitoringPaused { return "Paused" }
        if coordinator.latestSampleIsStale { return StaleSampleCopy.unknownValue }
        guard coordinator.liveSample != nil else { return "Awaiting reading" }
        return coordinator.events.pathIsExpensive ? "Metered connection" : (coordinator.events.pathIsConstrained ? "Low Data Mode" : "Not flagged as metered")
    }

    private var speedValues: (down: String, up: String, age: String?) {
        // One source, already scoped to this network: the coordinator keys
        // the in-memory figure to the network it was measured on and swaps
        // it for the stored one (or none) when the network changes.
        if let current = coordinator.currentSpeedTest {
            let speed = current.speed
            let age = current.at.map { RelativeTime.string(from: $0) }
            return (speed.downMbps.map { String(Int($0.rounded())) } ?? "—",
                    speed.upMbps.map { String(Int($0.rounded())) } ?? "—",
                    age)
        }
        return ("—", "—", nil)
    }

    private var lastSpeedMetaText: String {
        if let age = speedValues.age {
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

    private var currentInternetTargets: String {
        let t1 = currentRunResult?.snapshot.internetLatency.target ?? "1.1.1.1"
        let t2 = currentRunResult?.snapshot.internetLatency.targetAlt ?? "8.8.8.8"
        return "\(t1) / \(t2)"
    }

    private var dhcpRemainingText: String {
        if let secs = currentRunResult?.snapshot.dhcp.timeRemainingS {
            if secs <= 0 { return "Lease expired" }
            let hours = secs / 3600
            if hours < 1 {
                let mins = max(1, secs / 60)
                return mins == 1 ? "1 minute remaining" : "\(mins) minutes remaining"
            }
            return hours == 1 ? "1 hour remaining" : "\(hours) hours remaining"
        }
        return "Not measured"
    }

    private var loadedRTTText: String {
        DashboardCheckEvidence.loadedRTT(snapshot: currentRunResult?.snapshot)
    }

    // MARK: - CoreWLAN RSSI Helper

    private var resolvedRSSI: Int? {
        coordinator.liveSample?.wifi?.rssi ?? coreWLANRSSI
    }

    private func refreshCoreWLANRSSIIfNeeded() {
        guard isConnectedToWiFi,
              coordinator.liveSample?.wifi?.rssi == nil,
              coordinator.locationPermissions.isAuthorized,
              let live = CWWiFiClient.shared().interface()?.rssiValue(),
              live != 0 else {
            coreWLANRSSI = nil
            return
        }
        coreWLANRSSI = live
    }

    // MARK: - Location Banner

    @ViewBuilder
    private var locationWarningBanner: some View {
        if isConnectedToWiFi && !coordinator.locationPermissions.isAuthorized
            && !appSettings.locationBannerDismissed {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "location.slash")
                    .font(.title3)
                    .foregroundStyle(.orange)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Location Services required for Wi-Fi diagnostics")
                        .font(.callout)
                        .fontWeight(.medium)
                    Text("macOS needs Location Services enabled to display your Wi-Fi network name and diagnose local radio strength.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 8)

                Button(coordinator.locationPermissions.isDeniedOrRestricted ? "Enable in Settings" : "Allow") {
                    if coordinator.locationPermissions.isDeniedOrRestricted {
                        coordinator.locationPermissions.openSystemSettings()
                    } else {
                        coordinator.locationPermissions.requestOrOpenSettings()
                    }
                }
                .controlSize(.small)

                Button {
                    appSettings.locationBannerDismissed = true
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(Theme.Spacing.md)
            .background(Color.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        }
    }

    // MARK: - Provenance & Captioning

    private var lastCheckedCaption: String? {
        switch coordinator.reportSource {
        case .live(let run):
            return "Last checked \(run.finishedAt.formatted(date: .abbreviated, time: .shortened)) · took \(String(format: "%.0f", run.duration))s"
        case .stored(let detail):
            let date = detail.run.date.formatted(date: .abbreviated, time: .shortened)
            guard let networkID = detail.context.networkID else {
                return "Last checked \(date)"
            }
            return "Last checked \(date) · \(coordinator.history.displayName(for: networkID))"
        case nil:
            return nil
        }
    }

    static func needsProvenance(storedNetworkID: String?,
                                currentNetworkID: String?,
                                canonical: (String) -> String) -> Bool {
        guard let storedNetworkID else { return false }
        guard let currentNetworkID else { return true }
        return canonical(storedNetworkID) != canonical(currentNetworkID)
    }

    private var isCaptivePortal: Bool {
        coordinator.liveSample?.publicInfo.captivePortal == true
            || (coordinator.liveSample?.status.rules.contains("CP-1") ?? false)
            || coordinator.alerts.active["captive-portal"] != nil
            || (coordinator.currentNetworkRequiresPortal && (coordinator.liveSample?.link.up == false || coordinator.monitor.latest?.link.up == false))
            || coordinator.isSystemCaptiveActive()
    }

    private func isCaptivePortalAlert(_ alert: StageResolver.AlertSnapshot) -> Bool {
        alert.id == "captive-portal"
            || alert.rules.contains("CP-1")
            || alert.title.localizedCaseInsensitiveContains("sign in")
            || alert.title.localizedCaseInsensitiveContains("captive")
            || (coordinator.liveSample?.publicInfo.captivePortal == true)
    }

    private func isRouterAlert(_ alert: StageResolver.AlertSnapshot) -> Bool {
        alert.rules.contains {
            HopAttributionResolver.isRouterRule($0, catalog: coordinator.rulesCatalog.catalog)
        }
    }

    private var isNetworkOwned: Bool {
        coordinator.isCurrentNetworkOwned
    }

    private var routerAdminURL: URL? {
        guard isNetworkOwned else { return nil }
        return IPAddressValidation.routerAdminURL(for: routerGatewayIP)
    }

    /// Current network's latest diagnostic report (live session run or hydrated
    /// history run). Strictly scoped to the active network by `coordinator.currentNetworkRun`
    /// so scan-only measurements (Bufferbloat, MTU, IPv6, Traceroute, NAT, DHCP, Raw JSON)
    /// do not wipe themselves out 25s after a check completes.
    private var currentRunResult: RunResult? {
        coordinator.currentRunResult
    }

    private var currentNetworkMemory: NetworkMemory? {
        guard let netID = coordinator.confirmedNetworkID else { return nil }
        let canon = coordinator.history.canonicalID(netID)
        guard let net = coordinator.history.mergedNetworks.first(where: { $0.id == canon }) else {
            return nil
        }
        let runs = coordinator.history.runs(networkID: net.id, window: .all)
        return NetworkHistoryStore.memory(
            for: net,
            displayName: coordinator.history.displayName(for: net.id),
            runs: runs
        )
    }

    // MARK: - Navigation & Sharing

    private func openActivity() {
        coordinator.requestedDestination = .activity
    }

    private func copySupportSummary() {
        let text: String
        // Strictly scope fallback snapshot to the current network so a report
        // from a previous network can never bleed into the current one.
        let snapshotCandidate = coordinator.currentNetworkRun?.snapshot
        let sampleCandidate = coordinator.liveSample ?? coordinator.monitor.latest
        let owned = coordinator.isCurrentNetworkOwned
        if let run = coordinator.currentNetworkRun {
            text = SupportSummaryFormatter.format(
                snapshot: run.snapshot,
                catalog: coordinator.rulesCatalog.catalog,
                networkIsOwned: owned
            )
        } else if let sample = sampleCandidate {
            text = SupportSummaryFormatter.format(
                sample: sample,
                alert: coordinator.alerts.urgentActiveSorted.first.map {
                    StageResolver.AlertSnapshot(
                        title: $0.title, body: $0.body,
                        raisedAt: $0.raisedAt, rules: $0.rules,
                        severityRank: $0.rules.map(coordinator.severityRank(forRuleID:)).max() ?? 0,
                        id: $0.id,
                        isUrgent: $0.isUrgent
                    )
                },
                catalog: coordinator.rulesCatalog.catalog,
                networkIsOwned: owned,
                fallbackNetworkName: coordinator.wifiDisplayName,
                fallbackRSSI: sample.wifi?.rssi,
                fallbackChannel: sample.wifi?.channel,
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
                    observedProblem: "Network issue detected",
                    localVerification: "Local link is idle and healthy; issue is upstream on network/router",
                    concreteAction: "Please consider restarting the local Wi-Fi router / access point for this area."
                )
            )
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Task { @MainActor in
            shareFeedback = "Support summary copied"
            try? await Task.sleep(for: .seconds(2))
            shareFeedback = nil
        }
    }

    private func copyShareableReport() {
        Task { @MainActor in
            guard let text = try? await coordinator.shareCurrentReportText() else { return }
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            shareFeedback = "Diagnostic report copied"
            try? await Task.sleep(for: .seconds(2))
            shareFeedback = nil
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

    private var rawJSONSheet: some View {
        RawJSONViewerSheet(
            rawJSON: currentRunResult?.rawJSON,
            title: "Diagnostic Report Raw JSON",
            defaultFileName: DiagnosticReportSharing.defaultFileName(
                extension: "json",
                timestamp: currentRunResult?.snapshot.timestamp ?? coordinator.latestRun?.snapshot.timestamp
            ),
            isPresented: $showRawJSONSheet
        )
    }
}
