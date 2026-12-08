import Foundation

/// Loads and holds `netdiag --history`, applies the user's renames and
/// manual merges, and answers the questions TrendsView and NetworksView
/// ask of it.
///
/// The grouping itself is not decided here — helpers/history.py does that,
/// including the gateway+ISP bridge heuristic. What lives in this file is
/// the layer *on top*: the names a user assigned and the merges they made
/// by hand where the heuristic honestly could not decide. Those are
/// preferences, not measurements, so they belong in UserDefaults rather
/// than in the CLI's data.
@MainActor
@Observable
final class HistoryStore {

    private(set) var document: HistoryDocument = .empty
    private(set) var isLoading = false
    private(set) var lastError: String?
    private(set) var lastLoadedAt: Date?

    /// User-assigned display names, keyed by the group's stable key (the
    /// `mac:` component where one exists).
    private(set) var customNames: [String: String] = Defaults.networkNames
    /// User-assigned notes per network, keyed by the canonical network key.
    private(set) var customNotes: [String: String] = Defaults.networkNotes
    /// Manual merges: member group key → the key it was merged into. The
    /// honest fallback for the cases the bridge heuristic left apart, since
    /// a wrong automatic merge silently corrupts a chart while a missing
    /// one is visible and fixable.
    private(set) var manualMerges: [String: String] = Defaults.networkMerges
    /// Networks the user has marked as their own (router they control), mirrored
    /// from `Defaults.networkOwned` so SwiftUI views observe ownership toggles.
    private(set) var ownedNetworks: Set<String> = Defaults.networkOwned

    /// One-time rewrite of keys recorded before the group-id join landed.
    /// Renames and arrival entries were keyed by the raw sample id
    /// (`wifi:mac=AA:BB:…`), which never matches a `--history` group — the
    /// bug where an adopted Wi-Fi name showed on Home but not in the
    /// Networks tab.
    ///
    /// Delegates to `NetworkIdentity.canonical` rather than carrying its
    /// own rule. The previous version rewrote only the two `mac=` forms,
    /// so `wifi:gw=10.125.128.1` was left untouched and sat alongside the
    /// `gw:10.125.128.1` the same network later presented as. One network,
    /// two keys, forever.
    ///
    /// Idempotent: a canonical key canonicalises to itself. A key with no
    /// identity at all is left exactly as it is — dropping it here would
    /// silently discard a name the user typed.
    private static func migrateRawKeys(_ dict: [String: String]) -> [String: String] {
        var out = dict
        for (key, value) in dict {
            let canonical = NetworkIdentity.canonical(key)
            // Only drop bare private/local gateway keys (which cannot uniquely
            // identify a network across locations). Composite keys like
            // `wifi:mac=AA:BB:...,gw=192.168.1.1` canonicalise to `mac:...`
            // and must migrate rather than be deleted.
            if let canonical, canonical.hasPrefix("gw:") && NetworkIdentity.isPrivateOrLocalGateway(canonical) {
                out.removeValue(forKey: key)
                continue
            }
            if canonical == nil && (key.hasPrefix("gw:") || key.contains(":gw=")) {
                out.removeValue(forKey: key)
                continue
            }
            if key.hasPrefix("ssid:") {
                let originalSSID = String(key.dropFirst(5))
                if value == originalSSID {
                    out.removeValue(forKey: key)
                    continue
                }
            }
            guard let canonical, canonical != key else { continue }
            if out[canonical] == nil { out[canonical] = value }
            out.removeValue(forKey: key)
        }
        return out
    }

    private let cacheDirectory: URL?
    private let logDirectory: URL

    init(
        cacheDirectory: URL? = StoreDiskCache.defaultCacheDirectory(),
        logDirectory: URL = StoreDiskCache.resolveLogDirectory()
    ) {
        self.cacheDirectory = cacheDirectory
        self.logDirectory = logDirectory
        // Reads first, migration second, so the migrated shape is what
        // both the store and Defaults hold from here on.
        let names = Self.migrateRawKeys(Defaults.networkNames)
        if names != Defaults.networkNames { Defaults.networkNames = names }
        customNames = names
        // `seenNetworks` used to be canonicalised here too. It is now
        // read-only and superseded by `Defaults.arrivalStates`, whose
        // one-time `migrateArrivalStatesIfNeeded()` — called from
        // `NetdiagCoordinator.start()` — canonicalises the same keys on
        // their way across. Nothing left to do here.
    }

