import SwiftUI
import CoreLocation

/// First run, in plain language.
///
/// Three asks, and only the first is required. Each one says what it is
/// for in terms of what the user gets, not in terms of what the app wants —
/// "unlocks real Wi-Fi names" rather than "requires Location Services
/// authorization". The app works fully even when the two optional ones are
/// declined: gateway-MAC identity plus renaming already deliver network
/// grouping without Location, and Hopwatch can always be launched manually
/// without start-at-login.
struct OnboardingView: View {
    @Environment(HopwatchCoordinator.self) private var coordinator
    @Environment(AppSettings.self) private var appSettings
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Hopwatch watches your connection").font(.title2).bold()
                Text("It sits in your menu bar, checks your network every few seconds, and tells you in plain English when something breaks — and what to do about it.")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            step(number: 1,
                 title: "Let Hopwatch notify you",
                 detail: coordinator.alerts.notificationsDenied
                     ? "Disabled in System Settings. Click Open Settings to allow Hopwatch to alert you when something goes wrong."
                     : "Required. Without this, Hopwatch can watch your connection but has no way to tell you when something goes wrong.",
                 done: coordinator.alerts.notificationsAuthorized,
                 action: coordinator.alerts.notificationsDenied ? "Open Settings" : "Allow notifications") {
                if coordinator.alerts.notificationsDenied {
                    coordinator.alerts.openSystemSettings()
                } else {
                    Task { await coordinator.alerts.requestOrOpenSettings() }
                }
            }

            step(number: 2,
                 title: "Enable Location Services for Wi-Fi",
                 detail: coordinator.locationPermissions.isAuthorized
                     ? "Granted. Hopwatch can identify your Wi-Fi network and monitor connection health."
                     : (coordinator.locationPermissions.isDeniedOrRestricted
                         ? "Recommended for Wi-Fi. Access is currently disabled in System Settings. Click Open Settings so Hopwatch can show your Wi-Fi network name and radio details."
                         : "Recommended for Wi-Fi. macOS hides Wi-Fi network names and radio details unless Location Services is enabled. Hopwatch uses this solely to identify your Wi-Fi network."),
                 done: coordinator.locationPermissions.isAuthorized,
                 action: coordinator.locationPermissions.isDeniedOrRestricted ? "Open Settings" : "Allow") {
                if coordinator.locationPermissions.isDeniedOrRestricted {
                    coordinator.locationPermissions.openSystemSettings()
                } else {
                    coordinator.locationPermissions.requestOrOpenSettings()
                }
            }

            step(number: 3,
                 title: "Start Hopwatch when your Mac boots",
                 detail: "Recommended. Keeps Hopwatch running in your menu bar so you are always warned when your connection drops or degrades.",
                 done: appSettings.launchAtLogin,
                 action: "Turn on") {
                appSettings.launchAtLogin = true
            }

            Spacer()

            HStack(alignment: .firstTextBaseline) {
                if !coordinator.locationPermissions.isAuthorized {
                    Text("Without Location Services, Hopwatch groups networks automatically instead of showing Wi-Fi names. You can turn it on anytime in Settings.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text(coordinator.alerts.notificationsAuthorized
                         ? "You can change any of this later in Settings."
                         : "Without notifications Hopwatch still watches and records everything — it just can't interrupt you. You can turn them on later in Settings.")
                        .font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 12)
                Button(!coordinator.alerts.notificationsAuthorized
                       ? "Continue without alerts"
                       : "Get started") {
                    appSettings.hasOnboarded = true
                    openWindow(id: WindowID.dashboard)
                    NSApp.activate(ignoringOtherApps: true)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .fixedSize()
            }
        }
        .padding(24)
        .frame(width: 560)
        .task {
            await coordinator.alerts.refreshAuthorization()
            coordinator.locationPermissions.refresh()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            Task {
                await coordinator.alerts.refreshAuthorization()
                coordinator.locationPermissions.refresh()
            }
        }
        .onAppear { coordinator.windowAppeared() }
        .onDisappear { coordinator.windowDisappeared() }
    }

    private func step(number: Int, title: String, detail: String,
                      done: Bool, action: String,
                      perform: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 12) {
            ZStack {
                Circle()
                    .fill(done ? Color.green : Color.secondary.opacity(0.25))
                    .frame(width: 24, height: 24)
                if done {
                    Image(systemName: "checkmark").font(.caption).bold()
                        .foregroundStyle(.white)
                } else {
                    Text("\(number)").font(.caption).bold()
                }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.medium)
                Text(detail).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 8)
            if !done {
                Button(action, action: perform)
            }
        }
    }
}
