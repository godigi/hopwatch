import SwiftUI
import UniformTypeIdentifiers

/// What has happened on this Mac's networks, as episodes rather than
/// transitions — the full history the dropdown's three-row timeline teases.
///
/// Reads `coordinator.eventLog` (the durable `EventStore`, not
/// `coordinator.events`, the unrelated CoreWLAN/NWPath watcher).
///
/// ── Why this is not a straight list of `eventLog.events` ───────────────
/// It was, and on a flapping link that made it useless. The store holds one
/// row per transition, so a fault that came and went six times in an
/// afternoon printed twelve rows — six "Minor packet loss to router" and
/// six "Resolved: Minor packet loss to router" — none of which said how
/// long any of them lasted. Twelve days of that is 329 rows and no
/// answer to "is this network bad?".
///
/// `ActivityEntry.fold` pairs each fired with its cleared and groups the
/// day's episodes per rule, so those twelve rows become one that reads
/// "Minor packet loss to router · 6 times · over 4m total". See that type's
/// header for the pairing rules and for why it states durations but judges
/// none of them.
struct ActivityView: View {
    enum FilterMode: String, CaseIterable, Identifiable, Sendable {
        case incidents = "Incidents"
        case repairs = "Repairs"
        case all = "All Activity"

        var id: String { rawValue }
    }

    struct DailySummary: Equatable, Sendable {
        let incidentCount: Int
        let repairCount: Int
        let totalDegradedSeconds: TimeInterval
        let text: String
        var hasIncidents: Bool { incidentCount > 0 }
    }

    enum DayItem: Identifiable, Equatable {
        case single(ActivityEntry)
        case routineGroup(id: String, entries: [ActivityEntry])

        var id: String {
            switch self {
            case .single(let entry): return entry.id
            case .routineGroup(let id, _): return id
            }
        }
    }

    @Environment(HopwatchCoordinator.self) private var coordinator

    @State private var filterMode: FilterMode = .all
    @State private var currentNetworkOnly = false
    @State private var searchQuery = ""
    @State private var expandedEntryIDs: Set<String> = []
    @State private var expandedRoutineGroupIDs: Set<String> = []
    @State private var showingClearConfirmation = false
    @State private var exportToast: String? = nil