    /// `--verify` only: stand-in stored runs, so scoping can be checked
    /// without a CLI or a store on disk.
    func adoptRunsForTesting(_ runs: [HistoryDocument.Run]) {
        var d = HistoryDocument.empty
        d.runs = runs
        document = d
        rebuildFoldedKeys()
        purgeCorruptedSSIDRenames()
    }

    func adoptDocumentForTesting(_ doc: HistoryDocument) {
        document = doc
        rebuildFoldedKeys()
        purgeCorruptedSSIDRenames()
        canonicalIDCache.removeAll()
    }

    /// Bumped by every `load()`. Loads overlap (a network event, a wake and
    /// a finished scan can each ask within a second), and each is a child
    /// process of unpredictable duration, so they can finish out of order:
    /// the older, slower answer must not overwrite a newer one that already
    /// published. A result is therefore dropped only when something *newer*
    /// is already on screen (`publishedGeneration`) — not merely because a
    /// newer load has been *started*: that newer load may yet be cancelled
    /// (the dropdown closing mid-load), and dropping the older one for it
    /// would leave the document empty.
    private var loadGeneration = 0
    private var publishedGeneration = 0
    private var loadsInFlight = 0

    func load() async {
        loadGeneration += 1
        let generation = loadGeneration
        loadsInFlight += 1
        isLoading = true
        defer {
            loadsInFlight -= 1
            if loadsInFlight == 0 { isLoading = false }
        }
        do {
            let loaded: HistoryDocument
            let fingerprint: String?
            if case .modern(let caps) = await CapabilityStore.shared.current(),
               caps.supports(CapabilityStore.Feature.history.rawValue) {
                fingerprint = StoreDiskCache.currentFingerprint(
                    logDirectory: logDirectory,
                    cliVersion: caps.version,
                    binaryPath: BinaryLocator.resolve()
                )
            } else {
                fingerprint = nil
            }

            if let fingerprint,
               let cachedData = StoreDiskCache.readHistory(in: cacheDirectory, expectedFingerprint: fingerprint),
               let cachedDoc = try? JSONDecoder().decode(HistoryDocument.self, from: cachedData) {
                guard generation > publishedGeneration else { return }
                loaded = cachedDoc
            } else {
                let fresh = try await NetdiagRunner.historyRaw()
                guard generation > publishedGeneration else { return }
                loaded = fresh.document
                if let fingerprint, generation == loadGeneration {
                    StoreDiskCache.writeHistory(fresh.data, fingerprint: fingerprint, in: cacheDirectory)
                }
            }

            publishedGeneration = generation
            document = loaded
            lastError = nil
            lastLoadedAt = Date()
            rebuildFoldedKeys()
            purgeCorruptedSSIDRenames()
            // A fresh document invalidates every memoized median: the
            // store may have grown new runs, and stale numbers under a
            // "computed once" cache are worse than the repeated scan it
            // replaces.
            canonicalIDCache.removeAll()
            medianCache.removeAll()
            invalidateNetworkCaches()
        } catch is CancellationError {
            // The caller went away (a view disappeared). Not a failure of
            // the store, and not worth an error banner.
            return
        } catch {
            guard generation > publishedGeneration else { return }
            lastError = error.localizedDescription
        }
    }

    // MARK: - Naming

    func customName(for networkID: String) -> String? {
        if networkID.hasPrefix("gw:") || NetworkIdentity.isPrivateOrLocalGateway(networkID) {
            return nil
        }
        let key = canonicalID(networkID)
        if key.hasPrefix("gw:") || NetworkIdentity.isPrivateOrLocalGateway(key) {
            return nil
        }
        return customNames[key]
    }

