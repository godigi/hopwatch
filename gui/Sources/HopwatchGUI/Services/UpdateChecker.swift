import Foundation
import CryptoKit
import Security
import SwiftUI
import os.log

/// Automatic update checker and installer for Netdiag GUI.
///
/// Periodically (or on-demand) queries GitHub Releases API for `godigi/netdiag`,
/// evaluates whether a newer semantic version is available, and provides
/// one-click downloading, installation, and relaunching.
@MainActor
@Observable
final class UpdateChecker {
    private let log = Logger(subsystem: "com.godigi.hopwatch", category: "UpdateChecker")
    private let releaseAPI = URL(string: "https://api.github.com/repos/godigi/hopwatch/releases/latest")!
    private let releaseWebFallback = URL(string: "https://github.com/godigi/hopwatch/releases/latest")!

    var isChecking = false
    var isDownloading = false
    var isPreloaded = false
    private(set) var preloadedVersion: String?
    private var preloadingVersion: String?
    private var preloadedAppPath: String?
    private var preloadTempDir: URL?
    private var preloadTask: Task<Void, Never>?
    private var installTask: Task<Void, Never>?
    private var installGeneration = 0
    var downloadProgress: Double = 0.0
    var hasUpdate = false
    var availableRelease: GitHubRelease?
    var statusMessage: String = "Up to date"
    var lastCheckedDate: Date? { Defaults.lastUpdateCheck }
    var errorMessage: String?
    var onUpdateFound: ((GitHubRelease) -> Void)?
    var onPresentUpdateModal: ((GitHubRelease) -> Void)?

    init() {
        if let last = Defaults.lastUpdateCheck {
            log.debug("UpdateChecker initialized. Last checked: \(last.description, privacy: .public)")
        }
    }

