import Foundation
import Observation
import RndtCore

extension NetworkEntryInfo: Identifiable {}

struct ConsoleLine: Identifiable {
    let id = UUID()
    let info: ConsoleEntryInfo
}

struct StoreInfo: Identifiable, Hashable {
    let id: String
    var library: String
    var writable: Bool
}

struct HeapSample: Identifiable {
    let id = UUID()
    let date: Date
    let used: Double
    let total: Double
}

/// Response-body cache bounded by entry count and total UTF-8 bytes.
private struct BodyCache {
    private var values: [String: String] = [:]
    private var order: [String] = []
    private var bytes = 0
    let maxEntries = 50
    let maxBytes = 20 * 1024 * 1024

    mutating func get(_ key: String) -> String? {
        guard let v = values[key] else { return nil }
        if let i = order.lastIndex(of: key) { order.remove(at: i) }
        order.append(key)
        return v
    }

    mutating func set(_ key: String, _ value: String) {
        let size = value.utf8.count
        guard size <= maxBytes / 2 else { return }
        if let old = values[key] { bytes -= old.utf8.count; order.removeAll { $0 == key } }
        values[key] = value
        order.append(key)
        bytes += size
        while order.count > maxEntries || bytes > maxBytes, let oldest = order.first {
            order.removeFirst()
            if let v = values.removeValue(forKey: oldest) { bytes -= v.utf8.count }
        }
    }

    mutating func removeAll() { values.removeAll(); order.removeAll(); bytes = 0 }
}

struct StateHistoryItem: Identifiable {
    let id = UUID()
    let store: String
    let action: String?
    let stateJSON: String
    let date = Date()
}

struct NetworkFilter: Equatable {
    enum StatusClass: String, CaseIterable, Identifiable {
        case any = "Any", s2xx = "2xx", s3xx = "3xx", s4xx = "4xx", s5xx = "5xx", pending = "Pending"
        var id: String { rawValue }
    }

    var query = ""
    /// Empty means any method.
    var method = ""
    var statusClass: StatusClass = .any
    var failedOnly = false
    var mimeQuery = ""

    var isActive: Bool { self != NetworkFilter() }
    var hasSameDiscrete: (NetworkFilter) -> Bool {
        { $0.method == method && $0.statusClass == statusClass && $0.failedOnly == failedOnly }
    }
}

/// Lowercased once per request so filtering never re-lowercases 3000 URLs per keystroke.
private struct SearchRecord {
    let url: String
    let method: String
    let mime: String

    init(_ e: NetworkEntryInfo) {
        url = e.url.lowercased()
        method = e.method.uppercased()
        mime = (e.mimeType ?? "").lowercased()
    }
}

/// Filter terms are pre-lowercased once per filter change.
private struct CompiledFilter {
    let filter: NetworkFilter
    let query: String
    let mime: String

    init(_ f: NetworkFilter) {
        filter = f
        query = f.query.trimmingCharacters(in: .whitespaces).lowercased()
        mime = f.mimeQuery.trimmingCharacters(in: .whitespaces).lowercased()
    }

    func matches(_ e: NetworkEntryInfo, _ r: SearchRecord) -> Bool {
        if !query.isEmpty, !r.url.contains(query) { return false }
        if !mime.isEmpty, !r.mime.contains(mime) { return false }
        if !filter.method.isEmpty, r.method != filter.method { return false }
        if filter.failedOnly, !(e.error != nil || (e.status ?? 0) >= 400) { return false }
        switch filter.statusClass {
        case .any: return true
        case .pending: return e.status == nil && e.error == nil
        case .s2xx: return e.status.map { $0 / 100 == 2 } ?? false
        case .s3xx: return e.status.map { $0 / 100 == 3 } ?? false
        case .s4xx: return e.status.map { $0 / 100 == 4 } ?? false
        case .s5xx: return e.status.map { $0 / 100 == 5 } ?? false
        }
    }
}

@MainActor
@Observable
final class DevtoolsModel {
    var metroURL = "http://localhost:8081"
    @ObservationIgnored let symbolicator = Symbolicator()
    var targets: [TargetInfo] = []
    var status = "Disconnected"
    var connected = false

    var requests: [NetworkEntryInfo] = []
    /// Local arrival time of each request, used to correlate requests with React Query fetches.
    private(set) var seenAt: [String: Date] = [:]
    var selectedRequestID: String?
    var responseBody: String?

