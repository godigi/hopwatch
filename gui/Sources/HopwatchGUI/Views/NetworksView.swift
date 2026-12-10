import SwiftUI

/// Two columns: a list of networks on the left, everything about the
/// selected one on the right.
///
/// The previous design was a `NavigationStack` of network cards — each
/// card carried its stats inline and a "Browse Checks" link that pushed a
/// second screen for the run list, which pushed a third for a single run.
/// Three screens deep to read one check. This collapses to one: the list
/// is just names (clickable, searchable, arrow-key cycleable), and the
/// right pane shows the stats, the controls, and the checks together.
/// Clicking a check swaps the right pane to its detail with a back button
/// — still one screen, no navigation push.
///
/// Neither rename nor merge is a nicety. Without Location Services every
/// Wi-Fi network on this machine has the ISP name as its label (the CLI
/// records no SSID without a Location grant), so a rename is the only way
/// to tell home from the office. And `helpers/history.py` deliberately
/// refuses to guess when its bridge heuristic is ambiguous — leaving two
/// groups apart rather than merging them wrongly — so a manual merge is
/// the honest completion of that refusal, not a workaround for it.
struct NetworksView: View {
    @Environment(HopwatchCoordinator.self) private var coordinator
    @State private var searchQuery = ""
    /// The network the right pane is about. Bound to the List's selection,
    /// so clicking a row or pressing arrow keys updates it immediately.
    @State private var selectedNetworkID: String?
    /// Set when a selection existed and the user cleared it (cmd-click or
    /// a click on empty list space). Stops `selectCurrentNetworkIfNeeded`
    /// from re-selecting the current network on the next monitor sample —
    /// a pane the user emptied on purpose must stay empty.
    @State private var userDeselected = false
    /// When set, the right pane shows this check's detail instead of the
    /// network overview. Set by clicking a row in the checks list; cleared
    /// by the back button. A state change in the right pane, not a
    /// navigation push — the list column never moves.
    @State private var selectedRunRoute: RunRoute?
    @State private var editingName = false
    @State private var draftName = ""
    @State private var editingNoteForNetworkID: String? = nil
    @State private var draftNoteText: String = ""
    @State private var mergeSource: HistoryDocument.Network?
    @State private var problemsOnly = false
    @State private var exportToast: String? = nil

    enum CheckScope: String, CaseIterable, Identifiable {
        case all = "All checks"
        case fullOnly = "Full checks"
        var id: String { rawValue }
    }
    @State private var checkScope = CheckScope.all
    @State private var expandedGroupIDs: Set<String> = []

    private var store: HistoryStore { coordinator.history }