    /// Checks for updates against GitHub Releases.
    /// - Parameter manual: If true, updates statusMessage explicitly for user feedback.
    func checkForUpdates(manual: Bool = false) {
        guard !isChecking else { return }
        isChecking = true
        errorMessage = nil
        if manual { statusMessage = "Checking for updates…" }

        Task { [weak self] in
            guard let self else { return }
            defer { self.isChecking = false }
            do {
                var request = URLRequest(url: self.releaseAPI)
                request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                request.setValue("Hopwatch-App/\(Defaults.appVersion)", forHTTPHeaderField: "User-Agent")
                request.timeoutInterval = 10

                let (data, response) = try await URLSession.shared.data(for: request)
                guard let http = response as? HTTPURLResponse else {
                    throw URLError(.badServerResponse)
                }

                if http.statusCode == 404 {
                    // No releases published yet on the repo
                    self.hasUpdate = false
                    self.statusMessage = "You're up to date! (v\(Defaults.appVersion))"
                    Defaults.lastUpdateCheck = Date()
                    return
                }

                guard (200...299).contains(http.statusCode) else {
                    throw URLError(.badServerResponse)
                }

                let decoder = JSONDecoder()
                let release = try decoder.decode(GitHubRelease.self, from: data)

                Defaults.lastUpdateCheck = Date()
                if let body = release.body, !body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Defaults.setReleaseNotes(body, for: release.cleanVersion)
                }

                let remoteVersion = SemanticVersion(release.cleanVersion)
                let localVersion = SemanticVersion(Defaults.appVersion)

                if remoteVersion > localVersion {
                    if !manual && Defaults.skippedUpdateVersion == release.cleanVersion {
                        self.invalidatePreload()
                        self.availableRelease = nil
                        self.hasUpdate = false
                        self.statusMessage = "Up to date (v\(Defaults.appVersion))"
                        self.log.debug("Release v\(release.cleanVersion, privacy: .public) was previously skipped by user.")
                        return
                    }

                    let hasArchive = release.assets.contains(where: { $0.isInstallableArchive })
                    if hasArchive {
                        if (self.isPreloaded && self.preloadedVersion != release.cleanVersion)
                            || (self.preloadTask != nil && self.preloadingVersion != release.cleanVersion) {
                            self.invalidatePreload()
                        }
                        self.availableRelease = release
                        self.hasUpdate = true
                        self.statusMessage = "New version available: v\(release.cleanVersion)"
                        self.log.notice("Update available: v\(release.cleanVersion, privacy: .public)")
                        if Defaults.lastNotifiedUpdateVersion != release.cleanVersion {
                            Defaults.lastNotifiedUpdateVersion = release.cleanVersion
                            self.onUpdateFound?(release)
                        }
                        if manual {
                            self.onPresentUpdateModal?(release)
                        }
                        // Pre-caching spends the user's bandwidth (and, on a
                        // hotspot, their data allowance), so it is opt-in:
                        // with the setting off a check only *finds* the
                        // update. `installUpdate()` downloads on demand when
                        // nothing was preloaded, so nothing else depends on
                        // this having run. Installing stays behind the
                        // button either way.
                        if Defaults.autoDownloadAndInstallUpdates
                            && !self.isDownloading && !self.isPreloaded {
                            self.startBackgroundPreload(for: release)
                        }
                    } else {
                        // Release tag exists but packaging is still in progress in CI
                        self.invalidatePreload()
                        self.availableRelease = nil
                        self.hasUpdate = false
                        if manual {
                            self.statusMessage = "v\(release.cleanVersion) published (packaging in progress…)"
                        } else {
                            self.statusMessage = "Up to date (v\(Defaults.appVersion))"
                        }
                        self.log.info("Release v\(release.cleanVersion) has no installable assets yet; waiting for packaging.")
                    }
                } else {
                    self.invalidatePreload()
                    self.availableRelease = nil
                    self.hasUpdate = false
                    self.statusMessage = "Up to date (v\(Defaults.appVersion))"
                    self.log.debug("Current version is up to date.")
                }
            } catch {
                self.log.error("Update check failed: \(error.localizedDescription, privacy: .public)")
                if manual {
                    self.errorMessage = "Failed to check for updates."
                    self.statusMessage = "Check failed"
                }
            }
        }
    }

    /// Background check executed daily if enabled in settings.
    func performDailyCheck() {
        guard Defaults.autoCheckUpdates else { return }
        let now = Date()
        if let last = Defaults.lastUpdateCheck {
            let elapsed = now.timeIntervalSince(last)
            // 24 hours = 86,400 seconds
            if elapsed < 86_400 {
                return
            }
        }
        checkForUpdates(manual: false)
    }

    /// Downloads and installs the latest release update, then relaunches the app.
    func downloadAndInstallUpdate() {
        installUpdate()
    }

    /// Cancels an in-flight download/install task so the app will not terminate
    /// or relaunch behind the user's back.
    func cancelInstall() {
        installGeneration &+= 1
        installTask?.cancel()
        installTask = nil
        isDownloading = false
        downloadProgress = 0.0
        errorMessage = nil
        if let release = availableRelease {
            statusMessage = isPreloaded
                ? "Update ready: v\(release.cleanVersion)"
                : "Update available: v\(release.cleanVersion)"
        } else {
            statusMessage = "Up to date (v\(Defaults.appVersion))"
        }
    }

    /// Mark a version as skipped so automatic update notifications/dialogs won't prompt for it again.
    func skipVersion(_ version: String) {
        Defaults.skippedUpdateVersion = version
        cancelInstall()
        invalidatePreload()
        hasUpdate = false
        availableRelease = nil
        statusMessage = "Up to date (v\(Defaults.appVersion))"
        log.notice("Skipped update version v\(version, privacy: .public)")
    }

    /// Discards any preloaded bundle or cancels an in-flight preload task.
    /// When a task is still active, cleanup of its temp directory is left to the
    /// task's own error/cancellation path so we never race with an active DMG mount.
    func invalidatePreload() {
        let hadRunningTask = preloadTask != nil
        if let task = preloadTask {
            task.cancel()
            preloadTask = nil
        }
        preloadingVersion = nil
        isPreloaded = false
        preloadedVersion = nil
        preloadedAppPath = nil
        if !hadRunningTask, let dir = preloadTempDir {
            try? FileManager.default.removeItem(at: dir)
            preloadTempDir = nil
        }
    }

    /// True only when a preloaded bundle exists on disk and matches `version`.
    func canUsePreloadedBundle(for version: String) -> Bool {
        guard isPreloaded,
              preloadedVersion == version,
              let preloadedAppPath,
              FileManager.default.fileExists(atPath: preloadedAppPath) else {
            return false
        }
        return true
    }

    /// Preloads update in background quietly so subsequent install is instantaneous.
    func startBackgroundPreload(for release: GitHubRelease) {
        if (isPreloaded && preloadedVersion != release.cleanVersion)
            || (preloadTask != nil && preloadingVersion != release.cleanVersion) {
            invalidatePreload()
        }
        guard !isDownloading, !isPreloaded, preloadTask == nil else { return }
        let asset = release.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })
            ?? release.assets.first(where: { $0.isInstallableArchive })
        guard let asset else { return }
        let downloadURL = asset.browserDownloadUrl
        let checksumAsset = release.assets.first(where: {
            $0.name.caseInsensitiveCompare("SHA256SUMS.txt") == .orderedSame
        })

        let targetVersion = release.cleanVersion
        preloadingVersion = targetVersion
        preloadTask = Task { [weak self] in
            guard let self else { return }
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("HopwatchPreload-\(UUID().uuidString)")
            self.preloadTempDir = tempDir
            var downloadedURL: URL?
            defer {
                if self.preloadingVersion == targetVersion {
                    self.preloadTask = nil
                    self.preloadingVersion = nil
                }
            }
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                let downloader = FileDownloader()
                let dl = try await downloader.download(from: downloadURL) { _ in }
                downloadedURL = dl
                try Task.checkCancellation()
                guard let ext = Self.archiveExtension(forAssetNamed: asset.name) else {
                    try? FileManager.default.removeItem(at: dl)
                    try? FileManager.default.removeItem(at: tempDir)
                    return
                }
                let archivePath = tempDir.appendingPathComponent("update.\(ext)")
                try FileManager.default.moveItem(at: dl, to: archivePath)
                downloadedURL = nil

                let manifestText = try await Self.fetchChecksumManifest(from: checksumAsset?.browserDownloadUrl)
                try Self.verifyArchiveChecksum(fileURL: archivePath, assetName: asset.name, manifestText: manifestText)

                let extractDir = tempDir.appendingPathComponent("Extracted")
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

                var appPath: String?
                if ext == "zip" {
                    try await Self.runTool("/usr/bin/ditto", ["-xk", archivePath.path, extractDir.path])
                    appPath = self.findApp(in: extractDir)
                } else if ext == "dmg" {
                    let mountPoint = tempDir.appendingPathComponent("Volume")
                    try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
                    try await Self.runTool("/usr/bin/hdiutil", [
                        "attach", archivePath.path, "-mountpoint", mountPoint.path,
                        "-nobrowse", "-quiet", "-noautoopen"])
                    do {
                        if let sourceApp = self.findApp(in: mountPoint) {
                            let copiedApp = extractDir.appendingPathComponent(
                                URL(fileURLWithPath: sourceApp).lastPathComponent)
                            try await Self.runTool("/usr/bin/ditto", [sourceApp, copiedApp.path])
                            appPath = copiedApp.path
                        }
                    } catch {
                        try? await Self.runTool("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force", "-quiet"])
                        throw error
                    }
                    try? await Self.runTool("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force", "-quiet"])
                }

                try Task.checkCancellation()
                if let appPath, self.availableRelease?.cleanVersion == targetVersion {
                    try await Self.verifyAppBundle(at: appPath, againstCurrentBundle: Bundle.main.bundleURL)
                    try Task.checkCancellation()
                    guard self.preloadingVersion == targetVersion,
                          self.availableRelease?.cleanVersion == targetVersion else {
                        try? FileManager.default.removeItem(at: tempDir)
                        if self.preloadTempDir == tempDir { self.preloadTempDir = nil }
                        return
                    }
                    self.preloadedAppPath = appPath
                    self.preloadedVersion = targetVersion
                    self.isPreloaded = true
                    self.statusMessage = "v\(targetVersion) ready to install"
                    self.log.notice("Update v\(targetVersion) preloaded, verified, and ready to install.")
                } else {
                    try? FileManager.default.removeItem(at: tempDir)
                    if self.preloadTempDir == tempDir { self.preloadTempDir = nil }
                }
            } catch {
                if let dl = downloadedURL {
                    try? FileManager.default.removeItem(at: dl)
                }
                try? FileManager.default.removeItem(at: tempDir)
                if self.preloadTempDir == tempDir { self.preloadTempDir = nil }
                self.log.debug("Background preload failed: \(error.localizedDescription)")
            }
        }
    }

    /// Downloads the latest release asset and initiates automatic in-place upgrade.
    func installUpdate() {
        guard let release = availableRelease else {
            openReleasePage()
            return
        }

        // Fast path: use already preloaded app bundle only when it matches the requested release
        if canUsePreloadedBundle(for: release.cleanVersion), let preloadedAppPath {
            self.downloadProgress = 1.0
            self.statusMessage = "Relaunching…"
            self.replaceAndRelaunch(withAppAt: preloadedAppPath)
            return
        }

        // Discard any stale preloaded bundle or cancel an in-flight preload
        // to avoid duplicate concurrent downloads or installing an older version.
        invalidatePreload()

        // Look for installable asset (preferring direct .zip archive, falling back to .dmg)
        let asset = release.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })
            ?? release.assets.first(where: { $0.isInstallableArchive })
        guard let asset else {
            // No direct archive asset attached: open release page directly
            openReleasePage()
            return
        }
        let downloadURL = asset.browserDownloadUrl
        let checksumAsset = release.assets.first(where: {
            $0.name.caseInsensitiveCompare("SHA256SUMS.txt") == .orderedSame
        })

        guard !isDownloading else { return }
        installGeneration &+= 1
        let gen = installGeneration
        isDownloading = true
        downloadProgress = 0.05
        errorMessage = nil
        statusMessage = "Connecting…"

        installTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.installGeneration == gen {
                    self.isDownloading = false
                    self.installTask = nil
                }
            }
            let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("HopwatchUpdate-\(UUID().uuidString)")
            var downloadedURL: URL?
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

                self.statusMessage = "Downloading v\(release.cleanVersion)…"
                let downloader = FileDownloader()
                let dl = try await downloader.download(from: downloadURL) { [weak self] progress in
                    Task { @MainActor in
                        guard let self, self.installGeneration == gen, self.isDownloading else { return }
                        self.downloadProgress = progress
                    }
                }
                downloadedURL = dl
                try Task.checkCancellation()

                self.downloadProgress = 0.88
                self.statusMessage = "Verifying download…"

                // The asset name comes from the release JSON and is attacker-
                // influenced if the release were ever tampered with: a name
                // like "../../x.zip" would have walked out of the temp
                // directory. Only the extension is used; the file name is ours.
                guard let ext = Self.archiveExtension(forAssetNamed: asset.name) else {
                    if let dl = downloadedURL { try? FileManager.default.removeItem(at: dl) }
                    try? FileManager.default.removeItem(at: tempDir)
                    if self.installGeneration == gen {
                        self.errorMessage = "Unsupported update archive format."
                    }
                    return
                }
                let archivePath = tempDir.appendingPathComponent("update.\(ext)")
                try FileManager.default.moveItem(at: dl, to: archivePath)
                downloadedURL = nil

                let manifestText = try await Self.fetchChecksumManifest(from: checksumAsset?.browserDownloadUrl)
                try Self.verifyArchiveChecksum(fileURL: archivePath, assetName: asset.name, manifestText: manifestText)

                self.downloadProgress = 0.92
                self.statusMessage = "Extracting update…"

                // Unpack archive
                let extractDir = tempDir.appendingPathComponent("Extracted")
                try FileManager.default.createDirectory(at: extractDir, withIntermediateDirectories: true)

                var appPath: String?

                // `ditto`, `hdiutil` and the app copy all run off the main
                // actor (a 30 MB unzip used to freeze the UI and the menu bar
                // dot) and each exit status is checked: a failed unpack used
                // to fall through to "no .app found" with no cause logged.
                if ext == "zip" {
                    try await Self.runTool("/usr/bin/ditto", ["-xk", archivePath.path, extractDir.path])
                    appPath = findApp(in: extractDir)
                } else if ext == "dmg" {
                    // Mount DMG without user interaction
                    let mountPoint = tempDir.appendingPathComponent("Volume")
                    try FileManager.default.createDirectory(at: mountPoint, withIntermediateDirectories: true)
                    try await Self.runTool("/usr/bin/hdiutil", [
                        "attach", archivePath.path, "-mountpoint", mountPoint.path,
                        "-nobrowse", "-quiet", "-noautoopen"])
                    do {
                        if let sourceApp = findApp(in: mountPoint) {
                            let copiedApp = extractDir.appendingPathComponent(
                                URL(fileURLWithPath: sourceApp).lastPathComponent)
                            try await Self.runTool("/usr/bin/ditto", [sourceApp, copiedApp.path])
                            appPath = copiedApp.path
                        }
                    } catch {
                        try? await Self.runTool("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force", "-quiet"])
                        throw error
                    }
                    try? await Self.runTool("/usr/bin/hdiutil", ["detach", mountPoint.path, "-force", "-quiet"])
                }

                try Task.checkCancellation()

                if let appPath {
                    self.downloadProgress = 0.97
                    self.statusMessage = "Verifying signature…"
                    try await Self.verifyAppBundle(at: appPath, againstCurrentBundle: Bundle.main.bundleURL)
                    try Task.checkCancellation()
                    guard self.installGeneration == gen else {
                        try? FileManager.default.removeItem(at: tempDir)
                        return
                    }
                    self.downloadProgress = 1.0
                    self.statusMessage = "Relaunching…"
                    self.replaceAndRelaunch(withAppAt: appPath)
                    return
                }

                // If unpack did not locate a direct .app, report the error in-app
                try? FileManager.default.removeItem(at: tempDir)
                if self.installGeneration == gen {
                    self.errorMessage = "Could not find Hopwatch.app in the downloaded archive."
                }
            } catch is CancellationError {
                if let dl = downloadedURL { try? FileManager.default.removeItem(at: dl) }
                try? FileManager.default.removeItem(at: tempDir)
                self.log.debug("Update download/install cancelled by user")
            } catch let verificationError as UpdateVerificationError {
                if let dl = downloadedURL { try? FileManager.default.removeItem(at: dl) }
                try? FileManager.default.removeItem(at: tempDir)
                self.log.error("Update verification failed: \(verificationError.localizedDescription, privacy: .public)")
                if self.installGeneration == gen {
                    self.errorMessage = verificationError.localizedDescription
                    self.statusMessage = "Verification failed"
                }
            } catch {
                if let dl = downloadedURL { try? FileManager.default.removeItem(at: dl) }
                try? FileManager.default.removeItem(at: tempDir)
                self.log.error("Installation failed: \(error.localizedDescription, privacy: .public)")
                if self.installGeneration == gen {
                    self.errorMessage = "Failed to install update. You can download it from GitHub."
                }
            }
        }
    }

    /// The archive kind to unpack, taken from a release asset's name, or nil
    /// when it is not one this installer can open. Only the extension is
    /// trusted: the name itself is release metadata and never becomes a path.
    nonisolated static func archiveExtension(forAssetNamed name: String?) -> String? {
        guard let name else { return nil }
        let lower = name.lowercased()
        if lower.hasSuffix(".zip") { return "zip" }
        if lower.hasSuffix(".dmg") { return "dmg" }
        return nil
    }

    // MARK: - Cryptographic Integrity & Signing-Identity Verification (F4)

    enum UpdateVerificationError: LocalizedError, Equatable {
        case checksumMismatch(asset: String, expected: String, actual: String)
        case invalidCodeSignature(reason: String)
        case signingIdentityMismatch(expected: String, actual: String)

        var errorDescription: String? {
            switch self {
            case .checksumMismatch(let asset, _, _):
                return "Downloaded \(asset) failed SHA-256 verification. Update cancelled for your safety."
            case .invalidCodeSignature:
                return "Downloaded app bundle failed macOS code-signature verification. Update cancelled."
            case .signingIdentityMismatch(let expected, let actual):
                return "Downloaded app signing identity (\(actual)) does not match this app (\(expected)). Update cancelled."
            }
        }
    }

    struct SigningIdentity: Equatable, Sendable {
        let teamIdentifier: String?
        let authorities: [String]
        let leafCertificateSHA256: String?

        init(teamIdentifier: String?, authorities: [String], leafCertificateSHA256: String? = nil) {
            self.teamIdentifier = teamIdentifier
            self.authorities = authorities
            self.leafCertificateSHA256 = leafCertificateSHA256
        }

        var isDeveloperSigned: Bool { teamIdentifier != nil }

        var displayDescription: String {
            if let teamIdentifier {
                return "Team \(teamIdentifier)"
            }
            if let firstAuthority = authorities.first {
                if let fp = leafCertificateSHA256 {
                    return "\(firstAuthority) (\(fp.prefix(12)))"
                }
                return firstAuthority
            }
            return "ad-hoc"
        }
    }

    /// Parses a standard `shasum -a 256` manifest (`<64-hex>  <filename>` or `<64-hex> *<filename>`)
    /// into a dictionary keyed by filename basename with lowercased 64-char hex digests.
    nonisolated static func parseSHA256Manifest(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            let parts = line.split(maxSplits: 1, whereSeparator: { $0 == " " || $0 == "\t" })
            guard parts.count == 2 else { continue }
            let digest = String(parts[0]).lowercased()
            guard digest.count == 64, digest.allSatisfy({ $0.isHexDigit }) else { continue }
            var name = String(parts[1]).trimmingCharacters(in: .whitespaces)
            if name.hasPrefix("*") {
                name.removeFirst()
            }
            let basename = (name as NSString).lastPathComponent
            guard !basename.isEmpty else { continue }
            result[basename] = digest
        }
        return result
    }

    /// Computes a streaming SHA-256 hex digest of a file on disk without loading it into memory.
    nonisolated static func sha256Hex(ofFileAt url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 65_536)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Verifies `fileURL` against `SHA256SUMS.txt` when the release includes a manifest
    /// covering `assetName`. Gracefully skips verification for legacy releases that predate
    /// `SHA256SUMS.txt`.
    nonisolated static func verifyArchiveChecksum(
        fileURL: URL,
        assetName: String,
        manifestText: String?
    ) throws {
        guard let manifestText else { return }
        let manifest = parseSHA256Manifest(manifestText)
        let basename = (assetName as NSString).lastPathComponent
        guard let expected = manifest[basename] ?? manifest[assetName] else { return }
        let actual = try sha256Hex(ofFileAt: fileURL)
        guard actual == expected else {
            throw UpdateVerificationError.checksumMismatch(
                asset: basename,
                expected: expected,
                actual: actual
            )
        }
    }

    /// Downloads `SHA256SUMS.txt` when attached to a release. Returns `nil` when no manifest asset exists.
    nonisolated private static func fetchChecksumManifest(from url: URL?) async throws -> String? {
        guard let url else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw URLError(.badServerResponse)
        }
        return String(data: data, encoding: .utf8)
    }

    /// Parses `TeamIdentifier=` and `Authority=` lines from `codesign -dv --verbose=4` output.
    nonisolated static func parseSigningIdentity(fromCodesignOutput text: String) -> SigningIdentity {
        var teamID: String?
        var authorities: [String] = []
        for rawLine in text.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("TeamIdentifier=") {
                let value = String(line.dropFirst("TeamIdentifier=".count)).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty && value.lowercased() != "not set" {
                    teamID = value
                }
            } else if line.hasPrefix("Authority=") {
                let value = String(line.dropFirst("Authority=".count)).trimmingCharacters(in: .whitespaces)
                if !value.isEmpty {
                    authorities.append(value)
                }
            }
        }
        return SigningIdentity(teamIdentifier: teamID, authorities: authorities)
    }

    /// Determines whether an update candidate's signing identity is allowed to replace
    /// the currently running bundle.
    ///
    /// - If the running app is signed with an Apple Team ID (Developer ID / Apple Development),
    ///   the candidate MUST carry the exact same Team ID (blocking tampering and ad-hoc downgrades).
    /// - If the running app uses a local self-signed certificate (no Apple Team ID),
    ///   the candidate must be signed by the exact same leaf certificate (matching SHA-256
    ///   certificate fingerprint, never common name alone) or upgrade to a Team-signed release.
    /// - If the running app is ad-hoc signed, any validly signed candidate is accepted.
    nonisolated static func signingIdentityMatches(
        current: SigningIdentity,
        candidate: SigningIdentity
    ) -> Bool {
        if let currentTeam = current.teamIdentifier {
            return candidate.teamIdentifier == currentTeam
        }
        if current.leafCertificateSHA256 != nil || !current.authorities.isEmpty {
            if candidate.teamIdentifier != nil {
                return true
            }
            guard let currentFP = current.leafCertificateSHA256,
                  let candidateFP = candidate.leafCertificateSHA256 else {
                return false
            }
            return currentFP == candidateFP
        }
        return true
    }

    /// Reads the code-signing identity (Apple Team ID, certificate authority names,
    /// and cryptographic SHA-256 fingerprint of the leaf signing certificate) directly
    /// via macOS Security.framework (`SecStaticCodeCreateWithPath`).
    nonisolated static func readSigningIdentity(forBundleAt url: URL) throws -> SigningIdentity {
        var staticCode: SecStaticCode?
        let createStatus = SecStaticCodeCreateWithPath(url as CFURL, [], &staticCode)
        guard createStatus == errSecSuccess, let code = staticCode else {
            throw UpdateVerificationError.invalidCodeSignature(
                reason: "SecStaticCodeCreateWithPath failed (\(createStatus))"
            )
        }
        var infoCF: CFDictionary?
        let infoStatus = SecCodeCopySigningInformation(
            code,
            SecCSFlags(rawValue: kSecCSSigningInformation),
            &infoCF
        )
        guard infoStatus == errSecSuccess, let info = infoCF as? [String: Any] else {
            throw UpdateVerificationError.invalidCodeSignature(
                reason: "SecCodeCopySigningInformation failed (\(infoStatus))"
            )
        }

        let rawTeam = (info[kSecCodeInfoTeamIdentifier as String] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let teamID = (rawTeam?.isEmpty == false && rawTeam?.lowercased() != "not set") ? rawTeam : nil

        let certs = (info[kSecCodeInfoCertificates as String] as? [SecCertificate]) ?? []
        let authorities: [String] = certs.compactMap { cert in
            SecCertificateCopySubjectSummary(cert) as String?
        }
        let leafFP: String? = certs.first.map { cert in
            let der = SecCertificateCopyData(cert) as Data
            return SHA256.hash(data: der).map { String(format: "%02x", $0) }.joined()
        }

        return SigningIdentity(
            teamIdentifier: teamID,
            authorities: authorities,
            leafCertificateSHA256: leafFP
        )
    }

    /// Verifies the extracted `.app` bundle's strict macOS code signature and pins its
    /// signing identity (Team ID or leaf certificate fingerprint) against the currently
    /// running `.app` bundle.
    nonisolated static func verifyAppBundle(
        at candidateAppPath: String,
        againstCurrentBundle currentBundleURL: URL
    ) async throws {
        try Task.checkCancellation()
        do {
            try await runTool("/usr/bin/codesign", ["--verify", "--deep", "--strict", candidateAppPath])
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw UpdateVerificationError.invalidCodeSignature(reason: error.localizedDescription)
        }

        try Task.checkCancellation()
        guard currentBundleURL.pathExtension == "app" else { return }

        let currentIdentity: SigningIdentity
        do {
            currentIdentity = try readSigningIdentity(forBundleAt: currentBundleURL)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return
        }

        let candidateURL = URL(fileURLWithPath: candidateAppPath)
        let candidateIdentity = try readSigningIdentity(forBundleAt: candidateURL)
        try Task.checkCancellation()

        guard signingIdentityMatches(current: currentIdentity, candidate: candidateIdentity) else {
            throw UpdateVerificationError.signingIdentityMismatch(
                expected: currentIdentity.displayDescription,
                actual: candidateIdentity.displayDescription
            )
        }
    }

    /// Runs a system tool and returns its combined stdout + stderr output.
    nonisolated static func runToolCapturingOutput(_ path: String, _ arguments: [String]) async throws -> String {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try process.run()
                let data = pipe.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                try Task.checkCancellation()
                guard process.terminationStatus == 0 else {
                    throw ToolFailure(tool: (path as NSString).lastPathComponent,
                                      status: process.terminationStatus)
                }
                return String(data: data, encoding: .utf8) ?? ""
            }.value
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }
    }

    struct ToolFailure: LocalizedError {
        let tool: String
        let status: Int32
        var errorDescription: String? { "\(tool) exited with status \(status)" }
    }

    /// Runs a system tool to completion on a background thread and throws
    /// unless it exits 0. Output is discarded: these tools are run with
    /// `-quiet`, and an unread pipe would stall them.
    nonisolated static func runTool(_ path: String, _ arguments: [String]) async throws {
        try Task.checkCancellation()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try await withTaskCancellationHandler {
            try await Task.detached(priority: .userInitiated) {
                try process.run()
                process.waitUntilExit()
                try Task.checkCancellation()
                guard process.terminationStatus == 0 else {
                    throw ToolFailure(tool: (path as NSString).lastPathComponent,
                                      status: process.terminationStatus)
                }
            }.value
        } onCancel: {
            if process.isRunning {
                process.terminate()
            }
        }
    }

    /// Determines the installation destination for the updated app bundle.
    /// Prefers the currently running bundle if it is an installed .app, otherwise
    /// checks /Applications, then ~/Applications.
    var targetAppURL: URL {
        let currentBundle = Bundle.main.bundleURL
        let appName = (currentBundle.pathExtension == "app") ? currentBundle.lastPathComponent : "Hopwatch.app"

        if currentBundle.pathExtension == "app" {
            let parent = currentBundle.deletingLastPathComponent()
            if FileManager.default.isWritableFile(atPath: currentBundle.path) ||
               FileManager.default.isWritableFile(atPath: parent.path) {
                return currentBundle
            }
        }

        let sysApps = URL(fileURLWithPath: "/Applications/\(appName)")
        let userApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/\(appName)")

        if FileManager.default.isWritableFile(atPath: "/Applications") {
            return sysApps
        } else if FileManager.default.isWritableFile(atPath: userApps.deletingLastPathComponent().path) {
            return userApps
        }
        return sysApps
    }

    /// Helper to locate Hopwatch.app (or legacy Netdiag.app) in a directory or its immediate children
    func findApp(in directory: URL) -> String? {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(atPath: directory.path) else { return nil }
        for appName in ["Hopwatch.app", "Netdiag.app"] {
            if contents.contains(appName) {
                return directory.appendingPathComponent(appName).path
            }
        }
        for item in contents {
            let sub = directory.appendingPathComponent(item)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: sub.path, isDirectory: &isDir), isDir.boolValue,
                  let subContents = try? fm.contentsOfDirectory(atPath: sub.path) else {
                continue
            }
            for appName in ["Hopwatch.app", "Netdiag.app"] {
                if subContents.contains(appName) {
                    return sub.appendingPathComponent(appName).path
                }
            }
        }
        return nil
    }

    /// Opens the GitHub release page in default browser.
    func openReleasePage() {
        let url = availableRelease?.htmlUrl ?? releaseWebFallback
        NSWorkspace.shared.open(url)
    }

    /// Spawns a background script that waits for current process to exit, atomically swaps
    /// the target app bundle with automatic rollback, strips Gatekeeper quarantine flags, and relaunches.
    private func replaceAndRelaunch(withAppAt newAppPath: String) {
        let targetPath = targetAppURL.path
        let targetDir = (targetPath as NSString).deletingLastPathComponent

        // Pre-flight: verify write access before terminating
        let fm = FileManager.default
        let isDirWritable = fm.isWritableFile(atPath: targetDir)
        let isTargetWritable = fm.fileExists(atPath: targetPath) ? fm.isWritableFile(atPath: targetPath) : true

        guard isDirWritable && isTargetWritable else {
            self.log.error("Target directory or app is not writable: \(targetPath, privacy: .public)")
            self.errorMessage = "Permission denied: unable to write to \(targetDir). Please update manually."
            self.openReleasePage()
            return
        }

        let currentPID = ProcessInfo.processInfo.processIdentifier

        // Every path reaches the script as a positional argument ($1..$3),
        // never as text spliced into it: an app name or install location
        // containing a quote, `$(`, or a newline would otherwise be
        // executed rather than copied.
        let script = """
        PARENT_PID="$1"
        TARGET="$2"
        NEW_APP="$3"
        TARGET_DIR="$(dirname "$TARGET")"

        # Wait up to 10 seconds for current app process to exit
        for i in {1..50}; do
            if ! kill -0 "$PARENT_PID" 2>/dev/null; then
                break
            fi
            sleep 0.2
        done
        sleep 0.3

        mkdir -p "$TARGET_DIR" 2>/dev/null || true
        TMP_STAGING="${TARGET}.new.$$"
        BACKUP="${TARGET}.old.$$"

        rm -rf "$TMP_STAGING" "$BACKUP"
        # Preserve all code signatures, extended attributes, and permissions with ditto
        if ! /usr/bin/ditto "$NEW_APP" "$TMP_STAGING"; then
            rm -rf "$TMP_STAGING"
            # The old app is untouched: put the user back in it.
            open "$TARGET"
            exit 1
        fi

        # Strip Gatekeeper quarantine & provenance attributes recursively
        xattr -cr "$TMP_STAGING" 2>/dev/null || true

        # Verify bundle signature integrity before replacing the installed app
        if ! /usr/bin/codesign --verify --deep --strict "$TMP_STAGING" >/dev/null 2>&1; then
            rm -rf "$TMP_STAGING"
            open "$TARGET"
            exit 1
        fi

        if [ -d "$TARGET" ]; then
            mv "$TARGET" "$BACKUP" 2>/dev/null || rm -rf "$TARGET"
        fi

        if mv "$TMP_STAGING" "$TARGET" 2>/dev/null; then
            rm -rf "$BACKUP" 2>/dev/null || true
        elif [ -d "$BACKUP" ]; then
            # Rollback if move failed
            mv "$BACKUP" "$TARGET" 2>/dev/null || true
            open "$TARGET"
            exit 1
        fi

        # Ensure target is clean and executable
        xattr -cr "$TARGET" 2>/dev/null || true
        open "$TARGET"
        """

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        // "hopwatch-update" is $0; the three values follow as $1, $2, $3.
        process.arguments = ["-c", script, "hopwatch-update",
                             String(currentPID), targetPath, newAppPath]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            // Quitting now would leave the user with no app and nothing
            // running to bring one back. Stay open and say so.
            self.log.error("Could not start the update script: \(error.localizedDescription, privacy: .public)")
            self.errorMessage = "Couldn't start the installer. Please update manually."
            self.statusMessage = "Update failed"
            return
        }

        NSApp.terminate(nil)
    }
}