    /// What the filter bar edits; text changes are debounced before they reach `appliedFilter`.
    var networkFilter = NetworkFilter() {
        didSet { if networkFilter != oldValue { networkFilterChanged(from: oldValue) } }
    }
    /// Cached result of the applied filter, in arrival order. Views read this instead of filtering `requests`.
    private(set) var visibleRequests: [NetworkEntryInfo] = []
    private(set) var filterApplied = false
    /// Rows to show; with no filter this is `requests` itself, avoiding a second 3000-element copy-on-write per update.
    var displayedRequests: [NetworkEntryInfo] { filterApplied ? visibleRequests : requests }
    var exporting = false
    /// HAR export progress (bodies fetched so far / total); nil unless bodies are being fetched.
    private(set) var exportProgress: (done: Int, total: Int)?
    @ObservationIgnored private var exportCancelled = false
    @ObservationIgnored private var bodyCache = BodyCache()
    @ObservationIgnored private var bodyGeneration = 0
    private static let exportParallelism = 6

    @ObservationIgnored private var appliedFilter = CompiledFilter(NetworkFilter())
    @ObservationIgnored private var searchRecords: [String: SearchRecord] = [:]
    /// Ascending indices into `requests` of the rows in `visibleRequests`.
    @ObservationIgnored private var visibleIndices: [Int] = []
    @ObservationIgnored private var filterTask: Task<Void, Never>?

    var stores: [StoreInfo] = []
    var stateByStore: [String: String] = [:]
    var history: [StateHistoryItem] = []
    @ObservationIgnored let diffService = StateDiffService()
    @ObservationIgnored private var historyParsed = LRUCache<UUID, Any?>(capacity: 6)

    /// History for one store, newest first.
    func history(for store: String) -> [StateHistoryItem] { history.filter { $0.store == store } }

    /// Parses a history snapshot on demand; only a few parsed snapshots are kept.
    func parsedHistory(_ item: StateHistoryItem) -> Any? {
        if let hit = historyParsed.get(item.id) { return hit }
        let v = item.stateJSON.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        historyParsed.set(item.id, v)
        return v
    }

    /// Diffs two states off the main actor; nil if a source is gone or the request was cancelled.
    func stateDiff(store: String, from: DiffSource, to: DiffSource) async -> DiffResult? {
        func resolve(_ s: DiffSource) -> (key: String, input: DiffInput)? {
            switch s {
            case .live:
                guard stateByStore[store] != nil else { return nil }
                return ("live:\(stateVersion[store] ?? 0)", .parsed(parsedState(store)))
            case let .history(id):
                guard let h = history.first(where: { $0.id == id && $0.store == store }) else { return nil }
                if let hit = historyParsed.get(id) { return (id.uuidString, .parsed(hit)) }
                return (id.uuidString, .json(h.stateJSON))
            }
        }
        guard let a = resolve(from), let b = resolve(to) else { return nil }
        return await diffService.diff(store: store, from: a, to: b)
    }

    var lastError: String?
    private(set) var console: [ConsoleLine] = []
    /// Bumped on every console change so views can key cached results on it.
    private(set) var consoleVersion = 0
    private static let maxConsole = 5000
    /// Trimming in batches keeps removeFirst (O(n)) rare.
    private static let consoleTrimSlack = 500
    @ObservationIgnored private var consoleEpoch = 0
    @ObservationIgnored private var consoleCache: (epoch: Int, levels: Set<String>, filter: String, scanned: Int, rows: [ConsoleLine])?

    func clearConsole() {
        console.removeAll()
        consoleEpoch += 1
        consoleVersion &+= 1
    }

    private func appendConsole(_ line: ConsoleLine) {
        console.append(line)
        if console.count > Self.maxConsole + Self.consoleTrimSlack {
            console.removeFirst(console.count - Self.maxConsole)
            consoleEpoch += 1
        }
        consoleVersion &+= 1
    }

    /// Console lines matching the level set and text filter; appends are scanned incrementally, anything else rebuilds.
    func consoleRows(levels: Set<String>, filter: String) -> [ConsoleLine] {
        _ = consoleVersion
        func matches(_ l: ConsoleLine) -> Bool {
            levels.contains(l.info.level) && (filter.isEmpty || l.info.text.localizedCaseInsensitiveContains(filter))
        }
        if var c = consoleCache, c.epoch == consoleEpoch, c.levels == levels, c.filter == filter, c.scanned <= console.count {
            if c.scanned == console.count { return c.rows }
            c.rows.append(contentsOf: console[c.scanned...].filter(matches))
            c.scanned = console.count
            consoleCache = c
            return c.rows
        }
        let rows = console.filter(matches)
        consoleCache = (consoleEpoch, levels, filter, console.count, rows)
        return rows
    }
    var heap: [HeapSample] = []
    @ObservationIgnored private var heapTask: Task<Void, Never>?
    /// Set by the Performance tab; when false heap sampling drops from 2 s to 10 s.
    @ObservationIgnored var performanceVisible = false