    func displayName(for networkID: String) -> String {
        let key = canonicalID(networkID)
        if !key.hasPrefix("gw:") && !NetworkIdentity.isPrivateOrLocalGateway(key),
           let custom = customNames[key], !custom.isEmpty {
            return custom
        }
        if let net = document.networks.first(where: { $0.id == key }) {
            // Prefer a recorded SSID (available only when Location was
            // granted at scan time) over the CLI's label, which is the
            // ISP name + " via " + gateway when no SSID was captured.
            if let ssid = net.ssids.first, !ssid.isEmpty { return ssid }
            return Self.cleanLabel(net.label)
        }
        return Self.cleanLabel(networkID)
    }

    /// Strips the " via <gateway>" suffix the CLI appends to a network
    /// label when it has no SSID to show — "SPACEX-STARLINK via
    /// 192.168.50.1" becomes "SPACEX-STARLINK". A presentation cleanup,
    /// not a diagnostic judgment: the full label stays in the document,
    /// and `haystack(for:)` in NetworksView still searches the raw value.
    static func cleanLabel(_ label: String) -> String {
        var result = label
        if result.hasPrefix("ssid:") {
            result = String(result.dropFirst(5))
        }
        if let range = result.range(of: " via ") {
            return String(result[..<range.lowerBound])
        }
        return result
    }

    /// True when `networkID` resolves to a stable identity (MAC, SSID, or public gateway)
    /// that can safely carry a custom user rename without colliding across unrelated routers.
    func canRename(_ networkID: String) -> Bool {
        if networkID.hasPrefix("gw:") || NetworkIdentity.isPrivateOrLocalGateway(networkID) {
            return false
        }
        let key = canonicalID(networkID)
        if key.hasPrefix("gw:") || NetworkIdentity.isPrivateOrLocalGateway(key) {
            return false
        }
        return true
    }

    func rename(_ networkID: String, to name: String) {
        guard canRename(networkID) else { return }
        let key = canonicalID(networkID)
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { customNames.removeValue(forKey: key) } else { customNames[key] = trimmed }
        Defaults.networkNames = customNames
        invalidateNetworkCaches()
    }

    /// Retrieves user-assigned notes for a network.
    func note(for networkID: String) -> String? {
        let key = canonicalID(networkID)
        return customNotes[key] ?? customNotes[networkID]
    }

    /// Persists or clears user-assigned notes for a network.
    func setNote(_ note: String?, for networkID: String) {
        let key = canonicalID(networkID)
        var notes = customNotes
        if let note = note?.trimmingCharacters(in: .whitespacesAndNewlines), !note.isEmpty {
            notes[key] = note
        } else {
            notes.removeValue(forKey: key)
            notes.removeValue(forKey: networkID)
        }
        customNotes = notes
        Defaults.networkNotes = notes
        invalidateNetworkCaches()
    }

    /// Exports all recorded historical runs for a network as a standard CSV report.
    func exportNetworkHistoryCSV(networkID: String) -> String {
        let runs = self.runs(networkID: networkID, window: .all)
        let netName = displayName(for: networkID)
        var lines: [String] = ["Timestamp,Network,Mode,Severity,GatewayRTT_ms,InternetRTT_ms,Loss_pct,Jitter_ms,Down_mbps,Up_mbps,Rules,RootCause"]
        let isoFormatter = ISO8601DateFormatter()
        for run in runs {
            let ts = isoFormatter.string(from: run.date)
            let mode = run.runMode ?? "check"
            let sev = run.severity
            let gwRTT = run.metrics["gateway_rtt_ms"].map { String(format: "%.1f", $0) } ?? ""
            let inetRTT = (run.metrics["inet_rtt_ms"] ?? run.metrics["internet_rtt_ms"]).map { String(format: "%.1f", $0) } ?? ""
            let effectiveLossValue: Double? = {
                if let direct = run.metrics["loss_pct"] { return direct }
                let inet = run.metrics["inet_loss_pct"]
                let gw = run.metrics["gateway_loss_pct"]
                switch (inet, gw) {
                case let (i?, g?): return max(i, g)
                case let (i?, nil): return i
                case let (nil, g?): return g
                case (nil, nil): return nil
                }
            }()
            let loss = effectiveLossValue.map { String(format: "%.1f", $0) } ?? ""
            let jit = run.metrics["gateway_jitter_ms"].map { String(format: "%.1f", $0) } ?? ""
            let down = (run.metrics["speed_down_mbps"] ?? run.metrics["speedtest.down_mbps"]).map { String(format: "%.1f", $0) } ?? ""
            let up = (run.metrics["speed_up_mbps"] ?? run.metrics["speedtest.up_mbps"]).map { String(format: "%.1f", $0) } ?? ""
            let rulesStr = run.rules.joined(separator: "; ")
            let cause = run.rootCause ?? ""
            let escapedNet = csvField(netName)
            let escapedRules = csvField(rulesStr)
            let escapedCause = csvField(cause)
            lines.append("\(ts),\(escapedNet),\(mode),\(sev),\(gwRTT),\(inetRTT),\(loss),\(jit),\(down),\(up),\(escapedRules),\(escapedCause)")
        }
        return lines.joined(separator: "\n")
    }