    /// The recency-ordered list, narrowed to the search query. Empty-query
    /// returns the full list unchanged; matching is case- and
    /// diacritic-insensitive so "comcast" finds "Comcast" and "café" finds
    /// "Cafe" without the user having to type either precisely.
    private var visibleNetworks: [HistoryDocument.Network] {
        let all = store.mergedNetworksByRecency
        let trimmed = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return all }
        let needle = trimmed.folding(options: [.caseInsensitive, .diacriticInsensitive],
                                     locale: .current)
        return all.filter { net in
            haystack(for: net)
                .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
                .contains(needle)
        }
    }

    private var currentNetworks: [HistoryDocument.Network] {
        visibleNetworks.filter { isCurrent($0) }
    }

    private var previousNetworks: [HistoryDocument.Network] {
        visibleNetworks.filter { !isCurrent($0) }
    }

    private func isWiFi(_ net: HistoryDocument.Network) -> Bool {
        net.id.starts(with: "wifi:")
            || net.id.starts(with: "ssid:")
            || !net.ssids.isEmpty
            || (net.metricSamples["wifi_rssi_dbm"] ?? 0) > 0
            || (net.metricSamples["wifi_rssi"] ?? 0) > 0
            || (isCurrent(net) && coordinator.linkIsWiFi)
    }

    private func isEthernet(_ net: HistoryDocument.Network) -> Bool {
        guard !isWiFi(net) else { return false }
        return net.id.starts(with: "lan:")
            || net.id.starts(with: "eth:")
            || (isCurrent(net) && !coordinator.linkIsWiFi && !coordinator.linkIsDown)
    }

    private func formattedBridgedID(_ raw: String) -> String {
        if raw.hasPrefix("ssid:") { return String(raw.dropFirst(5)) }
        if raw.hasPrefix("gw:")   { return "gateway \(raw.dropFirst(3))" }
        if raw.hasPrefix("mac:")  { return "router \(raw.dropFirst(4))" }
        return raw
    }

    private func networkTypeIcon(_ net: HistoryDocument.Network) -> String {
        if isWiFi(net) { return "wifi" }
        if isEthernet(net) { return "cable.connector" }
        return "network"
    }

    private func networkDetailSubtitle(_ net: HistoryDocument.Network) -> String {
        var parts: [String] = []
        if !net.ssids.isEmpty {
            parts.append("SSID: " + net.ssids.joined(separator: ", "))
        }
        if !net.gateways.isEmpty {
            parts.append("Gateway: " + net.gateways.joined(separator: ", "))
        }
        if !net.isps.isEmpty {
            parts.append("ISP: " + net.isps.joined(separator: ", "))
        }
        return parts.joined(separator: " · ")
    }

    /// Every string a user might search for this network by, joined so one
    /// `contains` covers them all. The display name leads, because a
    /// user-assigned rename is the thing the user themselves will type.
    /// Includes the raw (uncleaned) label so searching for the full
    /// "SPACEX-STARLINK via 192.168.50.1" still works even though
    /// `displayName` now strips the " via ..." suffix.
    private func haystack(for net: HistoryDocument.Network) -> String {
        var parts: [String] = [store.displayName(for: net.id), net.label, net.id]
        parts += net.ssids
        parts += net.gateways
        parts += net.isps
        parts += net.bridgedFrom
        return parts.filter { !$0.isEmpty }.joined(separator: " ")
    }

    var body: some View {
        HStack(spacing: 0) {
            listColumn
            Divider()
            detailColumn
        }
        .onAppear {
            selectCurrentNetworkIfNeeded()
        }
        .task {
            if store.document.networks.isEmpty { await store.load() }
            selectCurrentNetworkIfNeeded()
        }
        // The `.task` above usually runs before the monitor's first
        // sample arrives, so the default selection can't find the current
        // network yet and the pane opens on "Select a network". Re-apply
        // on every sample until a selection exists.
        .onChange(of: coordinator.liveSample?.seq) { _, _ in
            selectCurrentNetworkIfNeeded()
        }
        .onChange(of: selectedNetworkID) { old, new in
            editingName = false
            editingNoteForNetworkID = nil
            if old != new { selectedRunRoute = nil }
            if old != nil && new == nil { userDeselected = true }
            if new != nil { userDeselected = false }
        }
        .sheet(item: $mergeSource) { source in
            MergeSheet(source: source) { destination in
                store.merge(source.id, into: destination)
                if selectedNetworkID == source.id {
                    selectedNetworkID = destination
                }
                mergeSource = nil
            } onCancel: {
                mergeSource = nil
            }
            .environment(coordinator)
        }
    }

    // MARK: - Left column: the network list

    private var listColumn: some View {
        VStack(spacing: 0) {
            if store.isLoading && store.document.networks.isEmpty {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Loading networks…")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            if coordinator.linkIsWiFi && !coordinator.locationPermissions.isAuthorized
                && (coordinator.liveSample?.link.ssid == nil || coordinator.liveSample?.link.ssid?.isEmpty == true) {
                HStack(spacing: 6) {
                    Image(systemName: "location.slash.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                    Text("SSIDs hidden by macOS")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button(coordinator.locationPermissions.isDeniedOrRestricted ? "Settings" : "Enable") {
                        if coordinator.locationPermissions.isDeniedOrRestricted {
                            coordinator.locationPermissions.openSystemSettings()
                        } else {
                            coordinator.locationPermissions.requestOrOpenSettings()
                        }
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.blue)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
                .background(Color.orange.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 6))
                .padding(.horizontal, 10)
                .padding(.top, 6)
                .padding(.bottom, 2)
            }
            List(selection: $selectedNetworkID) {
                if !store.isLoading && store.document.networks.isEmpty {
                    Text("No networks recorded yet. Run a check to start building history.")
                        .foregroundStyle(.secondary)
                } else if visibleNetworks.isEmpty {
                    Text("No networks match \"\(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines))\"")
                        .foregroundStyle(.secondary)
                } else {
                    if !currentNetworks.isEmpty {
                        Section {
                            ForEach(currentNetworks) { net in
                                networkListRow(net, isActive: true)
                            }
                        } header: {
                            HStack(spacing: 6) {
                                Text("ACTIVE CONNECTION")
                                    .font(.system(size: 10, weight: .bold))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Circle()
                                    .fill(Color.green)
                                    .frame(width: 6, height: 6)
                            }
                        }
                    }

                    if !previousNetworks.isEmpty {
                        Section {
                            ForEach(previousNetworks) { net in
                                networkListRow(net, isActive: false)
                            }
                        } header: {
                            Text(currentNetworks.isEmpty ? "ALL NETWORKS" : "PREVIOUS NETWORKS")
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .searchable(text: $searchQuery, placement: .toolbar,
                        prompt: "Search by name, SSID, gateway or ISP")
        }
        .frame(width: 250)
    }

    private func networkListRow(_ net: HistoryDocument.Network, isActive: Bool) -> some View {
        let runs = allNetworkRuns(net)
        let activeSpeed: (down: Double, up: Double)? = {
            if isActive, let current = coordinator.currentSpeedTest, let down = current.speed.downMbps {
                return (down: down, up: current.speed.upMbps ?? 0)
            }
            return nil
        }()
        let activeLive: (gatewayLatency: Double?, internetLatency: Double?, jitter: Double?)? = {
            if isActive, let sample = coordinator.liveSample {
                return (gatewayLatency: sample.gateway.rttAvgMs,
                        internetLatency: sample.internet.rttAvgMs,
                        jitter: coordinator.currentJitter ?? sample.gateway.rttJitterMs)
            }
            return nil
        }()
        let mem = NetworkHistoryStore.memory(
            for: net,
            displayName: store.displayName(for: net.id),
            runs: runs,
            activeSpeedTest: activeSpeed,
            activeLiveMetrics: activeLive
        )
        return HStack(alignment: .center, spacing: 8) {
            Image(systemName: networkTypeIcon(net))
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isActive ? .green : .secondary)
                .frame(width: 18)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Text(store.displayName(for: net.id))
                        .fontWeight(isActive ? .semibold : .regular)
                        .lineLimit(1)

                    if isActive {
                        Text("Active")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Color.green.opacity(0.15), in: Capsule())
                    }

                    Spacer(minLength: 4)

                    if let last = net.lastSeenDate {
                        Text(RelativeTime.string(from: last))
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .help("Last seen \(last.formatted(date: .abbreviated, time: .shortened))")
                    }
                }

                if let note = store.note(for: net.id), !note.isEmpty {
                    HStack(spacing: 3) {
                        Image(systemName: "note.text")
                            .font(.system(size: 8))
                            .foregroundStyle(.blue)
                        Text(note)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                } else if !mem.summaryChipText.isEmpty {
                    Text(mem.summaryChipText)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else if !net.gateways.isEmpty {
                    Text(net.gateways.joined(separator: ", "))
                        .font(.system(size: 10))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 3)
        .tag(net.id)
    }

    // MARK: - Right column: detail pane

    @ViewBuilder
    private var detailColumn: some View {
        if let route = selectedRunRoute {
            checkDetail(route)
        } else if let id = selectedNetworkID,
                  let net = visibleNetworks.first(where: { $0.id == id }) ?? store.mergedNetworksByRecency.first(where: { $0.id == id }) {
            networkOverview(net)
        } else {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "network")
                    .font(.system(size: 36))
                    .foregroundStyle(.tertiary)
                Text("Select a Network")
                    .font(.headline)
                    .foregroundStyle(.secondary)
                Text("Choose a network from the sidebar to inspect baseline performance and run history.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                Spacer()
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Network overview (header + stats + controls + checks)

    private func networkOverview(_ net: HistoryDocument.Network) -> some View {
        let runs = allNetworkRuns(net)
        let isActive = isCurrent(net)
        let activeSpeed: (down: Double, up: Double)? = {
            if isActive, let current = coordinator.currentSpeedTest, let down = current.speed.downMbps {
                return (down: down, up: current.speed.upMbps ?? 0)
            }
            return nil
        }()
        let activeLive: (gatewayLatency: Double?, internetLatency: Double?, jitter: Double?)? = {
            if isActive, let sample = coordinator.liveSample {
                return (gatewayLatency: sample.gateway.rttAvgMs,
                        internetLatency: sample.internet.rttAvgMs,
                        jitter: coordinator.currentJitter ?? sample.gateway.rttJitterMs)
            }
            return nil
        }()
        let mem = NetworkHistoryStore.memory(
            for: net,
            displayName: store.displayName(for: net.id),
            runs: runs,
            activeSpeedTest: activeSpeed,
            activeLiveMetrics: activeLive
        )
        // Build a strictly historical baseline (without active live fallbacks)
        // so we never compare a live sample against itself on a brand-new network.
        let historicalBaseline = NetworkHistoryStore.memory(
            for: net,
            displayName: store.displayName(for: net.id),
            runs: runs
        )
        let hasStoredBaseline = historicalBaseline.typicalGatewayLatencyMs != nil
            || historicalBaseline.typicalDownMbps != nil
        let comp: NetworkComparison? = {
            if isActive, !coordinator.linkIsDown, hasStoredBaseline, let latest = coordinator.liveSample {
                return NetworkHistoryStore.compare(
                    sample: latest,
                    baseline: historicalBaseline,
                    fallbackDownMbps: coordinator.currentSpeedTest?.speed.downMbps
                )
            }
            return nil
        }()
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                networkHeader(net)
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
                networkNotesCard(net)
                NetworkDetailCard(memory: mem, comparison: comp, showHeader: false, showCardTitle: true)
                if !net.bridgedFrom.isEmpty {
                    HStack(spacing: 6) {
                        Image(systemName: "arrow.triangle.branch")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        Text("Includes merged records from: \(net.bridgedFrom.map(formattedBridgedID).joined(separator: ", "))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 4)
                }
                Divider()
                    .padding(.vertical, 2)
                checksList(net)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func networkHeader(_ net: HistoryDocument.Network) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 10) {
                Image(systemName: networkTypeIcon(net))
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(isCurrent(net) ? .green : .blue)
                    .frame(width: 28, height: 28)
                    .padding(5)
                    .background(
                        (isCurrent(net) ? Color.green : Color.blue).opacity(0.12),
                        in: RoundedRectangle(cornerRadius: 8)
                    )

                if editingName {
                    HStack(spacing: 8) {
                        TextField("Network name", text: $draftName)
                            .textFieldStyle(.roundedBorder)
                            .frame(maxWidth: 240)
                            .onSubmit { commitRename(net) }
                        Button("Save") { commitRename(net) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        Button("Cancel") { editingName = false }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                } else {
                    Text(store.displayName(for: net.id))
                        .font(.title2.weight(.bold))
                        .lineLimit(1)
                }

                Spacer()

                if !editingName {
                    HStack(spacing: 8) {
                        Button {
                            exportHistory(net)
                        } label: {
                            Label("Export CSV…", systemImage: "square.and.arrow.down")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help("Export all recorded checks for this network as CSV")

                        let canRename = store.canRename(net.id)
                        Button {
                            editingName = true
                            draftName = store.displayName(for: net.id)
                        } label: {
                            Label("Rename", systemImage: "pencil")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canRename)
                        .help(canRename
                              ? "Give this network a custom name"
                              : "Networks identified only by a private router IP cannot be renamed. Merge with another record or enable Location Services for Wi-Fi names.")

                        let canMerge = store.mergedNetworksByRecency.count > 1
                        Button {
                            mergeSource = net
                        } label: {
                            Label("Merge…", systemImage: "arrow.triangle.merge")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!canMerge)
                        .help(canMerge
                              ? "Merge this network's history into another recorded network"
                              : "At least two recorded networks are needed to merge.")

                        if store.manualMerges.values.contains(net.id) {
                            Button("Unmerge") {
                                unmergeInto(net)
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .fixedSize()
                }
            }

            // Subtitle metadata: Badges row, plus SSID / Gateway / ISP and date range seen
            let isPortal = Defaults.portalNetworks.contains(net.id) || net.ssids.contains { Defaults.portalNetworks.contains("ssid:\($0)") }
            let hasBadges = isCurrent(net) || isWiFi(net) || isEthernet(net) || net.synthesized || isPortal
            if hasBadges {
                HStack(spacing: 6) {
                    if isCurrent(net) {
                        HStack(spacing: 4) {
                            Circle().fill(Color.green).frame(width: 6, height: 6)
                            Text("Active Now")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.green)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(Color.green.opacity(0.15), in: Capsule())
                        .fixedSize()
                    }

                    if isWiFi(net) {
                        Label("Wi-Fi", systemImage: "wifi")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.1), in: Capsule())
                            .fixedSize()
                    } else if isEthernet(net) {
                        Label("Ethernet", systemImage: "cable.connector")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.1), in: Capsule())
                            .fixedSize()
                    }

                    if net.synthesized {
                        Text("Inferred")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.secondary.opacity(0.1), in: Capsule())
                            .help("Grouped by inference — these runs predate network identity, or were bridged by matching gateway and ISP.")
                            .fixedSize()
                    }

                    if isPortal {
                        HStack(spacing: 3) {
                            Image(systemName: "lock.shield")
                                .font(.system(size: 9, weight: .semibold))
                            Text("Portal")
                                .font(.caption2.weight(.medium))
                        }
                        .foregroundStyle(.orange)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.12), in: Capsule())
                        .help("This network requires a captive portal sign-in.")
                        .fixedSize()
                    }
                }
            }

            let subtitle = networkDetailSubtitle(net)
            let hasDate = net.firstSeenDate != nil && net.lastSeenDate != nil
            if !subtitle.isEmpty || hasDate {
                HStack(spacing: 6) {
                    if !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    if hasDate {
                        if !subtitle.isEmpty {
                            Text("·")
                                .font(.caption)
                                .foregroundStyle(.tertiary)
                        }
                        Text("Seen \(dateRange(net))")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    // MARK: - Network Notes Card

    @ViewBuilder
    private func networkNotesCard(_ net: HistoryDocument.Network) -> some View {
        let isEditing = editingNoteForNetworkID == net.id
        let note = store.note(for: net.id)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "note.text")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.blue)
                Text("Network Notes")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                if !isEditing {
                    Button(note == nil ? "Add Note" : "Edit") {
                        draftNoteText = note ?? ""
                        editingNoteForNetworkID = net.id
                    }
                    .buttonStyle(.plain)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.blue)
                }
            }

            if isEditing {
                VStack(alignment: .trailing, spacing: 6) {
                    TextField("Add notes, credentials or location details…", text: $draftNoteText, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(2...4)

                    HStack(spacing: 6) {
                        Button("Cancel") {
                            editingNoteForNetworkID = nil
                        }
                        .controlSize(.small)

                        Button("Save") {
                            store.setNote(draftNoteText, for: net.id)
                            editingNoteForNetworkID = nil
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                    }
                }
            } else if let note, !note.isEmpty {
                Text(note)
                    .font(.callout)
                    .foregroundStyle(Theme.ColorToken.ink)
                    .padding(.top, 2)
            } else {
                Text("No custom notes saved for this network. Add notes for passwords, router locations, or IT policies.")
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .padding(.top, 2)
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10)
                .fill(Color(nsColor: .controlBackgroundColor))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
                )
        )
    }

    private func exportHistory(_ net: HistoryDocument.Network) {
        let csv = store.exportNetworkHistoryCSV(networkID: net.id)
        let safeName = store.displayName(for: net.id)
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        let name = "\(safeName)-history.csv"
        switch DiagnosticReportSharing.saveFile(
            content: csv,
            defaultName: name,
            contentType: .commaSeparatedText
        ) {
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

    // MARK: - Checks list (inline, no navigation push)

    private func checksList(_ net: HistoryDocument.Network) -> some View {
        let runs = visibleRuns(for: net)
        let groups = RunGroup.coalesce(runs)
        let days = DaySection.group(groups)

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text("SAVED DIAGNOSTIC CHECKS")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text("\(runs.count)")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                .fixedSize()

                Spacer()

                Picker("Scope", selection: $checkScope) {
                    Text("All").tag(CheckScope.all)
                    Text("Full checks").tag(CheckScope.fullOnly)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 140)

                Toggle("Issues only", isOn: $problemsOnly)
                    .toggleStyle(.checkbox)
                    .controlSize(.small)
                    .fixedSize()
            }
            .padding(.bottom, 2)

            if days.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: problemsOnly ? "checkmark.shield" : "network.slash")
                        .font(.system(size: 26))
                        .foregroundStyle(problemsOnly ? .green : .secondary)

                    Text(problemsOnly ? "No Issues on This Network" : "No Checks Recorded")
                        .font(.subheadline.weight(.semibold))

                    Text(problemsOnly
                         ? "All recorded checks for this network passed without any detected warnings or disruptions."
                         : (checkScope == .fullOnly && !networkRuns(net).isEmpty
                            ? "No full checks recorded yet. Partial or speed-only runs exist."
                            : "Run a check from the Overview tab to analyze and record performance on this network."))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)

                    if checkScope == .fullOnly && !networkRuns(net).isEmpty {
                        Button("Show all checks (\(networkRuns(net).count) recorded)") {
                            checkScope = .all
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.top, 4)
                    }
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
                .padding(.horizontal, 16)
                .background(
                    RoundedRectangle(cornerRadius: 10)
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
                        )
                )
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    ForEach(days) { day in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(day.label.uppercased())
                                .font(.system(size: 10, weight: .bold))
                                .kerning(0.5)
                                .foregroundStyle(.secondary)
                                .padding(.top, 4)

                            VStack(spacing: 0) {
                                ForEach(day.groups) { group in
                                    runGroupRow(group, net)
                                    if group.id != day.groups.last?.id {
                                        Divider()
                                            .padding(.leading, 26)
                                    }
                                }
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 10)
                                    .fill(Color(nsColor: .controlBackgroundColor))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 10)
                                            .stroke(Color.secondary.opacity(0.12), lineWidth: 1)
                                    )
                            )
                        }
                    }
                }
            }
        }
    }

    private func runGroupRow(_ group: RunGroup, _ net: HistoryDocument.Network) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            if group.isSingle {
                checkRow(group.leadRun, net)
            } else {
                coalescedGroupHeader(group, net)
                if expandedGroupIDs.contains(group.id) {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(group.runs) { run in
                            checkRow(run, net, isNested: true)
                        }
                    }
                    .padding(.leading, 26)
                    .padding(.top, 2)
                    .padding(.bottom, 4)
                }
            }
        }
    }

    private func coalescedGroupHeader(_ group: RunGroup, _ net: HistoryDocument.Network) -> some View {
        let isExpanded = expandedGroupIDs.contains(group.id)
        return HStack(alignment: .firstTextBaseline, spacing: 10) {
            Image(systemName: group.health.symbol)
                .foregroundStyle(group.health.tint)
                .frame(width: 16)
            Text(group.timeDescription)
                .monospacedDigit()
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(minWidth: 80, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(checkHeadline(for: group.leadRun))
                        .foregroundStyle(group.leadRun.diagnosisCount == 0 ? .secondary : .primary)
                        .lineLimit(1)
                    Text("· \(group.count) identical checks")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                if !group.rules.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(group.rules, id: \.self) { rule in
                            RuleChip(ruleID: rule)
                        }
                    }
                }
            }
            Spacer()
            Button {
                if isExpanded {
                    expandedGroupIDs.remove(group.id)
                } else {
                    expandedGroupIDs.insert(group.id)
                }
            } label: {
                HStack(spacing: 3) {
                    Text(isExpanded ? "Hide" : "\(group.count) runs")
                        .font(.caption2)
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(Color.secondary.opacity(0.1))
                .clipShape(RoundedRectangle(cornerRadius: 4))
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture {
            if isExpanded {
                expandedGroupIDs.remove(group.id)
            } else {
                expandedGroupIDs.insert(group.id)
            }
        }
    }

    private func checkRow(_ run: HistoryDocument.Run, _ net: HistoryDocument.Network, isNested: Bool = false) -> some View {
        Group {
            if let runID = run.runID {
                Button {
                    selectedRunRoute = RunRoute(runID: runID, networkID: net.id)
                } label: {
                    checkRowContent(run, isNested: isNested)
                }
                .buttonStyle(.plain)
            } else {
                checkRowContent(run, isNested: isNested)
                    .help("This check can't be opened — the hopwatch CLI that recorded it predates run IDs.")
            }
        }
    }

    private func checkRowContent(_ run: HistoryDocument.Run, isNested: Bool = false) -> some View {
        HStack(alignment: .center, spacing: 10) {
            Image(systemName: run.health.symbol)
                .foregroundStyle(run.health.tint)
                .frame(width: 16)
            Text(run.date.formatted(date: .omitted, time: .shortened))
                .monospacedDigit()
                .font(isNested ? .caption2 : .body)
                .foregroundStyle(isNested ? .secondary : .primary)
                .frame(width: 76, alignment: .leading)
            VStack(alignment: .leading, spacing: 2) {
                Text(checkHeadline(for: run))
                    .foregroundStyle(run.diagnosisCount == 0 ? .secondary : .primary)
                    .lineLimit(1)
                if !run.rules.isEmpty {
                    HStack(spacing: 4) {
                        ForEach(run.rules, id: \.self) { rule in
                            RuleChip(ruleID: rule)
                        }
                    }
                }
            }
            Spacer()
            if let mode = run.modeBadge {
                Text(mode)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.12))
                    .clipShape(RoundedRectangle(cornerRadius: 3))
            }
            if run.runID != nil {
                Image(systemName: "chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func checkHeadline(for run: HistoryDocument.Run) -> String {
        if !run.rules.isEmpty,
           let worst = HopwatchCoordinator.worstRule(among: run.rules, catalog: coordinator.rulesCatalog.catalog),
           let title = worst.title, !title.isEmpty {
            return title
        }
        if run.diagnosisCount == 0 {
            return "No problems found"
        }
        return run.headline
    }

    // MARK: - Check detail (inline, with back button)

    private func checkDetail(_ route: RunRoute) -> some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    selectedRunRoute = nil
                } label: {
                    Label("Back to Checks", systemImage: "chevron.left")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Spacer()
            }
            .padding(10)
            Divider()
            RunDetailView(route: route)
        }
    }

    // MARK: - Helpers

    /// Default to the current network so the right pane is immediately
    /// useful rather than showing "Select a network". Joined on the
    /// history group key so this actually finds the row — the raw sample
    /// id never matches a group. Never overrides a selection the user
    /// made, and never re-selects after they deliberately deselect.
    private func selectCurrentNetworkIfNeeded() {
        guard selectedNetworkID == nil, !userDeselected,
              let currentID = coordinator.confirmedNetworkID ?? coordinator.resolvedNetworkID(for: coordinator.liveSample) ?? coordinator.liveSample?.network.historyJoinID else { return }
        selectedNetworkID = store.canonicalID(currentID)
    }

    private func stat(_ label: String, _ value: String, detail: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label).foregroundStyle(.secondary)
            Text(value).fontWeight(.medium)
            if let detail { Text(detail).font(.caption2).foregroundStyle(.tertiary) }
        }
    }

    private func medianRTT(_ net: HistoryDocument.Network) -> String {
        guard let median = store.median(metric: "gateway_rtt_ms", networkID: net.id) else {
            return "no data"
        }
        return String(format: "%.1f ms", median)
    }

    @MainActor
    private static let dateRangeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "d MMM yy"
        return f
    }()

    private func dateRange(_ net: HistoryDocument.Network) -> String {
        guard let first = net.firstSeenDate, let last = net.lastSeenDate else { return "—" }
        let f = Self.dateRangeFormatter
        return first == last ? f.string(from: first)
            : "\(f.string(from: first)) – \(f.string(from: last))"
    }

    private func isCurrent(_ net: HistoryDocument.Network) -> Bool {
        guard let id = coordinator.confirmedNetworkID ?? coordinator.resolvedNetworkID(for: coordinator.liveSample) ?? coordinator.liveSample?.network.historyJoinID else { return false }
        return store.canonicalID(id) == net.id
    }

    private func visibleRuns(for net: HistoryDocument.Network) -> [HistoryDocument.Run] {
        var runs = networkRuns(net).sorted { $0.date > $1.date }
        if checkScope == .fullOnly {
            runs = runs.filter { $0.runMode == "full" || $0.runMode == nil }
        }
        if problemsOnly {
            runs = runs.filter(isProblem)
        }
        return runs
    }

    private func allNetworkRuns(_ net: HistoryDocument.Network) -> [HistoryDocument.Run] {
        store.runs(networkID: net.id, window: .all)
    }

    private func networkRuns(_ net: HistoryDocument.Network) -> [HistoryDocument.Run] {
        // Filtered to `isCheck`, matching `HistoryStore.recentChecks` (Home's
        // "Recent checks" card) and the "CHECKS" section header this list
        // sits under. `store.runs(networkID:window:)` applies no such
        // filter on its own, so a --speed-only reading used to show up here
        // but not on Home — the same run reading two different ways
        // depending on which list was showing it. Filtering here also makes
        // this list's length agree with `statsRow`'s checksCount, which
        // is the same `check_count` population once `checkCount` is
        // present.
        store.runs(networkID: net.id, window: .all).filter(\.isCheck)
    }

    private func isProblem(_ run: HistoryDocument.Run) -> Bool {
        run.severity == "warn" || run.severity == "critical"
    }

    private func commitRename(_ net: HistoryDocument.Network) {
        store.rename(net.id, to: draftName)
        editingName = false
    }

    private func unmergeInto(_ net: HistoryDocument.Network) {
        for (source, destination) in store.manualMerges where destination == net.id {
            store.unmerge(source)
        }
    }
}

