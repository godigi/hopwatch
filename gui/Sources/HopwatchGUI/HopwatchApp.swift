import SwiftUI
import AppKit

/// Hopwatch.app — a menu-bar client for the hopwatch CLI.
///
/// The app is a *client*, not a second brain. It renders what the CLI
/// measures and decides; it holds no thresholds and composes no diagnosis
/// prose. The concrete rule: if a change here would add a number that
/// decides whether something is wrong, or a sentence explaining a network
/// fault, it belongs in `lib/` instead.
@main
struct HopwatchApp: App {

    @State private var coordinator = HopwatchCoordinator()
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        // .window style rather than .menu: the dropdown is a small custom
        // panel with a status line, a Run button and live values, none of
        // which a menu can lay out.
        MenuBarExtra {
            DropdownView()
                .environment(coordinator)
                .environment(coordinator.appSettings)
        } label: {
            MenuBarLabel(coordinator: coordinator, appSettings: coordinator.appSettings)
                // The only view guaranteed to exist at launch. An
                // LSUIElement app has no window on screen, so a .task on
                // the dropdown or the dashboard would not run until the
                // user opened one — and a monitor that only starts when
                // you click the icon is not a monitor.
                .task { await bootstrap() }
        }
        .menuBarExtraStyle(.window)

        Window("Hopwatch", id: WindowID.dashboard) {
            MainWindow()
                .environment(coordinator)
                .environment(coordinator.appSettings)
                // Raised from the old tab shell's 720×520: a
                // NavigationSplitView sidebar costs ~200pt of its own, and
                // the report card's comparison chips (RunReportView caps
                // them at 320pt wide) need the rest not to feel clipped.
                // 780×560 keeps both readable at the floor; 920×680 default
                // gives the sidebar room without the content column
                // shrinking to match the pre-redesign width.
                .frame(minWidth: 840, minHeight: 600)
        }
        .defaultSize(width: 1060, height: 720)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("Settings…") {
                    coordinator.requestedDestination = .settings
                    delegate.openDashboard()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }

        Window("Welcome to Hopwatch", id: WindowID.onboarding) {
            OnboardingView()
                .environment(coordinator)
                .environment(coordinator.appSettings)
        }
        .defaultSize(width: 560, height: 580)
        .windowResizability(.contentSize)

        Window("What’s New in Hopwatch", id: WindowID.whatsNew) {
            WhatsNewView(onDismiss: {
                NSApp.windows.first(where: { $0.identifier?.rawValue.contains(WindowID.whatsNew) == true })?.close()
            })
            .environment(coordinator)
            .environment(coordinator.appSettings)
        }
        .defaultSize(width: 520, height: 560)
        .windowResizability(.contentSize)

        Window("Software Update", id: WindowID.softwareUpdate) {
            SoftwareUpdateView(onDismiss: {
                NSApp.windows.first(where: { $0.identifier?.rawValue.contains(WindowID.softwareUpdate) == true })?.close()
                delegate.updateActivationPolicy()
            })
            .environment(coordinator)
            .environment(coordinator.appSettings)
        }
        .defaultSize(width: 530, height: 380)
        .windowResizability(.contentSize)
    }
}