    var frameState: FrameRecordingState = .idle
    var frameError: String?
    var frameData: FrameRecordingData?
    var selectedFrameSeq: UInt64?
    /// Screenshot bytes and decoded images live outside observation so they never trigger view updates.
    @ObservationIgnored let frameImages = FrameImageStore()
    @ObservationIgnored private var frameAutoStop: Task<Void, Never>?
    /// Bumped on every start and reset; async completions compare it so stale ones are discarded.
    @ObservationIgnored private var frameGeneration = 0
    static let maxFrameRecordingSeconds = 60

    func startFrameRecording() async {
        guard let d = devtools, frameState == .idle else { return }
        frameState = .starting
        clearFrameRecording()
        frameGeneration += 1
        let token = frameGeneration
        do {
            try await d.startFrameRecording()
        } catch {
            if token == frameGeneration { frameState = .idle; frameError = error.localizedDescription }
            return
        }
        guard token == frameGeneration else {
            // Disconnected or reset while starting: don't leave a Tracing session behind.
            Task { _ = try? await d.stopFrameRecording() }
            return
        }
        frameState = .recording(Date())
        frameAutoStop = Task { [weak self] in
            try? await Task.sleep(for: .seconds(Self.maxFrameRecordingSeconds))
            if !Task.isCancelled, self?.frameGeneration == token { await self?.stopFrameRecording() }
        }
    }

    func stopFrameRecording() async {
        guard case let .recording(start) = frameState else { return }
        guard let d = devtools else { frameState = .idle; frameError = "not connected"; return }
        frameAutoStop?.cancel()
        frameAutoStop = nil
        frameState = .collecting
        let token = frameGeneration
        do {
            let r = try await d.stopFrameRecording()
            guard token == frameGeneration else { return }
            frameImages.set(r.screenshots)
            frameData = FrameRecordingData(r)
            selectedFrameSeq = frameData?.worstFrame?.seq
            frameState = .idle
        } catch {
            guard token == frameGeneration else { return }
            let msg = error.localizedDescription
            frameError = msg
            // Stay recoverable: let the user press Stop again unless the session is gone.
            let gone = ["not started", "not been started", "closed", "not connected"].contains { msg.lowercased().contains($0) }
            frameState = gone ? .idle : .recording(start)
        }
    }

    func clearFrameRecording() {
        frameData = nil
        frameError = nil
        selectedFrameSeq = nil
        frameImages.removeAll()
    }

    fileprivate func dropFrameRecordingOnConnectionLoss() {
        guard frameState != .idle else { return }
        frameGeneration += 1
        frameAutoStop?.cancel()
        frameAutoStop = nil
        frameState = .idle
        frameError = "Connection lost; the frame recording was discarded."
    }

    private func resetFrameRecording() {
        let wasActive = frameState != .idle
        frameGeneration += 1
        frameAutoStop?.cancel()
        frameAutoStop = nil
        frameState = .idle
        clearFrameRecording()
        // Leave no Tracing session behind: RN allows only one.
        if wasActive, let d = devtools { Task { _ = try? await d.stopFrameRecording() } }
    }

    /// Main JS runtimes first; helper runtimes (Reanimated worklets, etc.) are listed after.
    /// Bridgeless RN titles the main runtime after the app bundle id, so classify by exclusion.
    private func isHelper(_ t: TargetInfo) -> Bool {
        let s = (t.title + " " + t.description).lowercased()
        return ["reanimated", "worklet", "ui runtime", "experimental (improved"].contains { s.contains($0) }
    }
    var mainTargets: [TargetInfo] {
        targets.filter { !isHelper($0) }.sorted { page($0) < page($1) }
    }
    var otherTargets: [TargetInfo] { targets.filter { isHelper($0) } }

