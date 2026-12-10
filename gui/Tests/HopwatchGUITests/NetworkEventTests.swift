// This CLT-only toolchain (no Xcode.app — see Package.swift's header) does
// not ship XCTest.framework for macOS; only Swift Testing
// (CommandLineTools/Library/Developer/Frameworks/Testing.framework) is
// present. `import XCTest` fails to resolve here, so these tests use Swift
// Testing (`@Test` / `#expect`) instead — same four cases, same pure
// NetworkEvent helpers, no XCTest dependency.
import Foundation
import Testing
@testable import HopwatchGUI

struct NetworkEventTests {
    private func event(minutesAgo: Double, kind: String = "public-ip-changed",
                       summary: String = "s", now: Date) -> NetworkEvent {
        NetworkEvent(date: now.addingTimeInterval(-minutesAgo * 60),
                     kind: kind, summary: summary)
    }

    @Test func trimKeepsNewestFirstAndCaps() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let events = (0..<10).map { event(minutesAgo: Double($0), now: now) }
        let trimmed = NetworkEvent.trimmed(events.shuffled(), cap: 3)
        #expect(trimmed.count == 3)
        #expect(trimmed.map(\.date) == events.prefix(3).map(\.date))
    }

    @Test func timeSinceLastUsesNewestEvent() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let events = [event(minutesAgo: 30, now: now),
                      event(minutesAgo: 5, now: now)]
        #expect(NetworkEvent.timeSinceLast(events, now: now) == 300)
        #expect(NetworkEvent.timeSinceLast([], now: now) == nil)
    }

    @Test func withinFiltersByCutoff() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let events = [event(minutesAgo: 30, now: now),
                      event(minutesAgo: 25 * 60, now: now)]
        #expect(NetworkEvent.within(events, hours: 24, now: now).count == 1)
    }

    @Test func isRepeatCoalescesOnlyExactRecentDuplicates() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let newest = event(minutesAgo: 5, kind: "rule-fired",
                           summary: "Issue G2 detected", now: now)
        #expect(NetworkEvent.isRepeat(
            kind: "rule-fired", summary: "Issue G2 detected",
            date: now, in: [newest]))
        #expect(!NetworkEvent.isRepeat(
            kind: "rule-fired", summary: "Issue G3 detected",
            date: now, in: [newest]))
        #expect(!NetworkEvent.isRepeat(
            kind: "alert", summary: "Issue G2 detected",
            date: now, in: [newest]))
        #expect(!NetworkEvent.isRepeat(
            kind: "rule-fired", summary: "Issue G2 detected",
            date: now.addingTimeInterval(700), in: [newest]))
        #expect(!NetworkEvent.isRepeat(
            kind: "rule-fired", summary: "Issue G2 detected",
            date: now, in: []))
    }

    /// A rule that clears and immediately re-fires (a flap) must still be
    /// coalesced with the fired event two entries back — the scan has to
    /// look past the newest entry, not stop at it. `events` is
    /// newest-first, matching EventStore's invariant.
    @Test func isRepeatScansPastTheNewestEntryWithinTheWindow() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let firedSummary = "Issue G2 detected"
        let cleared = event(minutesAgo: 1, kind: "rule-cleared",
                            summary: "Issue G2 cleared", now: now)
        let fired = event(minutesAgo: 2, kind: "rule-fired",
                          summary: firedSummary, now: now)
        let events = [cleared, fired]

        #expect(NetworkEvent.isRepeat(
            kind: "rule-fired", summary: firedSummary,
            date: now, in: events))

        let longAgoCleared = event(minutesAgo: 11, kind: "rule-cleared",
                                   summary: "Issue G2 cleared", now: now)
        let longAgoFired = event(minutesAgo: 12, kind: "rule-fired",
                                 summary: firedSummary, now: now)
        #expect(!NetworkEvent.isRepeat(
            kind: "rule-fired", summary: firedSummary,
            date: now, in: [longAgoCleared, longAgoFired]))
    }

    @Test func timeSinceLastIgnoresMonitorStarted() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let restart = event(minutesAgo: 1, kind: "monitor-started",
                            summary: "Monitoring started", now: now)
        let change = event(minutesAgo: 30, kind: "public-ip-changed",
                           summary: "s", now: now)
        #expect(NetworkEvent.timeSinceLast([restart, change], now: now) == 1800)
        #expect(NetworkEvent.timeSinceLast([restart], now: now) == nil)
    }

    @Test func isRepeatDifferentiatesByNetwork() {
        let now = Date(timeIntervalSince1970: 1_000_000)
        let onNetA = NetworkEvent(date: now.addingTimeInterval(-300),
                                  kind: "rule-fired", summary: "Issue G2 detected",
                                  network: "wifi:mac=aa")
        #expect(NetworkEvent.isRepeat(
            kind: "rule-fired", summary: "Issue G2 detected", network: "wifi:mac=aa",
            date: now, in: [onNetA]))
        #expect(!NetworkEvent.isRepeat(
            kind: "rule-fired", summary: "Issue G2 detected", network: "wifi:mac=bb",
            date: now, in: [onNetA]))
        #expect(!NetworkEvent.isRepeat(
            kind: "rule-fired", summary: "Issue G2 detected", network: nil,
            date: now, in: [onNetA]))
    }

    @Test func decodingSupportsOptionalNetwork() throws {
        let withNetJSON = """
        {"id": "00000000-0000-0000-0000-000000000001", "date": 1000, "kind": "rule-fired", "summary": "test", "network": "wifi:mac=aa"}
        """.data(using: .utf8)!
        let withNet = try JSONDecoder().decode(NetworkEvent.self, from: withNetJSON)
        #expect(withNet.network == "wifi:mac=aa")

        let withoutNetJSON = """
        {"id": "00000000-0000-0000-0000-000000000002", "date": 1000, "kind": "rule-fired", "summary": "test"}
        """.data(using: .utf8)!
        let withoutNet = try JSONDecoder().decode(NetworkEvent.self, from: withoutNetJSON)
        #expect(withoutNet.network == nil)
    }

    @Test func monitorSampleDecodesGapS() throws {
        let withGapJSON = """
        {"seq": 5, "gap_s": 28800}
        """.data(using: .utf8)!
        let withGap = try JSONDecoder().decode(MonitorSample.self, from: withGapJSON)
        #expect(withGap.gapS == 28800)

        let nullGapJSON = """
        {"seq": 6, "gap_s": null}
        """.data(using: .utf8)!
        let nullGap = try JSONDecoder().decode(MonitorSample.self, from: nullGapJSON)
        #expect(nullGap.gapS == nil)
    }

    @Test func publicIPChangeWithFromToAndISP() throws {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let event = NetworkEvent(
            date: now,
            kind: "public-ip-changed",
            summary: "Public IP changed",
            fromValue: "198.51.100.7",
            toValue: "203.0.113.42",
            extraDetail: "Starlink"
        )

        let entries = ActivityEntry.fold([event])
        #expect(entries.count == 1)
        #expect(entries[0].kind == "public-ip-changed")
        #expect(entries[0].fromValue == "198.51.100.7")
        #expect(entries[0].toValue == "203.0.113.42")
        #expect(entries[0].extraDetail == "Starlink")
        #expect(entries[0].detail?.contains("198.51.100.7 → 203.0.113.42 · Starlink") == true)
    }

    @Test func publicIPAlertAbsorbedIntoEvent() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let changeEvent = NetworkEvent(
            date: now.addingTimeInterval(-5),
            kind: "public-ip-changed",
            summary: "Public IP changed",
            fromValue: "198.51.100.7",
            toValue: "203.0.113.42",
            extraDetail: "Comcast Cable"
        )
        let alertEvent = NetworkEvent(
            date: now,
            kind: "alert",
            summary: "Your public IP address changed",
            ruleID: "public-ip-changed"
        )

        let folded = ActivityEntry.fold([changeEvent, alertEvent])
        #expect(folded.count == 1, "Alert must be absorbed into event to prevent duplicate rows")
        #expect(folded[0].notified == true)
        #expect(folded[0].fromValue == "198.51.100.7")
        #expect(folded[0].toValue == "203.0.113.42")
        #expect(folded[0].extraDetail == "Comcast Cable")
        #expect(folded[0].detail?.contains("198.51.100.7 → 203.0.113.42 · Comcast Cable") == true)
    }

    @Test @MainActor func eventStoreExportCSVAndMarkdownAndClear() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let store = EventStore(directory: tempDir)

        store.record(
            kind: "rule-fired",
            summary: "Packet loss to router",
            ruleID: "G1",
            network: "ssid:HomeWiFi",
            extraDetail: "15% loss"
        )
        store.record(
            kind: "public-ip-changed",
            summary: "Public IP changed",
            network: "ssid:HomeWiFi",
            fromValue: "1.2.3.4",
            toValue: "5.6.7.8"
        )

        let csv = store.exportCSV()
        #expect(csv.contains("Timestamp,Kind,RuleID,Network,Summary,Detail,From,To,Evidence"))
        #expect(csv.contains("rule-fired,G1,ssid:HomeWiFi,Packet loss to router,15% loss,,,"))
        #expect(csv.contains("public-ip-changed,,ssid:HomeWiFi,Public IP changed,,1.2.3.4,5.6.7.8,"))

        let md = store.exportMarkdown(network: "HomeWiFi")
        #expect(md.contains("# Hopwatch Network Activity History"))
        #expect(md.contains("**Network:** HomeWiFi"))
        #expect(md.contains("Packet loss to router"))
        #expect(md.contains("G1"))

        store.clear()
        #expect(store.events.isEmpty)
        #expect(store.exportCSV().components(separatedBy: .newlines).count == 1)
        try? FileManager.default.removeItem(at: tempDir)
    }

    // MARK: - Activity Feed Filter Chips, Daily Summary & Routine Grouping (V2)

    @Test func activityFilterModesDailySummaryAndRoutineCollapse() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let yesterday = now.addingTimeInterval(-86_400)

        let incident1 = ActivityEntry(
            id: "inc-1", kind: "rule-fired", summary: "Severe internet packet loss",
            ruleID: "L1", latest: now.addingTimeInterval(-600), earliest: now.addingTimeInterval(-1200),
            occurrences: 2, totalDuration: 600, isOngoing: false, durationIsLowerBound: false
        )
        let incident2 = ActivityEntry(
            id: "inc-2", kind: "rule-fired", summary: "Router packet loss",
            ruleID: "G2", latest: now.addingTimeInterval(-300), earliest: now.addingTimeInterval(-540),
            occurrences: 1, totalDuration: 240, isOngoing: false, durationIsLowerBound: false
        )
        let yesterdayIncident = ActivityEntry(
            id: "inc-old", kind: "rule-fired", summary: "Old DNS issue",
            ruleID: "D1", latest: yesterday, earliest: yesterday,
            occurrences: 1, totalDuration: 120, isOngoing: false, durationIsLowerBound: false
        )
        let repair = ActivityEntry(
            id: "rep-1", kind: "repair", summary: "Reconnected Wi-Fi",
            ruleID: "WJ-1", latest: now.addingTimeInterval(-200), earliest: now.addingTimeInterval(-200),
            occurrences: 1, totalDuration: nil, isOngoing: false, durationIsLowerBound: false
        )
        let routine1 = ActivityEntry(
            id: "rt-1", kind: "wifi-roamed", summary: "Wi-Fi roamed to stronger AP",
            ruleID: nil, latest: now.addingTimeInterval(-120), earliest: now.addingTimeInterval(-120),
            occurrences: 1, totalDuration: nil, isOngoing: false, durationIsLowerBound: false
        )
        let routine2 = ActivityEntry(
            id: "rt-2", kind: "public-ip-changed", summary: "Public IP changed",
            ruleID: nil, latest: now.addingTimeInterval(-60), earliest: now.addingTimeInterval(-60),
            occurrences: 1, totalDuration: nil, isOngoing: false, durationIsLowerBound: false
        )

        let isIssue: (ActivityEntry) -> Bool = { $0.kind == "rule-fired" }
        let entries = [incident1, routine1, routine2, repair, incident2, yesterdayIncident]

        #expect(ActivityView.filter(entries, mode: .incidents, isIssue: isIssue).map(\.id) == ["inc-1", "inc-2", "inc-old"])
        #expect(ActivityView.filter(entries, mode: .repairs, isIssue: isIssue).map(\.id) == ["rep-1"])
        #expect(ActivityView.filter(entries, mode: .all, isIssue: isIssue).count == 6)

        // Daily summary counts only today's incidents & repairs and formats degraded minutes (600+240 = 840s = 14m)
        let summary = ActivityView.dailySummary(entries: entries, now: now, isIssue: isIssue)
        #expect(summary.incidentCount == 2)
        #expect(summary.repairCount == 1)
        #expect(summary.totalDegradedSeconds == 840)
        #expect(summary.text == "2 incidents · 14m degraded today · 1 repair")

        let cleanSummary = ActivityView.dailySummary(entries: [routine1, routine2], now: now, isIssue: isIssue)
        #expect(!cleanSummary.hasIncidents)
        #expect(cleanSummary.text == "No incidents today · Quiet connection")

        // Collapsing consecutive routine runs groups routine1+routine2 while leaving incidents and repairs ungrouped
        let collapsed = ActivityView.collapseRoutineRuns([incident1, routine1, routine2, repair, routine1], isIssue: isIssue)
        #expect(collapsed.count == 4)
        if case .single(let first) = collapsed[0] { #expect(first.id == "inc-1") } else { Issue.record("Expected single incident") }
        if case .routineGroup(_, let grouped) = collapsed[1] {
            #expect(grouped.map(\.id) == ["rt-1", "rt-2"])
        } else {
            Issue.record("Expected routineGroup for 2 consecutive routine entries")
        }
        if case .single(let rep) = collapsed[2] { #expect(rep.id == "rep-1") } else { Issue.record("Expected single repair") }
        if case .single(let trailing) = collapsed[3] { #expect(trailing.id == "rt-1") } else { Issue.record("Expected single trailing routine entry") }
    }
}

