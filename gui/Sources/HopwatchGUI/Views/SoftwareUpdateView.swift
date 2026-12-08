import SwiftUI
import AppKit

/// Native macOS software update dialog modeled after Sparkle / Tungsten Edge.
///
/// Displays the available version vs installed version, an inset list of
/// user-facing release notes with clean bullet points, and provides
/// one-click install, remind later, and skip version options.
struct SoftwareUpdateView: View {
    @Environment(HopwatchCoordinator.self) private var coordinator
    @Environment(\.dismiss) private var dismiss

    var explicitRelease: GitHubRelease?
    var onDismiss: (() -> Void)?

    private var activeRelease: GitHubRelease? {
        explicitRelease ?? coordinator.updateChecker.availableRelease
    }

    private var currentVersion: String {
        Defaults.appVersion
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            if let release = activeRelease {
                headerRow(for: release)

                releaseNotesCard(for: release)

                automaticUpdatesToggle

                if let error = coordinator.updateChecker.errorMessage {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(Color.red)
                            .font(.system(size: 11))
                        Text(error)
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Color.red)
                        Spacer()
                        Button("Download Page") {
                            coordinator.updateChecker.openReleasePage()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }

                buttonRow(for: release)
            } else {
                upToDateView
            }
        }
        .padding(22)
        .frame(width: 530)
        .background(Color(NSColor.windowBackgroundColor))
        .onDisappear {
            onDismiss?()
        }
    }

    // MARK: - Up-to-date Fallback (no available release)

    private var upToDateView: some View {
        let checker = coordinator.updateChecker
        let hasError = checker.errorMessage != nil
        return VStack(alignment: .leading, spacing: 18) {
            HStack(alignment: .top, spacing: 16) {
                AppBrandMark(size: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                    .shadow(color: Color.black.opacity(0.12), radius: 3, x: 0, y: 1.5)

                VStack(alignment: .leading, spacing: 4) {
                    Text(checker.isChecking
                         ? "Checking for updates…"
                         : (hasError ? "Couldn’t check for updates" : "You’re up to date!"))
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(Theme.ColorToken.ink)

                    Text(checker.isChecking
                         ? "Checking GitHub for a newer release of Hopwatch."
                         : (hasError
                            ? "Check your internet connection and try again, or open the releases page."
                            : "Hopwatch \(currentVersion) is currently the newest version available."))
                        .font(.system(size: 12.5))
                        .foregroundStyle(Theme.ColorToken.muted)
                        .lineSpacing(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let error = checker.errorMessage {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Color.red)
                        .font(.system(size: 11))
                    Text(error)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(Color.red)
                    Spacer()
                    Button("Download Page") {
                        checker.openReleasePage()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            HStack(spacing: 12) {
                Button("Check Again") {
                    coordinator.updateChecker.checkForUpdates(manual: true)
                }
                .buttonStyle(.bordered)
                .disabled(coordinator.updateChecker.isChecking)

                Spacer()

                Button("Close") {
                    closeWindow()
                }
                .buttonStyle(.borderedProminent)
                .tint(Theme.ColorToken.blue)
                .keyboardShortcut(.defaultAction)
            }
        }
    }

    // MARK: - 1. Header (Icon + Title + Subtitle)

    private func headerRow(for release: GitHubRelease) -> some View {
        let checker = coordinator.updateChecker
        let version = release.cleanVersion
        let subtitle: String = {
            if checker.isDownloading {
                return "Preparing Hopwatch \(version) (you currently have \(currentVersion))."
            }
            if checker.isPreloaded {
                return "Hopwatch \(version) is downloaded and ready to install—you have \(currentVersion). Restart Hopwatch to finish updating."
            }
            return "Hopwatch \(version) is now available—you have \(currentVersion). Would you like to download and install it now?"
        }()

        return HStack(alignment: .top, spacing: 16) {
            AppBrandMark(size: 52)
                .clipShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
                .shadow(color: Color.black.opacity(0.12), radius: 3, x: 0, y: 1.5)

            VStack(alignment: .leading, spacing: 4) {
                Text("A new version of Hopwatch is available!")
                    .font(.system(size: 15, weight: .bold))
                    .foregroundStyle(Theme.ColorToken.ink)

                Text(subtitle)
                    .font(.system(size: 12.5))
                    .foregroundStyle(Theme.ColorToken.muted)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: - 2. Release Notes Inset Card

    private func releaseNotesCard(for release: GitHubRelease) -> some View {
        let bullets = release.releaseBulletPoints
        return VStack(alignment: .leading, spacing: 10) {
            Text("What’s new in \(release.cleanVersion)")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(Theme.ColorToken.ink)

            ScrollView(.vertical, showsIndicators: bullets.count > 5) {
                VStack(alignment: .leading, spacing: 9) {
                    ForEach(bullets.indices, id: \.self) { idx in
                        HStack(alignment: .top, spacing: 8) {
                            Text("•")
                                .font(.system(size: 13, weight: .bold))
                                .foregroundStyle(Color.secondary)

                            Text(bullets[idx])
                                .font(.system(size: 12))
                                .foregroundStyle(Theme.ColorToken.ink)
                                .lineSpacing(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.trailing, 4)
            }
            .frame(minHeight: 110, maxHeight: 180)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(NSColor.controlBackgroundColor).opacity(0.65))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.12), lineWidth: 1)
        )
    }

    // MARK: - 3. Checkbox Option

    private var automaticUpdatesToggle: some View {
        Toggle(
            "Automatically download updates in the background",
            isOn: Binding(
                get: { coordinator.appSettings.autoDownloadAndInstallUpdates },
                set: { coordinator.appSettings.autoDownloadAndInstallUpdates = $0 }
            )
        )
            .toggleStyle(.checkbox)
            .font(.system(size: 12))
            .foregroundStyle(Theme.ColorToken.ink)
    }

    // MARK: - 4. Action Buttons

    private func buttonRow(for release: GitHubRelease) -> some View {
        let isDownloading = coordinator.updateChecker.isDownloading
        return HStack(spacing: 12) {
            Button("Skip This Version") {
                skipVersion(release.cleanVersion)
            }
            .buttonStyle(.bordered)
            .controlSize(.regular)
            .disabled(isDownloading)

            Spacer()

            if isDownloading {
                Button("Cancel") {
                    coordinator.updateChecker.cancelInstall()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .controlSize(.regular)
            } else {
                Button("Remind Me Later") {
                    closeWindow()
                }
                .buttonStyle(.bordered)
                .keyboardShortcut(.cancelAction)
                .controlSize(.regular)
            }

            installActionButton
        }
        .padding(.top, 4)
    }

    @ViewBuilder
    private var installActionButton: some View {
        let checker = coordinator.updateChecker
        Button {
            installUpdate()
        } label: {
            if checker.isDownloading {
                HStack(spacing: 6) {
                    ProgressView()
                        .controlSize(.small)
                    Text(downloadingActionLabel(checker: checker))
                }
            } else if checker.isPreloaded {
                Text("Restart & Install")
            } else {
                Text("Install Update")
            }
        }
        .buttonStyle(.borderedProminent)
        .tint(Theme.ColorToken.blue)
        .keyboardShortcut(.defaultAction)
        .controlSize(.regular)
        .disabled(checker.isDownloading)
    }

    private func downloadingActionLabel(checker: UpdateChecker) -> String {
        let status = checker.statusMessage
        if !status.isEmpty && !status.localizedCaseInsensitiveContains("downloading") {
            return status
        }
        return "Downloading \(Int(checker.downloadProgress * 100))%…"
    }

    // MARK: - Actions

    private func skipVersion(_ version: String) {
        coordinator.updateChecker.skipVersion(version)
        closeWindow()
    }

    private func installUpdate() {
        coordinator.updateChecker.downloadAndInstallUpdate()
    }

    private func closeWindow() {
        if let onDismiss {
            onDismiss()
        } else {
            dismiss()
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.contains(WindowID.softwareUpdate) == true }) {
                window.close()
            }
        }
    }
}