    /// Metro ids look like `<device>-<page>`; the page number is what distinguishes duplicate titles.
    func page(_ t: TargetInfo) -> Int { Int(t.id.split(separator: "-").last ?? "") ?? 0 }
    private var devtools: Devtools?
    private var indexByID: [String: Int] = [:]
    private static let maxRequests = 3000
    private static let maxHistoryPerStore = 100
    private static let maxHistory = 300
    /// History keeps whole-state copies, so skip very large or high-churn stores.
    private static let historyMaxBytes = 256 * 1024
    private static let noHistory: Set<String> = ["react-query", "performance", "react-tree", "react-renders"]

    @ObservationIgnored private var stateVersion: [String: Int] = [:]
    @ObservationIgnored private var parsedCache: [String: (version: Int, value: Any?)] = [:]
    /// Last applied adapter sequence number per store; patches must continue from it.
    @ObservationIgnored private var lastSeq: [String: UInt64] = [:]
    /// Stores whose patch stream broke; patches are ignored until the next snapshot.
    @ObservationIgnored private var desynced: Set<String> = []
    @ObservationIgnored private var resyncing: Set<String> = []
    /// Stores whose parsed value is newer than `stateByStore`'s text (serialized once per batch).
    @ObservationIgnored private var textStale: Set<String> = []
    @ObservationIgnored private var pendingHistory: [String: String?] = [:]

    /// Parsed JSON of a store's state, cached until the next update so views don't re-parse per render.
    func parsedState(_ store: String) -> Any? {
        // Observed so views re-render on patches, which update the cache without touching stateByStore.
        _ = patchTick
        let v = stateVersion[store] ?? 0
        if let c = parsedCache[store], c.version == v { return c.value }
        let value = stateByStore[store].flatMap { $0.data(using: .utf8) }
            .flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        parsedCache[store] = (v, value)
        return value
    }

    private(set) var patchTick = 0

    /// Paths touched by the patches of the latest batch, keyed by store; absent when the latest update was a full state.
    @ObservationIgnored private var lastChangedPaths: [String: (version: Int, paths: Set<String>)] = [:]
    @ObservationIgnored private var batchChanged: [String: Set<String>] = [:]
    /// Stores whose patch-derived paths would be partial this batch (snapshot, fallback or desync); consumers must diff.
    @ObservationIgnored private var changedPoisoned: Set<String> = []

    /// Patch-derived changed paths for the store's current version, consumed once; nil means callers should diff snapshots.
    func takeChangedPaths(_ store: String) -> Set<String>? {
        guard let c = lastChangedPaths.removeValue(forKey: store), c.version == (stateVersion[store] ?? 0) else { return nil }
        return c.paths
    }

    var probes: [String: TargetProbe] = [:]
    var probing = false
    var activeTargetID: String?
    private static let lastTargetKey = "lastTargetSignature"

    /// Stable across app relaunches (page ids change, these don't).
    private func signature(_ t: TargetInfo) -> String { "\(t.title)|\(t.description)|\(t.deviceName)" }

    func refreshTargets() async {
        do {
            targets = try await listTargets(metroUrl: metroURL)
            status = targets.isEmpty ? "No debuggable targets" : "\(targets.count) target(s)"
        } catch {
            status = "Metro unreachable: \(error.localizedDescription)"
        }
    }

    /// Reconnects to the last-used runtime; if several pages match, probes to pick the active one.
    func autoConnectOnLaunch() async {
        await refreshTargets()
        guard !connected else { return }
        let sig = UserDefaults.standard.string(forKey: Self.lastTargetKey)
        var candidates = sig.map { s in targets.filter { signature($0) == s } } ?? []
        // A different app than last time (e.g. new bundle id): fall back to the main runtimes.
        if candidates.isEmpty { candidates = mainTargets }
        if candidates.count == 1 {
            await connect(candidates[0])
        } else if candidates.count > 1 {
            await detectActive()
            if let id = activeTargetID, let t = candidates.first(where: { $0.id == id }) { await connect(t) }
        }
    }

    /// Probes each Bridge page (read-only). Metro keeps one debugger per device, so this must not
    /// run while connected.
    func detectActive() async {
        guard !connected, !probing else { return }
        probing = true
        defer { probing = false }
        status = "Probing runtimes…"
        let results = await probeTargets(targets: mainTargets)
        probes = Dictionary(uniqueKeysWithValues: results.map { ($0.id, $0) })
        func score(_ p: TargetProbe) -> (Int, Int, Int) {
            (Int(p.events), max(Int(p.reactRoots ?? 0), 0), Int(p.id.split(separator: "-").last ?? "") ?? 0)
        }
        let best = results.filter { $0.reachable }.max { score($0) < score($1) }
        // Only claim "active" when there is real evidence (events or a mounted React root).
        activeTargetID = best.flatMap { $0.events > 0 || ($0.reactRoots ?? 0) > 0 ? $0.id : nil }
        status = activeTargetID == nil ? "No active runtime detected" : "Active runtime detected"
    }