/// Pick the group to merge into. Deliberately a deliberate action with a
/// visible list — the automatic heuristic already took every case it could
/// decide, so anything reaching this sheet is a judgement only the user can
/// make.
struct MergeSheet: View {
    @Environment(HopwatchCoordinator.self) private var coordinator
    let source: HistoryDocument.Network
    let onMerge: (String) -> Void
    let onCancel: () -> Void
    @State private var destination: String?

    /// "28 checks" where the CLI told us how many of the records were
    /// checks, "32 runs" where it did not — never "checks" over a number
    /// that counts partials too. Same fallback and same honesty as
    /// `NetworksView.statsRow`.
    private static func recordCount(_ net: HistoryDocument.Network) -> String {
        if let checks = net.checkCount {
            return "\(checks) check\(checks == 1 ? "" : "s")"
        }
        return "\(net.runCount) run\(net.runCount == 1 ? "" : "s")"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Merge \"\(coordinator.history.displayName(for: source.id))\"")
                .font(.headline)
            // `runCount` is every stored record, including --speed-only and
            // the other partials; `check_count` is the ones that examined
            // the network. This sheet said "checks" over the former, the
            // same conflation the stats row above carried — and here it
            // misstates what the user is about to move.
            Text("Its \(Self.recordCount(source)) will be shown as part of the network you pick. This only changes how history is grouped in this app — nothing is deleted, and you can undo it.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            let candidates = coordinator.history.mergedNetworksByRecency.filter { $0.id != source.id }
            if candidates.isEmpty {
                VStack(spacing: 6) {
                    Image(systemName: "network")
                        .font(.title2)
                        .foregroundStyle(.secondary)
                    Text("No other networks available to merge into.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .frame(height: 120)
            } else {
                List(selection: $destination) {
                    ForEach(candidates) { net in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(coordinator.history.displayName(for: net.id))
                            Text("\(Self.recordCount(net)) · \(net.gateways.joined(separator: ", "))")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .tag(net.id)
                    }
                }
                .frame(height: 200)
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                Button("Merge") { if let destination { onMerge(destination) } }
                    .buttonStyle(.borderedProminent)
                    .disabled(destination == nil)
            }
        }
        .padding(16)
        .frame(width: 420)
    }
}
