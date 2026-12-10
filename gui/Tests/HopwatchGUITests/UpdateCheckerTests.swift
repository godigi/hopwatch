import Testing
import Foundation
@testable import HopwatchGUI

@Suite("UpdateCheckerTests")
struct UpdateCheckerTests {

    @Test("semantic version parsing and ordering")
    func semanticVersionOrdering() {
        let v0_14_0 = SemanticVersion("0.14.0")
        let v0_14_1 = SemanticVersion("v0.14.1")
        let v0_15_0 = SemanticVersion("V0.15.0")
        let v1_0_0 = SemanticVersion("1.0.0")

        #expect(v0_14_0 < v0_14_1)
        #expect(v0_14_1 < v0_15_0)
        #expect(v0_15_0 < v1_0_0)
        #expect(SemanticVersion("v0.14.0") == v0_14_0)
        #expect(v1_0_0 > v0_15_0)

        // Pre-release or malformed tails
        let vWithTail = SemanticVersion("0.14.0-beta.1")
        #expect(vWithTail == v0_14_0)
    }

    @Test("only the extension of an asset name is trusted")
    func archiveExtensionIgnoresTheName() {
        #expect(UpdateChecker.archiveExtension(forAssetNamed: "Hopwatch-1.0.zip") == "zip")
        #expect(UpdateChecker.archiveExtension(forAssetNamed: "../../etc/Hopwatch.DMG") == "dmg")
        #expect(UpdateChecker.archiveExtension(forAssetNamed: "Hopwatch.tar.gz") == nil)
        #expect(UpdateChecker.archiveExtension(forAssetNamed: nil) == nil)
    }

    @Test("github release JSON decoding and short notes extraction")
    func releaseDecodingAndNotes() throws {
        let json = """
        {
            "tag_name": "v0.15.0",
            "name": "Netdiag 0.15.0 - Network Memory & Faster Scans",
            "body": "## What's Changed\\n* Added Network Memory historical comparisons\\n* Polished auto updater",
            "html_url": "https://github.com/godigi/netdiag/releases/tag/v0.15.0",
            "assets": [
                {
                    "id": 12345,
                    "name": "Netdiag-0.15.0.dmg",
                    "browser_download_url": "https://github.com/godigi/netdiag/releases/download/v0.15.0/Netdiag-0.15.0.dmg",
                    "size": 14500000,
                    "content_type": "application/x-apple-diskimage"
                },
                {
                    "id": 12346,
                    "name": "checksums.txt",
                    "browser_download_url": "https://github.com/godigi/netdiag/releases/download/v0.15.0/checksums.txt",
                    "size": 256,
                    "content_type": "text/plain"
                }
            ]
        }
        """

        let decoder = JSONDecoder()
        let release = try decoder.decode(GitHubRelease.self, from: json.data(using: .utf8)!)

        #expect(release.cleanVersion == "0.15.0")
        #expect(release.assets.count == 2)
        #expect(release.assets[0].isInstallableArchive)
        #expect(!release.assets[1].isInstallableArchive)
        #expect(release.shortReleaseNotes == "* Added Network Memory historical comparisons")
    }

    @Test("target app URL resolution")
    @MainActor
    func targetAppURLResolution() {
        let checker = UpdateChecker()
        let target = checker.targetAppURL
        #expect(target.path.hasSuffix("Netdiag.app") || target.path.hasSuffix("Hopwatch.app"))
    }

    @Test("asset selection prefers zip archive over dmg")
    func assetSelectionPrefersZip() throws {
        let json = """
        {
            "tag_name": "v1.2.1",
            "assets": [
                {
                    "id": 1,
                    "name": "Netdiag-1.2.1.dmg",
                    "browser_download_url": "https://example.com/Netdiag-1.2.1.dmg"
                },
                {
                    "id": 2,
                    "name": "Netdiag-1.2.1.zip",
                    "browser_download_url": "https://example.com/Netdiag-1.2.1.zip"
                }
            ]
        }
        """
        let decoder = JSONDecoder()
        let release = try decoder.decode(GitHubRelease.self, from: json.data(using: .utf8)!)

        let chosen = release.assets.first(where: { $0.name.lowercased().hasSuffix(".zip") })
            ?? release.assets.first(where: { $0.isInstallableArchive })

        #expect(chosen?.name == "Netdiag-1.2.1.zip")
        #expect(chosen?.browserDownloadUrl.absoluteString == "https://example.com/Netdiag-1.2.1.zip")
    }

    @Test("notification manager delivers update notifications")
    @MainActor
    func notificationManagerUpdateDelivery() {
        let nm = NotificationManager(notificationsEnabled: true, scope: .all)
        nm.setAuthorizedForTesting(true)

        var deliveredID: String?
        var deliveredTitle: String?
        var deliveredBody: String?
        nm.onPostNotification = { id, title, body, _ in
            deliveredID = id
            deliveredTitle = title
            deliveredBody = body
        }

        let sent = nm.deliverUpdateNotification(version: "1.2.1", shortNotes: "Fix latency jitter")
        #expect(sent == true)
        #expect(deliveredID == "netdiag.update.1.2.1")
        #expect(deliveredTitle == "Hopwatch Update Available")
        #expect(deliveredBody?.contains("1.2.1") == true)
        #expect(deliveredBody?.contains("Fix latency jitter") == true)
    }