extension HopwatchApp {
    /// Runs once, at launch.
    @MainActor
    private func bootstrap() async {
        guard !delegate.didBootstrap else { return }
        delegate.didBootstrap = true

        delegate.openDashboardHandler = {
            NSApp.setActivationPolicy(.regular)
            openWindow(id: WindowID.dashboard)
            for window in NSApp.windows where window.canBecomeMain && !(window.className.contains("NSStatusBarWindow")) {
                window.makeKeyAndOrderFront(nil)
            }
            NSApp.activate(ignoringOtherApps: true)
        }
        delegate.openSoftwareUpdateHandler = {
            NSApp.setActivationPolicy(.regular)
            openWindow(id: WindowID.softwareUpdate)
            for window in NSApp.windows where window.canBecomeMain && !(window.className.contains("NSStatusBarWindow")) {
                if window.identifier?.rawValue.contains(WindowID.softwareUpdate) == true {
                    window.makeKeyAndOrderFront(nil)
                }
            }
            NSApp.activate(ignoringOtherApps: true)
        }
        coordinator.onOpenSoftwareUpdate = { [weak delegate] in
            delegate?.openSoftwareUpdate()
        }
        coordinator.updateChecker.onPresentUpdateModal = { [weak delegate] _ in
            delegate?.openSoftwareUpdate()
        }
        coordinator.notifications.onNotificationResponse = {
            delegate.openDashboard()
        }
        coordinator.notifications.onNotificationAction = { [weak coordinator, weak delegate] id, _ in
            if id == "netdiag.captive-portal" {
                coordinator?.openPortalPage()
                return true
            } else if id.hasPrefix("netdiag.update.") {
                delegate?.openSoftwareUpdate()
                return true
            }
            return false
        }

        // `--verify` runs the harness and exits from
        // AppDelegate.applicationWillFinishLaunching before this `.task`
        // could fire; this guard is belt-and-suspenders so a verify launch
        // can never start the monitor child.
        if CommandLine.arguments.contains("--verify") { return }
        // `--gallery` does launch scenes (it needs AppKit's event loop), so
        // unlike `--verify` this guard is the *only* thing standing between
        // a screenshot run and a spawned monitor child. It builds its own
        // coordinator and hydrates it read-only.
        if GalleryMode.isRequested || VisualAuditMode.isRequested { return }
        coordinator.start()

        var didOpenWindow = false
        // `--open=<tab>` — the self-service verification hook. Opens the
        // dashboard on a named tab at launch, so an automated check (or a
        // screenshot harness) can inspect any view without a human
        // clicking the menu bar first. Valid tabs match MainDestination:
        // home, live, activity, trends, networks, settings.
        if let value = CommandLine.arguments.first(where: { $0.hasPrefix("--open=") }) {
            let tab = String(value.dropFirst("--open=".count))
            let destination: MainDestination? = switch tab {
            case "home": .home
            case "live": .live
            case "activity": .activity
            case "trends": .trends
            case "networks": .networks
            case "settings": .settings
            default: nil
            }
            if let destination {
                coordinator.requestedDestination = destination
                openWindow(id: WindowID.dashboard)
                NSApp.activate(ignoringOtherApps: true)
                didOpenWindow = true
            }
        }

        GlobalHotkeyManager.shared.onHotkeyPressed = {
            delegate.openDashboard()
        }

        if Defaults.hasOnboarded {
            let currentVersion = Defaults.appVersion
            if let lastSeen = Defaults.lastSeenAppVersion, lastSeen != currentVersion {
                Defaults.lastSeenAppVersion = currentVersion
                NSApp.setActivationPolicy(.regular)
                openWindow(id: WindowID.whatsNew)
                NSApp.activate(ignoringOtherApps: true)
                didOpenWindow = true
            } else if Defaults.lastSeenAppVersion == nil {
                Defaults.lastSeenAppVersion = currentVersion
            }

            // Grants can be revoked in System Settings between launches, so
            // the stored answer is a fact about last time, not about now.
            await coordinator.alerts.refreshAuthorization()

            // When opened directly by the user (from the application launcher,
            // Spotlight, or a reopen event) and not started in the background,
            // open and focus the dashboard window.
            if !didOpenWindow && (delegate.pendingOpenDashboard || !CommandLine.arguments.contains("--background")) {
                delegate.pendingOpenDashboard = false
                NSApp.setActivationPolicy(.regular)
                openWindow(id: WindowID.dashboard)
                for window in NSApp.windows where window.canBecomeMain && !(window.className.contains("NSStatusBarWindow")) {
                    window.makeKeyAndOrderFront(nil)
                }
                NSApp.activate(ignoringOtherApps: true)
                didOpenWindow = true
            }
        } else {
            NSApp.setActivationPolicy(.regular)
            openWindow(id: WindowID.onboarding)
            NSApp.activate(ignoringOtherApps: true)
            didOpenWindow = true
        }

        delegate.updateActivationPolicy()
    }
}

/// Exists for two things SwiftUI's App protocol cannot express on its own:
/// a launch hook that fires without a window on screen, and a termination
/// hook that reaps the monitor child.
///
final class AppDelegate: NSObject, NSApplicationDelegate, @unchecked Sendable {
    /// `.task` on a menu-bar label can re-run when the label's identity
    /// changes. Bootstrapping twice would spawn a second monitor process
    /// and leave the first orphaned.
    @MainActor var didBootstrap = false
    @MainActor var openDashboardHandler: (@MainActor () -> Void)?
    @MainActor var openSoftwareUpdateHandler: (@MainActor () -> Void)?
    @MainActor var pendingOpenDashboard = false