/// Helper delegate for downloading files with real progress reporting and cooperative Task cancellation.
private final class FileDownloader: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    var onProgress: (@Sendable (Double) -> Void)?
    private let lock = NSLock()
    private var continuation: CheckedContinuation<URL, Error>?
    private var session: URLSession?
    private var downloadTask: URLSessionDownloadTask?
    private var cancelled = false

    func download(from url: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        self.onProgress = progress
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if cancelled {
                    lock.unlock()
                    cont.resume(throwing: CancellationError())
                    return
                }
                self.continuation = cont
                let config = URLSessionConfiguration.default
                let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
                let task = session.downloadTask(with: url)
                self.session = session
                self.downloadTask = task
                lock.unlock()
                task.resume()
            }
        } onCancel: {
            self.cancel()
        }
    }

    private func cancel() {
        lock.lock()
        cancelled = true
        let taskToCancel = downloadTask
        let sessionToInvalidate = session
        let cont = continuation
        continuation = nil
        downloadTask = nil
        session = nil
        lock.unlock()
        taskToCancel?.cancel()
        sessionToInvalidate?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        session.finishTasksAndInvalidate()
        lock.lock()
        let isCancelled = cancelled
        let cont = continuation
        continuation = nil
        self.downloadTask = nil
        self.session = nil
        lock.unlock()
        guard !isCancelled, let cont else {
            try? FileManager.default.removeItem(at: location)
            return
        }
        if let http = downloadTask.response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: location)
            cont.resume(throwing: URLError(.badServerResponse))
            return
        }
        let tempTarget = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.moveItem(at: location, to: tempTarget)
            cont.resume(returning: tempTarget)
        } catch {
            cont.resume(throwing: error)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let fraction = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        onProgress?(min(0.95, max(0.05, fraction)))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        session.finishTasksAndInvalidate()
        lock.lock()
        let cont = continuation
        continuation = nil
        self.downloadTask = nil
        self.session = nil
        lock.unlock()
        if let cont {
            cont.resume(throwing: error ?? URLError(.badServerResponse))
        }
    }
}