    private func csvField(_ value: String) -> String {
        "\"\(value.replacingOccurrences(of: "\"", with: "\"\""))\""
    }

    func isOwned(networkID: String?) -> Bool {
        guard let networkID, !networkID.isEmpty else { return false }
        let key = canonicalID(networkID)
        return ownedNetworks.contains(key)
            || ownedNetworks.contains(networkID)
            || (NetworkIdentity.canonical(networkID).map { ownedNetworks.contains($0) } ?? false)
    }

    func setOwned(_ owned: Bool, for networkID: String) {
        let key = canonicalID(networkID)
        var set = ownedNetworks
        if owned {
            set.insert(key)
        } else {
            set.remove(key)
            set.remove(networkID)
            if let canonical = NetworkIdentity.canonical(networkID) {
                set.remove(canonical)
            }
        }
        ownedNetworks = set
        Defaults.networkOwned = set
    }

    // MARK: - Weak-key folding & Manual merge

    @ObservationIgnored
    private var foldedKeys: [String: String] = [:]

    private func rebuildFoldedKeys() {
        var strong: [String: [String]] = [:]
        var weak: Set<String> = []
        var explicitBridges: [String: String] = [:]
        for net in document.networks {
            var used: [String] = []
            for gw in net.gateways {
                let key = "gw:\(gw)"
                used.append(key)
                if !NetworkIdentity.isPrivateOrLocalGateway(key) {
                    weak.insert(key)
                }
            }
            for ssid in net.ssids {
                let key = "ssid:\(ssid)"
                used.append(key)
                weak.insert(key)
            }
            for b in net.bridgedFrom {
                if let can = NetworkIdentity.canonical(b) {
                    used.append(can)
                    explicitBridges[can] = net.id
                    if !NetworkIdentity.isPrivateOrLocalGateway(can) {
                        weak.insert(can)
                    }
                }
            }
            strong[net.id] = used
        }
        var folded = NetworkIdentity.fold(strong, weak: weak)
        folded.merge(explicitBridges) { _, explicit in explicit }
        foldedKeys = folded
    }

    /// Automatically clean up any corrupted `ssid:` entries in `customNames`.
    /// Caused when `adoptLiveSSIDAsNameIfNeeded` previously raced across a network switch,
    /// adopting the new network's SSID onto the previous network's SSID key.
    private func purgeCorruptedSSIDRenames() {
        var cleaned = customNames
        var changed = false
        let allKnownSSIDs = Set(document.networks.flatMap(\.ssids))
        for (key, value) in customNames where key.hasPrefix("ssid:") {
            let originalSSID = String(key.dropFirst(5))
            if value == originalSSID {
                cleaned.removeValue(forKey: key)
                changed = true
                continue
            }
            if allKnownSSIDs.contains(value) && value != originalSSID {
                cleaned.removeValue(forKey: key)
                changed = true
            }
        }
        if changed {
            customNames = cleaned
            Defaults.networkNames = cleaned
            invalidateNetworkCaches()
        }
    }

    @ObservationIgnored
    private var canonicalIDCache: [String: String] = [:]

    /// Follows weak-key folding and the merge chain to the group a key ultimately belongs to.
    /// Bounded rather than recursive: a user who merges A→B and later B→A
    /// would otherwise hang the app on the next render.
    func canonicalID(_ networkID: String) -> String {
        let canonicalInput = NetworkIdentity.canonical(networkID) ?? networkID
        if let cached = canonicalIDCache[canonicalInput] { return cached }
        var current = foldedKeys[canonicalInput] ?? canonicalInput
        var hops = 0
        while let parent = manualMerges[current], parent != current, hops < 16 {
            current = parent
            hops += 1
        }
        canonicalIDCache[canonicalInput] = current
        return current
    }

    func merge(_ source: String, into destination: String) {
        guard source != destination else { return }
        // Merge onto the destination's own canonical id, so merging into an
        // already-merged group joins the real group rather than creating a
        // second hop that has to be followed forever.
        manualMerges[source] = canonicalID(destination)
        Defaults.networkMerges = manualMerges
        // A merge changes which raw networks a canonical id stands for,
        // which is exactly what `median(metric:networkID:)` keys its cache
        // on — see its doc comment.
        canonicalIDCache.removeAll()
        medianCache.removeAll()
        invalidateNetworkCaches()
    }

    func unmerge(_ networkID: String) {
        manualMerges.removeValue(forKey: networkID)
        Defaults.networkMerges = manualMerges
        canonicalIDCache.removeAll()
        medianCache.removeAll()
        invalidateNetworkCaches()
    }

    // MARK: - Derived views

    /// The merge pass with no sort — the shared work both `mergedNetworks`
    /// and `mergedNetworksByRecency` need, factored out so neither pays for
    /// a sort the other wanted. O(networks) per call, not O(runs): the
    /// merge walks the document's network groups, not its runs.
    private var mergedNetworksUnsorted: [HistoryDocument.Network] {
        var byID: [String: HistoryDocument.Network] = [:]
        // Process canonical destination networks first so the destination's
        // metadata (label, stats, judged summary) wins regardless of the order
        // networks appear in `document.networks`, and `bridgedFrom` records
        // merged source IDs rather than the destination ID.
        let canonicalFirst = document.networks.filter { $0.id == canonicalID($0.id) }
            + document.networks.filter { $0.id != canonicalID($0.id) }
        for net in canonicalFirst {
            let key = canonicalID(net.id)
            if var existing = byID[key] {
                existing.runCount += net.runCount
                // Summed only when both sides have it. `checkCount` is nil
                // for a network the CLI reported before it started emitting
                // `check_count` (see the field's doc comment) — treating
                // that nil as 0 here would silently understate a merged
                // network's true check count instead of admitting the
                // total is unknown, same as leaving it un-decoded would.
                if let existingCount = existing.checkCount, let netCount = net.checkCount {
                    existing.checkCount = existingCount + netCount
                } else {
                    existing.checkCount = nil
                }
                // A merge is the user asserting an identity the data could
                // not establish. Mark the result synthesized for the same
                // reason the bridge heuristic does.
                existing.synthesized = true
                if net.id != key && !existing.bridgedFrom.contains(net.id) {
                    existing.bridgedFrom.append(net.id)
                }
                existing.gateways = Array(Set(existing.gateways + net.gateways)).sorted()
                existing.isps = Array(Set(existing.isps + net.isps)).sorted()
                existing.ssids = Array(Set(existing.ssids + net.ssids)).sorted()
                existing.firstSeen = [existing.firstSeen, net.firstSeen].compactMap { $0 }.min()
                existing.lastSeen = [existing.lastSeen, net.lastSeen].compactMap { $0 }.max()
                for (k, v) in net.metricSamples { existing.metricSamples[k, default: 0] += v }
                for (k, v) in net.severityCounts { existing.severityCounts[k, default: 0] += v }
                byID[key] = existing
            } else {
                var copy = net
                copy.id = key
                if net.id != key {
                    copy.synthesized = true
                    if !copy.bridgedFrom.contains(net.id) {
                        copy.bridgedFrom.append(net.id)
                    }
                }
                byID[key] = copy
            }
        }
        return Array(byID.values)
    }

    @ObservationIgnored
    private var _cachedMergedNetworks: [HistoryDocument.Network]?
    @ObservationIgnored
    private var _cachedMergedNetworksByRecency: [HistoryDocument.Network]?

    private func invalidateNetworkCaches() {
        _cachedMergedNetworks = nil
        _cachedMergedNetworksByRecency = nil
    }

    /// Networks after manual merges are applied, largest first.
    var mergedNetworks: [HistoryDocument.Network] {
        if let cached = _cachedMergedNetworks { return cached }
        let result = mergedNetworksUnsorted.sorted { $0.runCount > $1.runCount }
        _cachedMergedNetworks = result
        return result
    }

    /// Networks after manual merges, most-recently-seen first — the order
    /// the Networks tab wants: you go to that tab to find the network you
    /// just left or the one you're on, not the one you've used the most over
    /// all time. Falls back to run-count when two networks share a
    /// `lastSeen` (e.g. runs recorded in the same second), and to name when
    /// even that ties, so the order is stable across renders rather than
    /// shuffling ties by dictionary iteration order. Sorts from
    /// `mergedNetworksUnsorted` rather than re-sorting `mergedNetworks`, so
    /// the recency path does not pay for the run-count sort it would throw
    /// away.
    var mergedNetworksByRecency: [HistoryDocument.Network] {
        if let cached = _cachedMergedNetworksByRecency { return cached }
        let result = mergedNetworksUnsorted.sorted { a, b in
            let la = a.lastSeenDate ?? .distantPast
            let lb = b.lastSeenDate ?? .distantPast
            if la != lb { return la > lb }
            if a.runCount != b.runCount { return a.runCount > b.runCount }
            return displayName(for: a.id) < displayName(for: b.id)
        }
        _cachedMergedNetworksByRecency = result
        return result
    }

    func runs(networkID: String?, window: HistoryWindow) -> [HistoryDocument.Run] {
        let cutoff = window.cutoff
        let wanted = networkID.map { canonicalID($0) }
        return document.runs.filter { run in
            if let wanted, canonicalID(run.networkID) != wanted { return false }
            if let cutoff, run.date < cutoff { return false }
            return true
        }
    }

    /// Newest-first runs that count as a check, across every network —
    /// `HistoryDocument.Run.isCheck` filters out `-only` measurements. Built
    /// for cold-launch hydration (`NetdiagCoordinator.hydrateFromHistoryIfNeeded`),
    /// which wants "the most recent real look at any network this app has
    /// seen", and for the "Recent checks" list a later task adds to Home.
    ///
    /// Sorted on the raw `ts` string, not `Run.date`: docs/JSON-SCHEMA.md
    /// fixes `timestamp` at ISO 8601 UTC with no fractional seconds, so
    /// lexicographic order on that string already equals chronological
    /// order — `bin/netdiag` is the store's only writer, and that equality
    /// has held over the full store this was verified against. Skipping the
    /// parse still matters even now that `Run.date` reads from
    /// `HistoryDocument.iso`, the formatter every call in this document
    /// shares: sorting ~2,000 runs invokes the comparator roughly n·log₂n
    /// times, each side parsing a date, and the parsing itself — not just
    /// the `ISO8601DateFormatter()` construction the shared instance
    /// removed — is the cost. Measured 5.3 s through a fresh formatter per
    /// call, 0.6 ms for the lexicographic compare below; the shared
    /// formatter cuts the construction share of that 5.3 s but leaves
    /// ~44,000 parse calls this comparator has no need to make.
    func recentChecks(limit: Int) -> [HistoryDocument.Run] {
        Array(document.runs.filter(\.isCheck).sorted { ($0.ts ?? "") > ($1.ts ?? "") }.prefix(limit))
    }

    /// Points for one metric, skipping runs where it was not measured.
    ///
    /// Skipping rather than zero-filling is the whole difference between a
    /// chart and a lie: `speedtest.down_mbps` is absent from every one of
    /// the 1,926 legacy records here, and drawing those as zero would show
    /// two months of a dead connection.
    func series(metric: String, networkID: String?, window: HistoryWindow) -> [(Date, Double)] {
        runs(networkID: networkID, window: window)
            .compactMap { run in
                let val = run.metrics[metric]
                    ?? (metric == "speed_down_mbps" ? run.metrics["speedtest.down_mbps"] : nil)
                    ?? (metric == "speed_up_mbps" ? run.metrics["speedtest.up_mbps"] : nil)
                    ?? (metric == "bufferbloat_gw_ms" ? run.metrics["bufferbloat.gw_delta_ms"] : nil)
                    ?? (metric == "bufferbloat_inet_ms" ? run.metrics["bufferbloat.inet_delta_ms"] : nil)
                    ?? (metric == "wifi_rssi_dbm" ? run.metrics["wifi_rssi"] : nil)
                return val.map { (run.date, $0) }
            }
            .sorted { $0.0 < $1.0 }
    }

    func metric(_ key: String) -> HistoryDocument.MetricDescriptor? {
        document.metrics.first { $0.key == key }
    }

    /// Returns the most recent speed test measurement from history.
    ///
    /// A `networkID` scopes the search to that network only. That scoped
    /// loop used to fall through into the unscoped one below when it found
    /// nothing, so a cafe network with no speed test of its own silently
    /// returned home fibre's numbers instead of "no data" — `DropdownView`
    /// captions the result with only an age ("speeds from test 3 weeks
    /// ago"), never a network name, so the wrong network's numbers looked
    /// like the right network's stale ones. `return nil` below is the fix:
    /// once a `networkID` was given, "not found for that network" must stay
    /// "not found", not silently broaden the search.
    ///
    /// `NetdiagCoordinator.hydrateFromHistoryIfNeeded` calls this with no
    /// argument at all, precisely because it wants the opposite: "any
    /// network's most recent speed test", for a cold launch that has not
    /// yet identified which network it's on. That case takes the `nil`
    /// branch of `canonicalTarget` below and always falls through to the
    /// unscoped loop, unchanged.
    func latestSpeedTest(for networkID: String? = nil) -> (down: Double, up: Double?, date: Date)? {
        let canonicalTarget = networkID.map { canonicalID($0) }
        // document.runs is emitted in chronological order; walk backwards to find the newest speed test
        // without sorting the entire multi-thousand run history.
        let runs = document.runs.reversed()

        if let canonicalTarget {
            for run in runs {
                guard canonicalID(run.networkID) == canonicalTarget || run.networkID == networkID else { continue }
                let down = run.metrics["speed_down_mbps"] ?? run.metrics["speedtest.down_mbps"]
                if let down {
                    let up = run.metrics["speed_up_mbps"] ?? run.metrics["speedtest.up_mbps"]
                    return (down, up, run.date)
                }
            }
            return nil
        }

        for run in runs {
            let down = run.metrics["speed_down_mbps"] ?? run.metrics["speedtest.down_mbps"]
            if let down {
                let up = run.metrics["speed_up_mbps"] ?? run.metrics["speedtest.up_mbps"]
                return (down, up, run.date)
            }
        }
        return nil
    }

    // MARK: - Medians

    /// `median(metric:networkID:)`'s memo, keyed by canonical network id
    /// then metric key. The inner value is itself optional — a network
    /// with no samples for a metric memoizes `nil` too, so that case does
    /// not re-scan `runs()` on every redraw either — which is why lookups
    /// below unwrap it with `if let` rather than `??`: one `if let` peels
    /// exactly the "have we computed this at all" layer off, leaving the
    /// possibly-nil result underneath untouched. Cleared in `load()` and
    /// in `merge()`/`unmerge()`, the two places what a canonical id stands
    /// for can change.
    ///
    /// `@ObservationIgnored` because `median()` writes this during view
    /// bodies: a cache fill must not look like observable state changing,
    /// or a second view calling `median()` could invalidate the first
    /// mid-render for what is semantically a read.
    @ObservationIgnored
    private var medianCache: [String: [String: Double?]] = [:]

    /// The median for one metric on one network, computed once per loaded
    /// document rather than by every row on every render.
    ///
    /// Before this existed, `NetworksView` called `runs(networkID:window:)`
    /// — an O(runs) scan and sort — from inside its per-row body, over
    /// roughly 2,000 runs on the author's own machine, once per network row
    /// per redraw.
    ///
    /// Prefers the CLI's own `metric_stats.median` — the same population
    /// arithmetic `--show`'s `comparison` already uses
    /// (`helpers/history.py`'s `population_stats`), reused here rather than
    /// re-derived in Swift — for a network that maps onto exactly one raw
    /// `--history` group. A manually merged network (`merge(_:into:)`)
    /// combines runs the CLI still reports as separate groups, so their
    /// per-group medians cannot be combined into one without redoing the
    /// arithmetic; that case, and an old CLI with no `metric_stats` at all,
    /// fall back to the local computation this file always did.
    func median(metric: String, networkID: String) -> Double? {
        let key = canonicalID(networkID)
        if let cached = medianCache[key]?[metric] { return cached }
        let value = computeMedian(metric: metric, canonicalID: key)
        medianCache[key, default: [:]][metric] = value
        return value
    }

    private func computeMedian(metric: String, canonicalID key: String) -> Double? {
        let raw = document.networks.filter { canonicalID($0.id) == key }
        if raw.count == 1, let stat = raw[0].stat(for: metric), let median = stat.median {
            return median
        }
        return localMedian(metric: metric, networkID: key)
    }

    /// The exhaustive fallback: a full scan and sort of the metric's own
    /// series. That undersells the gap with `metric_stats`: below
    /// `THRESH_COMPARE_MIN_SAMPLES` the CLI returns `null` on purpose
    /// (docs/JSON-SCHEMA.md — it withholds a number "stated with more
    /// confidence than the sample supports"), and this fallback computes
    /// that same median anyway, from as few as 2 readings. That's not this
    /// file overriding the CLI's judgement; it's preserved legacy
    /// behavior — `NetworksView` always computed it this way, before
    /// `metric_stats` existed to refuse — and it is still the only option
    /// for a manually merged network or a CLI old enough to have no
    /// `metric_stats` at all.
    private func localMedian(metric: String, networkID: String) -> Double? {
        let values = runs(networkID: networkID, window: .all)
            .compactMap { $0.metrics[metric] }
            .sorted()
        guard !values.isEmpty else { return nil }
        let mid = values.count / 2
        return values.count.isMultiple(of: 2)
            ? (values[mid - 1] + values[mid]) / 2 : values[mid]
    }

    // MARK: - Stats and verdicts

    /// The raw `--history` network groups a canonical id currently stands
    /// for. Shared by `stat(metric:networkID:)` and `judged(networkID:)`,
    /// which both need `computeMedian`'s single-raw-group rule above but
    /// — unlike `median(metric:networkID:)` — have no local-computation
    /// fallback to reach for when a merge or an old CLI leaves that rule
    /// unmet: p10/p90 and a verdict are not something this app is allowed
    /// to derive itself (CLAUDE.md: no diagnostic logic in the GUI), so
    /// both methods below can only hand back what the CLI already computed
    /// for exactly one group, or nothing.
    private func singleRawGroup(for networkID: String) -> HistoryDocument.Network? {
        let key = canonicalID(networkID)
        let raw = document.networks.filter { canonicalID($0.id) == key }
        return raw.count == 1 ? raw[0] : nil
    }

    /// This network's population summary for one metric, read straight
    /// from the CLI's own `metric_stats` — see `singleRawGroup`'s header
    /// for the single-raw-group rule and why there is no local fallback.
    /// `nil` for a manually merged network, for a metric below the CLI's
    /// sample floor, and against a CLI old enough to omit `metric_stats`
    /// entirely — three different "no answer"s this method does not try to
    /// tell apart, the same flattening `Network.stat(for:)` already does
    /// for the single-group case.
    func stat(metric: String, networkID: String) -> HistoryDocument.MetricStat? {
        singleRawGroup(for: networkID)?.stat(for: metric)
    }

    /// This network's verdict, read straight from the CLI's `judged`
    /// block — same single-raw-group rule and no-fallback reasoning as
    /// `stat(metric:networkID:)`. `nil` for a manual merge, and against a
    /// CLI old enough to predate `judged`.
    func judged(networkID: String) -> HistoryDocument.Judged? {
        singleRawGroup(for: networkID)?.judged
    }
}