    @MainActor
    func openDashboard() {
        NSApp.setActivationPolicy(.regular)
        if let openDashboardHandler {
            openDashboardHandler()
        } else {
            pendingOpenDashboard = true
        }
        for window in NSApp.windows where window.canBecomeMain && !(window.className.contains("NSStatusBarWindow")) {
            window.makeKeyAndOrderFront(nil)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    func openSoftwareUpdate() {
        if let openSoftwareUpdateHandler {
            openSoftwareUpdateHandler()
        } else {
            NSApp.setActivationPolicy(.regular)
            for window in NSApp.windows where window.canBecomeMain && !(window.className.contains("NSStatusBarWindow")) {
                if window.identifier?.rawValue.contains(WindowID.softwareUpdate) == true {
                    window.makeKeyAndOrderFront(nil)
                }
            }
            NSApp.activate(ignoringOtherApps: true)
        }
    }

    @MainActor
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openDashboard()
        return true
    }

    @MainActor
    func updateActivationPolicy(excluding closingWindow: NSWindow? = nil) {
        let hasContentWindows = NSApp.windows.contains { window in
            window !== closingWindow
                && window.isVisible
                && window.canBecomeMain
                && !(window.className.contains("NSStatusBarWindow"))
        }
        let shouldBeRegular = Defaults.showInDock || hasContentWindows
        let targetPolicy: NSApplication.ActivationPolicy = shouldBeRegular ? .regular : .accessory
        if NSApp.activationPolicy() != targetPolicy {
            NSApp.setActivationPolicy(targetPolicy)
        }
    }

    /// Earliest launch hook. `--verify` turns the app into a one-shot test
    /// harness (see `VerifyMode.swift`): run the StageResolver logic asserts
    /// and the stage-card snapshot render, then exit before the monitor
    /// starts or any UI appears. Wired here rather than in `bootstrap()`
    /// because that runs from a SwiftUI `.task` which can race this hook;
    /// `applicationWillFinishLaunching` precedes scene setup entirely.
    @MainActor
    func applicationWillFinishLaunching(_ notification: Notification) {
        // A write to a pipe whose reader has gone (`--share=-` against a CLI
        // that exited early, a monitor that died mid-line) raises SIGPIPE,
        // whose default action kills the whole app. Nothing here wants that:
        // every write path handles EPIPE as an ordinary error. `ChildProcess`
        // restores the default disposition in its children, so this does not
        // change how the CLI behaves under `cmd | head`.
        signal(SIGPIPE, SIG_IGN)
        // `--gallery` queues its render and lets the app launch normally —
        // unlike `--verify`, which exits before any scene exists. It needs
        // the real `NSApp.run()` loop, because that is what drives the
        // window update cycle SwiftUI's `List` populates from; see
        // `GalleryMode.scheduleIfRequested`. `bootstrap()` is what keeps it
        // from starting the monitor.
        if GalleryMode.scheduleIfRequested() { return }
        if VisualAuditMode.scheduleIfRequested() { return }
        if runVerifyIfNeeded() {
            // `runVerifyIfNeeded`'s harness exits the process itself; this
            // is reached only if it somehow returned, in which case stop
            // the app the conventional way rather than continue launching.
            NSApp.terminate(nil)
        }
        CrashReporter.start()
    }

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Observe window appearance and closure to keep Dock icon and App
        // Switcher state in sync with whether a content window is on screen.
        NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateActivationPolicy()
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let closing = notification.object as? NSWindow
            MainActor.assumeIsolated {
                self?.updateActivationPolicy(excluding: closing)
            }
        }
        NotificationCenter.default.addObserver(
            forName: NSWindow.didDeminiaturizeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateActivationPolicy()
            }
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        // The monitor is a child process, and a child of a process that
        // dies without terminating it is re-parented to launchd and keeps
        // pinging the gateway forever. `netdiag --monitor` handles SIGTERM
        // cleanly; it just has to be sent.
        NotificationCenter.default.post(name: .netdiagWillTerminate, object: nil)
    }
}

extension Notification.Name {
    static let netdiagWillTerminate = Notification.Name("netdiagWillTerminate")
}

enum WindowID {
    static let dashboard = "dashboard"
    static let settings = "settings"
    static let onboarding = "onboarding"
    static let whatsNew = "whatsNew"
    static let softwareUpdate = "softwareUpdate"
}

/// Layer one of four: the menu-bar item itself.
///
/// Health dot, optionally a country flag, optionally the public IP —
/// configurable because the right amount of permanent screen furniture is
/// a matter of taste, and an always-visible IP address is a real privacy
/// consideration when screen-sharing.
struct MenuBarLabel: View {
    @Bindable var coordinator: HopwatchCoordinator
    var appSettings: AppSettings

    var body: some View {
        HStack(spacing: 3) {
            Image(nsImage: Self.dot(for: coordinator.currentHealth))
            switch appSettings.menuBarStyle {
            case .dotOnly:
                EmptyView()
            case .dotAndFlag:
                if let flag = Flag.emoji(forISOCode: countryISO) {
                    Text(flag)
                }
            case .dotFlagAndIP:
                if let flag = Flag.emoji(forISOCode: countryISO) {
                    Text(flag)
                }
                if let ip = publicIP {
                    Text(ip).font(Theme.Font.compactMonospace)
                }
            case .dotAndPing:
                if let ping = pingString {
                    Text(ping).font(Theme.Font.compactMonospace)
                }
            case .dotPingAndLoss:
                if let ping = pingString {
                    if let loss = lossString {
                        Text("\(ping) · \(loss)").font(Theme.Font.compactMonospace)
                    } else {
                        Text(ping).font(Theme.Font.compactMonospace)
                    }
                }
            case .dynamic:
                if coordinator.currentHealth != .healthy && coordinator.currentHealth != .checking {
                    if let ping = pingString {
                        Text(ping).font(Theme.Font.compactMonospace)
                    }
                }
            }
        }
    }