    func label(_ t: TargetInfo) -> String {
        var s = "Bridge · page \(page(t))"
        if let p = probes[t.id] {
            if !p.reachable {
                s += " · unreachable"
            } else {
                if let r = p.reactRoots, r >= 0 { s += " · \(r) root\(r == 1 ? "" : "s")" }
                if let up = p.uptimeMs { s += " · up \(Self.duration(up / 1000))" }
                if p.events > 0 { s += " · \(p.events) events" }
            }
        }
        return t.id == activeTargetID ? s + " ✓ active" : s
    }

    private static func duration(_ seconds: Double) -> String {
        seconds < 60 ? "\(Int(seconds))s" : seconds < 3600 ? "\(Int(seconds / 60))m" : String(format: "%.1fh", seconds / 3600)
    }

    func connect(_ target: TargetInfo) async {
        resetFrameRecording()
        devtools?.disconnect()
        do {
            let bridge = ListenerBridge(model: self)
            devtools = try await Devtools.connect(metroUrl: metroURL, target: target, listener: bridge)
            UserDefaults.standard.set(signature(target), forKey: Self.lastTargetKey)
            status = "Connecting to \(target.title)…"
            startHeapPolling()
        } catch {
            status = "Connect failed: \(error.localizedDescription)"
        }
    }

    func disconnect() {
        resetFrameRecording()
        devtools?.disconnect()
        heapTask?.cancel()
        heapTask = nil
    }