    @Test("release bullet points cleans markdown and conventional commit prefixes")
    func releaseBulletPointsParsing() {
        let release = GitHubRelease(
            tagName: "v0.18.3",
            name: "Hopwatch 0.18.3",
            body: """
            ## What's Changed
            - fix(gui): taskbar icons not updating after an app's icon is changed
            * feat: global shortcut ⌥⌘N to summon menu bar
            • Fixed pinned folder icons flickering while being reordered by @contributor in https://github.com/godigi/hopwatch/pull/99
            - chore(release): bump version to 0.18.3 (#100)
            """,
            htmlUrl: nil,
            publishedAt: nil,
            assets: []
        )

        let bullets = release.releaseBulletPoints
        #expect(bullets.count == 4)
        #expect(bullets[0] == "Taskbar icons not updating after an app's icon is changed")
        #expect(bullets[1] == "Global shortcut ⌥⌘N to summon menu bar")
        #expect(bullets[2] == "Fixed pinned folder icons flickering while being reordered")
        #expect(bullets[3] == "Bump version to 0.18.3")
    }

    @Test("skipping an update version stores preference and resets active update")
    @MainActor
    func skipUpdateVersionBehavior() {
        let checker = UpdateChecker()
        checker.hasUpdate = true
        checker.availableRelease = GitHubRelease(
            tagName: "v1.99.0",
            name: "Hopwatch 1.99.0",
            body: "- Future release",
            htmlUrl: nil,
            publishedAt: nil,
            assets: []
        )

        checker.skipVersion("1.99.0")
        #expect(Defaults.skippedUpdateVersion == "1.99.0")
        #expect(checker.hasUpdate == false)
        #expect(checker.availableRelease == nil)
    }

    @Test("cancelling an in-flight install resets download state and restores release status")
    @MainActor
    func cancelInstallResetsDownloadState() {
        let checker = UpdateChecker()
        let release = GitHubRelease(
            tagName: "v2.1.0",
            name: "Hopwatch 2.1.0",
            body: "- New feature",
            htmlUrl: nil,
            publishedAt: nil,
            assets: []
        )
        checker.availableRelease = release
        checker.hasUpdate = true
        checker.isDownloading = true
        checker.downloadProgress = 0.62
        checker.statusMessage = "Downloading v2.1.0…"
        checker.errorMessage = "Previous transient error"

        checker.cancelInstall()

        #expect(checker.isDownloading == false)
        #expect(checker.downloadProgress == 0.0)
        #expect(checker.errorMessage == nil)
        #expect(checker.statusMessage == "Update available: v2.1.0")
        #expect(checker.availableRelease?.cleanVersion == "2.1.0")
    }

    @Test("skipping a version while downloading cancels the install cleanly")
    @MainActor
    func skipVersionCancelsInFlightDownload() {
        let checker = UpdateChecker()
        checker.availableRelease = GitHubRelease(
            tagName: "v2.2.0",
            name: "Hopwatch 2.2.0",
            body: "- Improvements",
            htmlUrl: nil,
            publishedAt: nil,
            assets: []
        )
        checker.hasUpdate = true
        checker.isDownloading = true
        checker.downloadProgress = 0.45

        checker.skipVersion("2.2.0")

        #expect(checker.isDownloading == false)
        #expect(checker.downloadProgress == 0.0)
        #expect(checker.hasUpdate == false)
        #expect(checker.availableRelease == nil)
        #expect(Defaults.skippedUpdateVersion == "2.2.0")
    }

    // MARK: - SHA-256 Checksum & Signing-Identity Verification (F4)

    @Test("SHA256SUMS manifest parser handles standard, binary-star, and path-prefixed entries")
    func sha256ManifestParsing() {
        let manifest = """
        # Hopwatch release checksums
        5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03  Hopwatch-1.26.0.zip
        ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789ABCDEF0123456789 *gui/build/Hopwatch.dmg
        not-a-valid-hash  ignored.zip
        """
        let parsed = UpdateChecker.parseSHA256Manifest(manifest)
        #expect(parsed.count == 2)
        #expect(parsed["Hopwatch-1.26.0.zip"] == "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03")
        #expect(parsed["Hopwatch.dmg"] == "abcdef0123456789abcdef0123456789abcdef0123456789abcdef0123456789")
    }