    var body: some View {
        let sourceEvents = currentNetworkOnly
            ? coordinator.currentNetworkEvents(withinHours: nil)
            : coordinator.eventLog.events
        let allEntries = ActivityEntry.fold(sourceEvents)
        let modeFiltered = Self.filter(allEntries, mode: filterMode, isIssue: isIssue)
        let trimmedSearch = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let filteredEntries = trimmedSearch.isEmpty
            ? modeFiltered
            : modeFiltered.filter { matchesSearch($0, query: trimmedSearch) }
        let allDaysCount = days(of: allEntries).count
        let days = days(of: filteredEntries)
        let shouldCollapseRoutine = (filterMode == .all && trimmedSearch.isEmpty)

        return VStack(alignment: .leading, spacing: 0) {
            summaryCard(allEntries: allEntries, daysCount: allDaysCount)
            Divider()
            List {
                activeSection
                if days.isEmpty {
                    emptyState
                } else {
                    ForEach(days) { day in
                        let items = shouldCollapseRoutine
                            ? Self.collapseRoutineRuns(day.entries, isIssue: isIssue)
                            : day.entries.map(DayItem.single)
                        Section(day.label) {
                            ForEach(items) { item in
                                switch item {
                                case .single(let entry):
                                    ActivityRowContainer(
                                        entry: entry,
                                        isExpanded: expandedEntryIDs.contains(entry.id),
                                        onToggleExpand: {
                                            withAnimation(.easeInOut(duration: 0.18)) {
                                                if expandedEntryIDs.contains(entry.id) {
                                                    expandedEntryIDs.remove(entry.id)
                                                } else {
                                                    expandedEntryIDs.insert(entry.id)
                                                }
                                            }
                                        }
                                    )
                                case .routineGroup(let groupID, let entries):
                                    routineGroupRow(groupID: groupID, entries: entries)
                                }
                            }
                        }
                    }
                }
            }
        }
        .confirmationDialog(
            "Clear Activity History?",
            isPresented: $showingClearConfirmation,
            titleVisibility: .visible
        ) {
            Button("Clear All Activity", role: .destructive) {
                coordinator.clearEventLog()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This will permanently remove all recorded event episodes and transition history.")
        }
    }

    // MARK: - Summary Card

    private func summaryCard(allEntries: [ActivityEntry], daysCount: Int) -> some View {
        let issuesCount = allEntries.filter(isIssue).count
        let repairsCount = allEntries.filter(Self.isRepairOrAction).count
        let activeCount = coordinator.alerts.urgentActiveSorted.count
        let today = Self.dailySummary(entries: allEntries, isIssue: isIssue)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: activeCount > 0 ? "exclamationmark.triangle.fill" : (allEntries.isEmpty ? "clock" : (issuesCount > 0 ? "clock.arrow.circlepath" : "checkmark.shield.fill")))
                    .font(.system(size: 20))
                    .foregroundStyle(activeCount > 0 ? Theme.ColorToken.red : (allEntries.isEmpty ? Theme.ColorToken.muted : (issuesCount > 0 ? Theme.ColorToken.blue : Theme.ColorToken.green)))
                    .frame(width: 28, height: 28)

                VStack(alignment: .leading, spacing: 2) {
                    Text(Self.summaryTitle(activeCount: activeCount, issuesCount: issuesCount, allCount: allEntries.count))
                        .font(.headline)

                    Text(Self.summarySubtitle(allCount: allEntries.count, issuesCount: issuesCount, daysCount: daysCount))
                        .font(.caption)
                        .foregroundStyle(Theme.ColorToken.muted)
                }

                Spacer(minLength: 8)

                // Daily outage summary badge
                HStack(spacing: 6) {
                    Circle()
                        .fill(activeCount > 0 ? Theme.ColorToken.red : (today.hasIncidents ? Theme.ColorToken.amber : Theme.ColorToken.green))
                        .frame(width: 7, height: 7)
                    Text(today.text)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(activeCount > 0 ? Theme.ColorToken.red : (today.hasIncidents ? Theme.ColorToken.amber : Theme.ColorToken.green))
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    (activeCount > 0 ? Theme.ColorToken.redWash : (today.hasIncidents ? Theme.ColorToken.amberWash : Theme.ColorToken.greenWash)),
                    in: Capsule()
                )
            }

            // 3-way filter chips: Incidents / Repairs / All Activity
            HStack(spacing: 8) {
                filterChip(mode: .incidents, count: issuesCount, icon: "exclamationmark.triangle")
                filterChip(mode: .repairs, count: repairsCount, icon: "wrench.and.screwdriver")
                filterChip(mode: .all, count: allEntries.count, icon: "list.bullet")

                Spacer(minLength: 8)

                Picker("Scope", selection: $currentNetworkOnly) {
                    Text("All Networks").tag(false)
                    Text("Current Network").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(width: 210)
            }

            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.ColorToken.muted)
                    TextField("Search events, rules, IPs, or apps…", text: $searchQuery)
                        .textFieldStyle(.plain)
                        .font(.caption)
                    if !searchQuery.isEmpty {
                        Button {
                            searchQuery = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(Theme.ColorToken.muted)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Theme.ColorToken.cardBackground, in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.ColorToken.line, lineWidth: 1))