    /// Samples JS heap usage every 2 s while the Performance tab is visible (10 s otherwise), while connected (a 10-minute window).
    private func startHeapPolling() {
        heapTask?.cancel()
        heapTask = Task { [weak self] in
            while !Task.isCancelled {
                if let self, let d = self.devtools,
                   let json = try? await d.heapUsage(),
                   let o = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any],
                   let used = (o["usedSize"] as? NSNumber)?.doubleValue {
                    self.heap.append(HeapSample(date: Date(), used: used, total: (o["totalSize"] as? NSNumber)?.doubleValue ?? used))
                    if self.heap.count > 300 { self.heap.removeFirst(self.heap.count - 300) }
                }
                // Wake each second so opening the Performance tab speeds sampling up promptly.
                var waited = 0
                repeat {
                    try? await Task.sleep(for: .seconds(1))
                    waited += 1
                } while !Task.isCancelled && waited < (self?.performanceVisible == true ? 2 : 10)
            }
        }
    }

    func collectGarbage() async {
        await run { try await self.devtools?.collectGarbage() }
    }

    func request(id: String?) -> NetworkEntryInfo? {
        guard let id, let i = indexByID[id], i < requests.count else { return nil }
        return requests[i]
    }

    func clearNetwork() {
        requests.removeAll()
        indexByID.removeAll()
        seenAt.removeAll()
        searchRecords.removeAll()
        visibleIndices.removeAll()
        visibleRequests.removeAll()
        bodyCache.removeAll()
    }

    // MARK: Network filtering

    private func networkFilterChanged(from old: NetworkFilter) {
        let new = networkFilter
        let textChanged = new.query != old.query || new.mimeQuery != old.mimeQuery
        let discreteChanged = !new.hasSameDiscrete(old)
        filterTask?.cancel()
        filterTask = nil
        if discreteChanged || !textChanged {
            applyNetworkFilter()
        } else {
            filterTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(200))
                guard !Task.isCancelled else { return }
                self?.applyNetworkFilter()
            }
        }
    }

    private func applyNetworkFilter() {
        appliedFilter = CompiledFilter(networkFilter)
        rebuildVisible()
    }

    private func rebuildVisible() {
        filterApplied = appliedFilter.filter.isActive
        guard filterApplied else {
            visibleIndices = []
            visibleRequests = []
            return
        }
        var idx: [Int] = []
        var rows: [NetworkEntryInfo] = []
        for (i, e) in requests.enumerated() {
            if let r = searchRecords[e.id], appliedFilter.matches(e, r) { idx.append(i); rows.append(e) }
        }
        visibleIndices = idx
        visibleRequests = rows
    }

    /// Position in `visibleIndices` where `index` is or would be inserted.
    private func visiblePosition(of index: Int) -> Int {
        var lo = 0, hi = visibleIndices.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if visibleIndices[mid] < index { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    private func updateVisible(at index: Int, entry: NetworkEntryInfo, isNew: Bool) {
        guard filterApplied else { return }
        let matches = searchRecords[entry.id].map { appliedFilter.matches(entry, $0) } ?? false
        if isNew {
            if matches { visibleIndices.append(index); visibleRequests.append(entry) }
            return
        }
        let pos = visiblePosition(of: index)
        let present = pos < visibleIndices.count && visibleIndices[pos] == index
        switch (present, matches) {
        case (true, true): visibleRequests[pos] = entry
        case (true, false): visibleIndices.remove(at: pos); visibleRequests.remove(at: pos)
        case (false, true): visibleIndices.insert(index, at: pos); visibleRequests.insert(entry, at: pos)
        case (false, false): break
        }
    }

    // MARK: HAR export

    func cancelExport() { exportCancelled = true }

    /// Fetches bodies (only when requested) with bounded parallelism, encodes off the main actor, then writes `url`.
    func exportHAR(to url: URL, filtered: Bool, includeBodies: Bool) async {
        guard !exporting else { return }
        exporting = true
        exportCancelled = false
        defer { exporting = false; exportProgress = nil }
        let entries = filtered ? displayedRequests : requests
        var bodies: [String?] = Array(repeating: nil, count: entries.count)
        if includeBodies {
            exportProgress = (0, entries.count)
            var next = 0, done = 0
            await withTaskGroup(of: (Int, String).self) { @MainActor group in
                @MainActor func launch() {
                    guard next < entries.count, !exportCancelled else { return }
                    let i = next
                    next += 1
                    group.addTask { [self] in (i, await self.fetchBody(for: entries[i])) }
                }
                for _ in 0..<Self.exportParallelism { launch() }
                while let (i, body) = await group.next() {
                    bodies[i] = body
                    done += 1
                    exportProgress = (done, entries.count)
                    launch()
                }
            }
            if exportCancelled { return }
        }
        let items = entries.enumerated().map { i, e in
            HARExport.Item(entry: e, wallClock: seenAt[e.id] ?? Date(), rawBody: bodies[i])
        }
        do {
            try await Task.detached(priority: .userInitiated) {
                try HARExport.encode(items).write(to: url, options: .atomic)
            }.value
            lastError = nil
        } catch {
            lastError = "HAR export failed: \(error.localizedDescription)"
        }
    }

    func loadBody(for entry: NetworkEntryInfo) async {
        bodyGeneration += 1
        let generation = bodyGeneration
        if let cached = bodyCache.get(entry.id) {
            responseBody = cached
            return
        }
        responseBody = nil
        let body = await fetchBody(for: entry)
        // Ignore a slow reply for a request that is no longer the latest selection.
        if generation == bodyGeneration, selectedRequestID == entry.id { responseBody = body }
    }

    /// Response body without touching the UI selection state; finished successful bodies are cached.
    func fetchBody(for entry: NetworkEntryInfo) async -> String {
        if let cached = bodyCache.get(entry.id) { return cached }
        do {
            let body = try await devtools?.responseBody(requestId: entry.requestId) ?? ""
            if entry.finishedAt != nil, entry.error == nil, devtools != nil { bodyCache.set(entry.id, body) }
            return body
        } catch { return "Unavailable: \(error.localizedDescription)" }
    }

    // MARK: State injection

    func replaceState(store: String, json: String) async {
        await run { try await self.devtools?.replaceState(store: store, stateJson: json) }
    }

    func setPath(store: String, path: String, valueJSON: String) async {
        await setPath(store: store, parts: path.split(separator: ".").map(String.init), valueJSON: valueJSON)
    }

    func setPath(store: String, parts: [String], valueJSON: String) async {
        await run { try await self.devtools?.setPath(store: store, path: parts, valueJson: valueJSON) }
    }

    /// Pulls a store's state straight from the app without touching the synced copy (for on-demand stores like react-tree).
    func pullState(store: String) async -> Any? {
        guard let devtools, let json = try? await devtools.getState(store: store) else { return nil }
        return try? JSONSerialization.jsonObject(with: Data(json.utf8), options: .fragmentsAllowed)
    }

    /// Component tree snapshot; the adapter only builds it once asked, so the first pull may need a `refresh` first.
    func pullReactTree() async -> [String: Any]? {
        var s = await pullState(store: "react-tree") as? [String: Any]
        if s != nil, !(s?["nodes"] is [Any]) {
            await dispatch(store: "react-tree", actionJSON: #"{"type":"refresh"}"#)
            s = await pullState(store: "react-tree") as? [String: Any]
        }
        return s
    }

    func dispatch(store: String, actionJSON: String) async {
        await run { try await self.devtools?.dispatch(store: store, actionJson: actionJSON) }
    }

    private func run(_ op: @escaping () async throws -> Void) async {
        do { try await op(); lastError = nil } catch { lastError = error.localizedDescription }
    }

    // MARK: Listener callbacks (batched on the main actor)

    enum Event {
        case network(NetworkEntryInfo), state(StateEventInfo), console(ConsoleEntryInfo), connection(ConnectionStatus)
    }

    fileprivate func apply(_ events: [Event]) {
        changedPoisoned.removeAll()
        for e in events {
            switch e {
            case let .network(n): receive(network: n)
            case let .state(s): receive(state: s)
            case let .console(c): receive(console: c)
            case let .connection(c): connection(c)
            }
        }
        for store in textStale { flushText(store) }
        batchChanged.removeAll()
        changedPoisoned.removeAll()
        for (store, action) in pendingHistory {
            guard let s = stateByStore[store], s.utf8.count <= Self.historyMaxBytes else { continue }
            history.insert(StateHistoryItem(store: store, action: action, stateJSON: s), at: 0)
        }
        pendingHistory.removeAll()
        trimHistory()
    }

    /// Newest-first list: keep at most N per store so a chatty store can't evict the others, then a global cap.
    private func trimHistory() {
        var seen: [String: Int] = [:]
        var kept: [StateHistoryItem] = []
        kept.reserveCapacity(min(history.count, Self.maxHistory))
        for h in history {
            let n = seen[h.store, default: 0]
            if n < Self.maxHistoryPerStore { seen[h.store] = n + 1; kept.append(h) }
            if kept.count >= Self.maxHistory { break }
        }
        if kept.count != history.count { history = kept }
    }

    fileprivate func receive(network entry: NetworkEntryInfo) {
        searchRecords[entry.id] = SearchRecord(entry)
        if let i = indexByID[entry.id] {
            requests[i] = entry
            updateVisible(at: i, entry: entry, isNew: false)
        } else {
            indexByID[entry.id] = requests.count
            requests.append(entry)
            seenAt[entry.id] = Date()
            if requests.count > Self.maxRequests {
                trimRequests()
            } else {
                updateVisible(at: requests.count - 1, entry: entry, isNew: true)
            }
        }
    }

    private func trimRequests() {
        let drop = requests.count - Self.maxRequests + Self.maxRequests / 5
        for e in requests.prefix(drop) { seenAt[e.id] = nil; searchRecords[e.id] = nil }
        requests.removeFirst(drop)
        indexByID = Dictionary(uniqueKeysWithValues: requests.enumerated().map { ($1.id, $0) })
        rebuildVisible()
    }

    fileprivate func receive(state event: StateEventInfo) {
        switch event.kind {
        case let .register(library, writable):
            let info = StoreInfo(id: event.store, library: library, writable: writable)
            if let i = stores.firstIndex(where: { $0.id == info.id }) { stores[i] = info } else { stores.append(info) }
        case .snapshot:
            if let s = event.stateJson { setFull(event.store, s, seq: event.seq) }
        case .patch:
            receive(patch: event)
        case .update:
            guard let s = event.stateJson else { return }
            setFull(event.store, s, seq: event.seq)
            guard !Self.noHistory.contains(event.store), s.utf8.count <= Self.historyMaxBytes else { return }
            history.insert(StateHistoryItem(store: event.store, action: event.actionJson, stateJSON: s), at: 0)
            trimHistory()
        }
    }

    private func setFull(_ store: String, _ json: String, seq: UInt64?) {
        stateByStore[store] = json
        stateVersion[store, default: 0] += 1
        poisonChanged(store)
        textStale.remove(store)
        lastSeq[store] = seq
        desynced.remove(store)
        resyncing.remove(store)
    }

    private func receive(patch event: StateEventInfo) {
        let store = event.store
        guard let seq = event.seq, let base = event.baseSeq, let ops = event.patchJson else { return }
        if desynced.contains(store) {
            if !resyncing.contains(store) { requestResync(store) }
            return
        }
        guard lastSeq[store] == base, stateByStore[store] != nil else { markDesynced(store); return }
        guard let next = try? applyPatch(parsedState(store), opsJSON: ops) else { markDesynced(store); return }
        let v = (stateVersion[store] ?? 0) + 1
        stateVersion[store] = v
        parsedCache[store] = (v, next)
        if !changedPoisoned.contains(store), let paths = patchChangedPaths(opsJSON: ops) {
            batchChanged[store, default: []].formUnion(paths)
            lastChangedPaths[store] = (v, batchChanged[store] ?? paths)
        } else {
            poisonChanged(store)
        }
        patchTick &+= 1
        lastSeq[store] = seq
        textStale.insert(store)
        // History is captured once per batch (see apply) so a burst of patches costs one serialization.
        if !Self.noHistory.contains(store) { pendingHistory[store] = event.actionJson }
    }

    @discardableResult
    private func flushText(_ store: String) -> String? {
        guard textStale.remove(store) != nil else { return stateByStore[store] }
        guard let value = parsedCache[store]?.value,
              let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed]),
              let text = String(data: data, encoding: .utf8) else { return markDesynced(store) }
        stateByStore[store] = text
        return text
    }

    private func poisonChanged(_ store: String) {
        changedPoisoned.insert(store)
        lastChangedPaths[store] = nil
        batchChanged[store] = nil
    }

    @discardableResult
    private func markDesynced(_ store: String) -> String? {
        poisonChanged(store)
        desynced.insert(store)
        textStale.remove(store)
        requestResync(store)
        return nil
    }

    /// Asks the adapter for a full snapshot (which clears the desync); falls back to plain getState for old adapters.
    private func requestResync(_ store: String) {
        guard let devtools else { return }
        resyncing.insert(store)
        Task { [weak self] in
            do {
                try await devtools.resyncState(store: store)
            } catch {
                guard let json = try? await devtools.getState(store: store) else {
                    self?.resyncing.remove(store)
                    return
                }
                self?.setFull(store, json, seq: nil)
            }
        }
    }

    fileprivate func receive(console entry: ConsoleEntryInfo) {
        appendConsole(ConsoleLine(info: entry))
    }

    fileprivate func connection(_ s: ConnectionStatus) {
        switch s {
        case .connected:
            connected = true
            status = "Connected"
            // Stores re-announce after a reload; drop stale ones so the list reflects the new runtime.
            stores.removeAll()
            lastSeq.removeAll(); desynced.removeAll(); resyncing.removeAll(); textStale.removeAll()
            appendConsole(ConsoleLine(info: ConsoleEntryInfo(
                level: "info", text: "── connected ──", timestamp: 0, stack: nil)))
        case let .reconnecting(attempt):
            connected = false
            status = "Reconnecting… (attempt \(attempt))"
            dropFrameRecordingOnConnectionLoss()
        case .disconnected:
            connected = false
            status = "Disconnected"
            dropFrameRecordingOnConnectionLoss()
            devtools = nil
        }
    }
}