    @Test("archive checksum verification passes on exact match, rejects tampering, and skips missing manifest")
    func archiveChecksumVerification() throws {
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("hopwatch-sha256-test-\(UUID().uuidString).zip")
        try Data("hello\n".utf8).write(to: tmp)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let knownDigest = "5891b5b522d5df086d0ff0b110fbd9d21bb4fc7163af34d08286a2e846f6be03"
        #expect(try UpdateChecker.sha256Hex(ofFileAt: tmp) == knownDigest)

        // Exact match (case-insensitive) succeeds
        let matchingManifest = "\(knownDigest.uppercased())  Hopwatch-1.26.0.zip\n"
        try UpdateChecker.verifyArchiveChecksum(
            fileURL: tmp,
            assetName: "Hopwatch-1.26.0.zip",
            manifestText: matchingManifest
        )

        // Legacy release with no SHA256SUMS.txt degrades gracefully
        try UpdateChecker.verifyArchiveChecksum(
            fileURL: tmp,
            assetName: "Hopwatch-1.26.0.zip",
            manifestText: nil
        )

        // Mismatched hash throws checksumMismatch
        let tamperedManifest = String(repeating: "0", count: 64) + "  Hopwatch-1.26.0.zip\n"
        #expect(throws: UpdateChecker.UpdateVerificationError.checksumMismatch(
            asset: "Hopwatch-1.26.0.zip",
            expected: String(repeating: "0", count: 64),
            actual: knownDigest
        )) {
            try UpdateChecker.verifyArchiveChecksum(
                fileURL: tmp,
                assetName: "Hopwatch-1.26.0.zip",
                manifestText: tamperedManifest
            )
        }
    }

    @Test("signing identity parser and pinning rules enforce Team ID and prevent ad-hoc downgrade")
    func signingIdentityParsingAndPinning() {
        let devIDOutput = """
        Executable=/Applications/Hopwatch.app/Contents/MacOS/HopwatchGUI
        Identifier=com.godigi.hopwatch
        Authority=Developer ID Application: GoDigi LLC (TEAM123456)
        Authority=Developer ID Certification Authority
        Authority=Apple Root CA
        TeamIdentifier=TEAM123456
        """
        let devID = UpdateChecker.parseSigningIdentity(fromCodesignOutput: devIDOutput)
        #expect(devID.teamIdentifier == "TEAM123456")
        #expect(devID.authorities.first == "Developer ID Application: GoDigi LLC (TEAM123456)")
        #expect(devID.isDeveloperSigned)

        let adHocOutput = """
        Executable=/tmp/Hopwatch.app/Contents/MacOS/HopwatchGUI
        Identifier=com.godigi.hopwatch
        Signature=adhoc
        TeamIdentifier=not set
        """
        let adHoc = UpdateChecker.parseSigningIdentity(fromCodesignOutput: adHocOutput)
        #expect(adHoc.teamIdentifier == nil)
        #expect(adHoc.authorities.isEmpty)
        #expect(!adHoc.isDeveloperSigned)

        let otherTeam = UpdateChecker.SigningIdentity(teamIdentifier: "EVIL999999", authorities: ["Developer ID Application: Other"])
        let localCert = UpdateChecker.SigningIdentity(
            teamIdentifier: nil,
            authorities: ["Hopwatch Local Dev"],
            leafCertificateSHA256: String(repeating: "a", count: 64)
        )
        let sameNameDifferentKeyCert = UpdateChecker.SigningIdentity(
            teamIdentifier: nil,
            authorities: ["Hopwatch Local Dev"],
            leafCertificateSHA256: String(repeating: "b", count: 64)
        )
        let otherLocalCert = UpdateChecker.SigningIdentity(
            teamIdentifier: nil,
            authorities: ["Untrusted Self Signed"],
            leafCertificateSHA256: String(repeating: "c", count: 64)
        )

        // Same Team ID passes; different Team ID or ad-hoc downgrade is rejected
        #expect(UpdateChecker.signingIdentityMatches(current: devID, candidate: devID))
        #expect(!UpdateChecker.signingIdentityMatches(current: devID, candidate: otherTeam))
        #expect(!UpdateChecker.signingIdentityMatches(current: devID, candidate: adHoc))
        #expect(!UpdateChecker.signingIdentityMatches(current: devID, candidate: localCert))

        // Local self-signed cert pins to exact leaf cert SHA-256 (same CN with a different key is rejected!)
        #expect(UpdateChecker.signingIdentityMatches(current: localCert, candidate: localCert))
        #expect(UpdateChecker.signingIdentityMatches(current: localCert, candidate: devID))
        #expect(!UpdateChecker.signingIdentityMatches(current: localCert, candidate: sameNameDifferentKeyCert))
        #expect(!UpdateChecker.signingIdentityMatches(current: localCert, candidate: otherLocalCert))
        #expect(!UpdateChecker.signingIdentityMatches(current: localCert, candidate: adHoc))

        // Ad-hoc build accepts validly signed updates
        #expect(UpdateChecker.signingIdentityMatches(current: adHoc, candidate: devID))
        #expect(UpdateChecker.signingIdentityMatches(current: adHoc, candidate: adHoc))
    }
}