                Menu {
                    Button {
                        exportCSV()
                    } label: {
                        Label("Save as CSV (.csv)…", systemImage: "tablecells")
                    }
                    Button {
                        copyMarkdown()
                    } label: {
                        Label("Copy as Markdown", systemImage: "doc.on.doc")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 11))
                        Text("Export")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Theme.ColorToken.cardBackground, in: RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.ColorToken.line, lineWidth: 1))
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(allEntries.isEmpty)
                .opacity(allEntries.isEmpty ? 0.45 : 1.0)

                Button {
                    showingClearConfirmation = true
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 11))
                        .foregroundStyle(Theme.ColorToken.muted)
                        .padding(5)
                        .background(Theme.ColorToken.cardBackground, in: RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Theme.ColorToken.line, lineWidth: 1))
                }
                .buttonStyle(.plain)
                .help("Clear activity history…")
                .accessibilityLabel("Clear activity history")
            }

            if let toast = exportToast {
                let isError = toast.hasPrefix("Export failed")
                HStack(spacing: 6) {
                    Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(isError ? Theme.ColorToken.red : Theme.ColorToken.green)
                        .font(.system(size: 11))
                    Text(toast)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.ink)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(Theme.ColorToken.nodeBackground)
                .clipShape(Capsule())
                .overlay(Capsule().strokeBorder(isError ? Theme.ColorToken.red.opacity(0.4) : Theme.ColorToken.line, lineWidth: 1))
            }
        }
        .padding(12)
    }

    private func filterChip(mode: FilterMode, count: Int, icon: String) -> some View {
        let selected = (filterMode == mode)
        return Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                filterMode = mode
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .semibold))
                Text(mode.rawValue)
                    .font(.system(size: 11, weight: selected ? .semibold : .medium))
                Text("\(count)")
                    .font(.system(size: 10, weight: .semibold))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        selected ? Theme.ColorToken.blue.opacity(0.18) : Theme.ColorToken.neutralWash,
                        in: Capsule()
                    )
            }
            .foregroundStyle(selected ? Theme.ColorToken.blue : Theme.ColorToken.ink)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                selected ? Theme.ColorToken.blueWash : Theme.ColorToken.cardBackground,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(selected ? Theme.ColorToken.blue.opacity(0.45) : Theme.ColorToken.line, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func routineGroupRow(groupID: String, entries: [ActivityEntry]) -> some View {
        let isExpanded = expandedRoutineGroupIDs.contains(groupID)
        let previewTitles = Array(NSOrderedSet(array: entries.map(\.displaySummary)).compactMap { $0 as? String }.prefix(2)).joined(separator: ", ")

        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    if isExpanded {
                        expandedRoutineGroupIDs.remove(groupID)
                    } else {
                        expandedRoutineGroupIDs.insert(groupID)
                    }
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.muted)
                        .frame(width: 14)
                    Text("\(entries.count) routine events")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(Theme.ColorToken.muted)
                    if !previewTitles.isEmpty {
                        Text("· \(previewTitles)")
                            .font(.system(size: 11))
                            .foregroundStyle(Theme.ColorToken.quiet)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(Theme.ColorToken.cardBackground.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if isExpanded {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(entries) { entry in
                        ActivityRowContainer(
                            entry: entry,
                            isExpanded: expandedEntryIDs.contains(entry.id),
                            onToggleExpand: {
                                withAnimation(.easeInOut(duration: 0.18)) {
                                    if expandedEntryIDs.contains(entry.id) {
                                        expandedEntryIDs.remove(entry.id)
                                    } else {
                                        expandedEntryIDs.insert(entry.id)
                                    }
                                }
                            }
                        )
                    }
                }
                .padding(.leading, 14)
            }
        }
    }

    private func exportCSV() {
        let csv = coordinator.exportActivityCSV(currentNetworkOnly: currentNetworkOnly)
        let name = "Hopwatch-Activity-\(Date().formatted(.iso8601.year().month().day())).csv"
        let type = UTType.commaSeparatedText
        switch DiagnosticReportSharing.saveFile(content: csv, defaultName: name, contentType: type) {
        case .saved(let url):
            withAnimation {
                exportToast = "Saved \(url.lastPathComponent)"
            }
            Task {
                try? await Task.sleep(for: .seconds(2.5))
                withAnimation {
                    exportToast = nil
                }
            }
        case .failed(let message):
            withAnimation {
                exportToast = "Export failed: \(message)"
            }
            Task {
                try? await Task.sleep(for: .seconds(3.5))
                withAnimation {
                    exportToast = nil
                }
            }
        case .cancelled:
            break
        }
    }

    private func copyMarkdown() {
        let md = coordinator.exportActivityMarkdown(currentNetworkOnly: currentNetworkOnly)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        withAnimation {
            exportToast = "Activity copied as Markdown"
        }
        Task {
            try? await Task.sleep(for: .seconds(2))
            withAnimation {
                exportToast = nil
            }
        }
    }

    private func matchesSearch(_ entry: ActivityEntry, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let haystacks: [String?] = [
            entry.displaySummary,
            entry.summary,
            entry.ruleID,
            entry.kind,
            entry.detail,
            entry.extraDetail,
            entry.fromValue,
            entry.toValue,
            entry.trafficEvidence.map(\.name).joined(separator: " ")
        ]
        return haystacks.contains { text in
            guard let text else { return false }
            return text.localizedCaseInsensitiveContains(trimmed)
        }
    }

    static func summaryTitle(activeCount: Int, issuesCount: Int, allCount: Int) -> String {
        if activeCount > 0 {
            return "\(activeCount) Active Alert\(activeCount == 1 ? "" : "s") Now"
        }
        if allCount == 0 {
            return "No Activity Recorded Yet"
        }
        if issuesCount == 0 {
            return "Connection Stable & Quiet"
        }
        return "Network Activity History"
    }

    static func summarySubtitle(allCount: Int, issuesCount: Int, daysCount: Int) -> String {
        if allCount == 0 {
            return "Network transitions and disruptions will appear here as they are observed."
        }
        let span = max(daysCount, 1)
        let dayWord = span == 1 ? "day" : "days"
        if issuesCount == 0 {
            return "No packet loss, latency spikes, or disruptions observed across \(span) \(dayWord)"
        }
        return "\(issuesCount) incident\(issuesCount == 1 ? "" : "s") · \(allCount) total event\(allCount == 1 ? "" : "s") over \(span) \(dayWord)"
    }

    private func isIssue(_ entry: ActivityEntry) -> Bool {
        if entry.kind == "gap" || entry.kind == "wifi-roamed" || entry.kind == "rule-cleared"
            || entry.kind == "repair" || entry.kind == "recovery" || entry.kind == "check"
            || entry.kind == "scan" || entry.kind == "monitor-started" {
            return false
        }
        if let ruleID = entry.ruleID {
            let sev = coordinator.rulesCatalog.catalog?[ruleID]?.severity
            if sev == "info" { return false }
            return true
        }
        if entry.kind == "rule-fired" || entry.kind == "alert" || entry.kind == "vpn-disconnected" {
            return true
        }
        return false
    }

    static func isRepairOrAction(_ entry: ActivityEntry) -> Bool {
        entry.kind == "repair" || entry.kind == "recovery" || entry.kind == "check" || entry.kind == "scan"
    }

    static func isRoutine(_ entry: ActivityEntry, isIssue: (ActivityEntry) -> Bool) -> Bool {
        !isIssue(entry) && !isRepairOrAction(entry)
    }

    static func filter(
        _ entries: [ActivityEntry],
        mode: FilterMode,
        isIssue: (ActivityEntry) -> Bool
    ) -> [ActivityEntry] {
        switch mode {
        case .incidents:
            return entries.filter(isIssue)
        case .repairs:
            return entries.filter(isRepairOrAction)
        case .all:
            return entries
        }
    }

    static func dailySummary(
        entries: [ActivityEntry],
        now: Date = Date(),
        calendar: Calendar = .current,
        isIssue: (ActivityEntry) -> Bool
    ) -> DailySummary {
        let todayEntries = entries.filter { calendar.isDate($0.latest, inSameDayAs: now) }
        let todayIssues = todayEntries.filter(isIssue)
        let repairCount = todayEntries.filter(isRepairOrAction).count
        let totalSeconds = todayIssues.compactMap(\.totalDuration).reduce(0, +)

        let text: String
        if todayIssues.isEmpty {
            if repairCount > 0 {
                text = "No incidents today · \(repairCount) action\(repairCount == 1 ? "" : "s")"
            } else {
                text = "No incidents today · Quiet connection"
            }
        } else {
            let incWord = todayIssues.count == 1 ? "incident" : "incidents"
            var parts = ["\(todayIssues.count) \(incWord)"]
            if totalSeconds >= 60 {
                let mins = Int((totalSeconds / 60).rounded())
                parts.append("\(mins)m degraded today")
            } else if totalSeconds > 0 {
                parts.append("\(Int(totalSeconds.rounded()))s degraded today")
            } else {
                parts[0] = "\(todayIssues.count) \(incWord) today"
            }
            if repairCount > 0 {
                parts.append("\(repairCount) repair\(repairCount == 1 ? "" : "s")")
            }
            text = parts.joined(separator: " · ")
        }

        return DailySummary(
            incidentCount: todayIssues.count,
            repairCount: repairCount,
            totalDegradedSeconds: totalSeconds,
            text: text
        )
    }

    static func collapseRoutineRuns(
        _ entries: [ActivityEntry],
        isIssue: (ActivityEntry) -> Bool
    ) -> [DayItem] {
        var result: [DayItem] = []
        var routineBuffer: [ActivityEntry] = []

        func flushRoutine() {
            if routineBuffer.count >= 2 {
                let groupID = "routine-\(routineBuffer.first!.id)-\(routineBuffer.count)"
                result.append(.routineGroup(id: groupID, entries: routineBuffer))
            } else if let single = routineBuffer.first {
                result.append(.single(single))
            }
            routineBuffer.removeAll()
        }

        for entry in entries {
            if isRoutine(entry, isIssue: isIssue) {
                routineBuffer.append(entry)
            } else {
                flushRoutine()
                result.append(.single(entry))
            }
        }
        flushRoutine()
        return result
    }

    // MARK: - Active now

    @ViewBuilder
    private var activeSection: some View {
        let active = coordinator.alerts.urgentActiveSorted
        if !active.isEmpty {
            Section("Active now") {
                ForEach(active) { alert in
                    AlertStageCard(
                        alert: .init(
                            title: alert.title, body: alert.body,
                            raisedAt: alert.raisedAt, rules: alert.rules,
                            severityRank: alert.rules
                                .map(coordinator.severityRank(forRuleID:)).max() ?? 0,
                            id: alert.id,
                            isUrgent: alert.isUrgent),
                        onAction: {
                            if alert.id == "captive-portal" || alert.rules.contains("CP-1") || alert.rules.contains("N1c") {
                                coordinator.openPortalPage()
                            }
                        }
                    )
                    .listRowSeparator(.hidden)
                }
            }
        }
    }

    // MARK: - Empty state

    private var emptyState: some View {
        let hasSearch = !searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return ContentUnavailableView {
            Label(hasSearch ? "No Matching Activity" : "No Activity Yet",
                  systemImage: hasSearch ? "magnifyingglass" : "clock")
        } description: {
            Text(hasSearch
                 ? "No events match your current search filter."
                 : {
                     switch filterMode {
                     case .incidents:
                         return "No connection incidents have been recorded."
                     case .repairs:
                         return "No repair actions or manual checks have been recorded yet."
                     case .all:
                         return "Network transitions and alerts will appear here as they happen."
                     }
                 }())
        }
    }

    // MARK: - Day grouping

    struct DayGroup: Identifiable {
        let id: Date
        let label: String
        let entries: [ActivityEntry]
    }

    private func days(of entries: [ActivityEntry]) -> [DayGroup] {
        let calendar = Calendar.current
        var grouped: [Date: [ActivityEntry]] = [:]
        for entry in entries {
            let startOfDay = calendar.startOfDay(for: entry.latest)
            grouped[startOfDay, default: []].append(entry)
        }
        return grouped.keys.sorted(by: >).map { day in
            DayGroup(
                id: day,
                label: dayLabel(day),
                entries: (grouped[day] ?? []).sorted {
                    if $0.latest != $1.latest { return $0.latest > $1.latest }
                    return $0.earliest > $1.earliest
                }
            )
        }
    }

    private static let relativeDayFormatter: DateFormatter = {
        let df = DateFormatter()
        df.timeStyle = .none
        df.dateStyle = .medium
        df.doesRelativeDateFormatting = true
        return df
    }()

    private func dayLabel(_ day: Date) -> String {
        Self.relativeDayFormatter.string(from: day)
    }
}

// MARK: - Expandable Activity Row Container

struct ActivityRowContainer: View {
    let entry: ActivityEntry
    let isExpanded: Bool
    let onToggleExpand: () -> Void

    @State private var isHovered = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 10) {
                ActivityRow(entry: entry)

                Button(action: onToggleExpand) {
                    Image(systemName: isExpanded ? "chevron.up.circle.fill" : "info.circle")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isExpanded ? .blue : (isHovered ? .primary : .secondary.opacity(0.8)))
                }
                .buttonStyle(.plain)
                .help(isExpanded ? "Collapse details" : "Explain this activity & show more details")
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isExpanded ? Color.blue.opacity(0.06) : (isHovered ? Color.secondary.opacity(0.08) : Color.clear))
            )
            .contentShape(Rectangle())
            .onHover { isHovered = $0 }
            .onTapGesture { onToggleExpand() }

            if isExpanded {
                ActivityDetailCard(entry: entry)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                    .padding(.leading, 34)
                    .padding(.trailing, 6)
                    .padding(.bottom, 6)
            }
        }
    }
}