/// Coalesces listener callbacks and applies them to the model at most ~10 times per second.
private final class ListenerBridge: DevtoolsListener, @unchecked Sendable {
    private enum Item {
        case network(NetworkEntryInfo), state(StateEventInfo), console(ConsoleEntryInfo), connection(ConnectionStatus)
    }

    private weak var model: DevtoolsModel?
    private let lock = NSLock()
    private var pending: [Item] = []
    private var scheduled = false

    init(model: DevtoolsModel) { self.model = model }

    private func enqueue(_ item: Item) {
        lock.lock()
        pending.append(item)
        let needsSchedule = !scheduled
        scheduled = true
        lock.unlock()
        guard needsSchedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self] in self?.flush() }
    }

    private func flush() {
        lock.lock()
        let items = pending
        pending = []
        scheduled = false
        lock.unlock()
        MainActor.assumeIsolated {
            guard let model else { return }
            model.apply(items.map { item -> DevtoolsModel.Event in
                switch item {
                case let .network(e): return .network(e)
                case let .state(e): return .state(e)
                case let .console(e): return .console(e)
                case let .connection(s): return .connection(s)
                }
            })
        }
    }

    func onNetwork(entry: NetworkEntryInfo) { enqueue(.network(entry)) }
    func onState(event: StateEventInfo) { enqueue(.state(event)) }
    func onConsole(entry: ConsoleEntryInfo) { enqueue(.console(entry)) }
    func onConnection(status: ConnectionStatus) { enqueue(.connection(status)) }
}