    /// The health dot, as a *non-template* NSImage.
    ///
    /// This is not the obvious way to write it, and the obvious way is
    /// broken. `Image(systemName:).foregroundStyle(.green)` inside a
    /// MenuBarExtra label renders grey: SwiftUI hands the label to an
    /// NSStatusItem, which treats an SF Symbol as a template image and
    /// throws the colour away so the icon can invert with the menu bar. A
    /// status dot whose entire job is to be green, amber or red cannot be a
    /// template, so the symbol is rasterised here with an explicit palette
    /// colour and `isTemplate = false`.
    ///
    /// Colour is never the only signal — the symbols differ in shape
    /// as well, which is what makes the state readable to someone who can't
    /// distinguish red from green.
    @MainActor
    static func dot(for health: Health) -> NSImage {
        if let cached = dotCache[health.symbol] { return cached }
        let colour = health.nsColor
        let config = NSImage.SymbolConfiguration(pointSize: 12, weight: .medium)
            .applying(NSImage.SymbolConfiguration(paletteColors: [colour]))
        let image = NSImage(systemSymbolName: health.symbol,
                            accessibilityDescription: health.accessibilityLabel)?
            .withSymbolConfiguration(config) ?? NSImage()
        image.isTemplate = false
        dotCache[health.symbol] = image
        return image
    }

    /// Rebuilt only when health changes, not on every menu-bar redraw.
    @MainActor
    private static var dotCache: [String: NSImage] = [:]

    // The three readings below fall back to the last scan's snapshot when the
    // live sample has none. With no link the live sample has none by
    // definition, which used to put the last network's flag, public IP and
    // ping beside a red dot.
    private var countryISO: String? {
        if coordinator.linkIsDown { return nil }
        let iso = coordinator.currentPublicInfo?.countryISO
        guard let iso, !iso.isEmpty else { return nil }
        return iso
    }

    private var publicIP: String? {
        if coordinator.linkIsDown { return nil }
        let ip = coordinator.currentPublicInfo?.ip
        guard let ip, !ip.isEmpty else { return nil }
        // IPv6 addresses are far too long for a menu bar. Show the last
        // group, which is the part that actually changes.
        if ip.contains(":") { return "…\(ip.split(separator: ":").last ?? "")" }
        return ip
    }

    static func formatPing(internetRtt: Double?, gatewayRtt: Double?,
                           filtering: EffectiveLoss.Filtering = .none) -> String? {
        PingReadout.menuBarPing(internetRtt: internetRtt, gatewayRtt: gatewayRtt, filtering: filtering)
    }

    static func formatLoss(lossPct: Double?) -> String? {
        formatLoss(lossPct: lossPct, lastProbeLossPct: nil)
    }

    static func formatLoss(lossPct: Double?, lastProbeLossPct: Double?) -> String? {
        guard let lossPct, lossPct >= 0 else { return nil }
        if EffectiveLoss.isRecovering(windowLoss: lossPct, lastProbeLoss: lastProbeLossPct) {
            return "\(LossFormatter.formatPct(lossPct)) avg"
        }
        return "\(LossFormatter.formatPct(lossPct)) loss"
    }

    private var lossString: String? {
        if coordinator.linkIsDown { return nil }
        let filtering = EffectiveLoss.filtering(sample: coordinator.monitor.latest)
        let loss = filtering.internetLeg ? nil : (coordinator.liveSample?.internet.lossPct ?? coordinator.currentNetworkRun?.snapshot.internetLatency.lossPct)
        let lastProbe = filtering.internetLeg ? nil : coordinator.liveSample?.internet.lastProbeLossPct
        return Self.formatLoss(lossPct: loss, lastProbeLossPct: lastProbe)
    }

    private var pingString: String? {
        if coordinator.linkIsDown { return nil }
        return Self.formatPing(
            internetRtt: coordinator.liveSample?.internet.rttAvgMs
                ?? coordinator.currentNetworkRun?.snapshot.internetLatency.rttAvgMs,
            gatewayRtt: coordinator.liveSample?.gateway.rttAvgMs
                ?? coordinator.currentNetworkRun?.snapshot.gateway.rttAvgMs,
            filtering: EffectiveLoss.filtering(sample: coordinator.monitor.latest)
        )
    }
}


