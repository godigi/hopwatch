import Testing
import Foundation
import Sentry
@testable import HopwatchGUI

@Suite("CrashReporterTests")
struct CrashReporterTests {

    @Test("Sentry options configure crash handler and disable HTTP / network tracking")
    func sentryOptionsConfiguration() {
        let options = Options()
        CrashReporter.configure(options: options)

        #expect(options.enableCrashHandler == true)
        #expect(options.enableAppHangTracking == false)
        #expect(options.enableNetworkTracking == false)
        #expect(options.enableCaptureFailedRequests == false)
        #expect(options.enableNetworkBreadcrumbs == false)
        #expect(options.enableFileIOTracing == false)
        #expect(options.dsn == CrashReporter.dsn)
    }

    @Test("Sanitize redacts user home directory and username from crash payloads")
    func sanitizeRedactsPII() {
        let username = NSUserName()
        let homeDir = NSHomeDirectory()

        let event = Event()
        event.message = SentryMessage(formatted: "Crash while loading \(homeDir)/secret.json for \(username)")

        let exception = Exception(value: "Failed at \(homeDir)/App/main.swift", type: "Crash")
        event.exceptions = [exception, Exception(value: nil, type: "Missing reason")]

        let breadcrumb = Breadcrumb(level: .info, category: "file")
        breadcrumb.message = "Opened \(homeDir)/Documents/file.txt"
        event.breadcrumbs = [breadcrumb]

        let sanitized = CrashReporter.sanitize(event: event)

        #expect(sanitized.message?.formatted.contains(homeDir) == false)
        #expect(sanitized.message?.formatted.contains("/Users/<redacted>") == true)

        #expect(sanitized.exceptions?.first?.value?.contains(homeDir) == false)
        #expect(sanitized.exceptions?.first?.value?.contains("/Users/<redacted>") == true)

        #expect(sanitized.exceptions?.last?.type == "Missing reason")
        #expect(sanitized.exceptions?.last?.value == nil)

        #expect(sanitized.breadcrumbs?.first?.message?.contains(homeDir) == false)
        #expect(sanitized.breadcrumbs?.first?.message?.contains("/Users/<redacted>") == true)
    }

    @Test("Sanitize drops NSException user info and retains other contexts")
    func sanitizeDropsExceptionUserInfo() {
        let event = Event()
        event.context = [
            "user info": ["path": "/Users/example/Documents/input.json"],
            "os": ["name": "macOS"]
        ]

        let sanitized = CrashReporter.sanitize(event: event)

        #expect(sanitized.context?["user info"] == nil)
        #expect(sanitized.context?["os"]?["name"] as? String == "macOS")
    }

    @Test("Sanitize drops crash mechanism data and retains the mechanism type")
    func sanitizeDropsCrashMechanismData() {
        let event = Event()
        let exception = Exception(value: "Crash", type: "NSException")
        let mechanism = Mechanism(type: "nsexception")
        mechanism.data = ["crash_info_messages": ["Failed to open /Users/example/Documents/input.json"]]
        exception.mechanism = mechanism
        event.exceptions = [exception]

        let sanitized = CrashReporter.sanitize(event: event)

        #expect(sanitized.exceptions?.first?.mechanism?.data == nil)
        #expect(sanitized.exceptions?.first?.mechanism?.type == "nsexception")
    }
}
