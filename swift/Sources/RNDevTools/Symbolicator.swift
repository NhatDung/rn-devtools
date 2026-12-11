import Foundation

/// One parsed stack line. `raw` is always kept so unparseable or unmapped frames fall back to the original text.
struct StackFrame: Identifiable, Hashable, Sendable {
    let id = UUID()
    var raw: String
    var function: String
    var file: String
    var line: Int
    var column: Int
    /// True once Metro mapped it to an original source location.
    var symbolicated = false
    var isLibrary = false
    /// Path relative to the project root when it lives under it, else the mapped path.
    var displayPath: String { file }
    /// Absolute path, only set for mapped frames under the configured project root.
    var absolutePath: String?

    /// `fn  path:line:col`, or the raw line when the frame was not parsed.
    var text: String {
        guard line > 0 else { return raw }
        let loc = "\(file):\(line)" + (column > 0 ? ":\(column)" : "")
        return function.isEmpty ? loc : "\(function)  \(loc)"
    }
}

struct SymbolicatedStack: Sendable {
    var frames: [StackFrame]
    /// True if at least one frame was mapped to source.
    var symbolicated: Bool
    var text: String { frames.map(\.text).joined(separator: "\n") }
}

/// Resolves Hermes/Metro bundle positions to original sources through Metro's `POST /symbolicate`.
/// Any failure (Metro down, bad response, missing/stale map) leaves the raw frames untouched.
/// A local `.map` (VLQ) fallback is intentionally not implemented: Metro serves the map for the live bundle and
/// a hand-rolled decoder adds risk for little gain.
actor Symbolicator {
    private struct Key: Hashable { let file: String; let line: Int; let column: Int }
    private struct Mapped: Sendable { let function: String?; let file: String; let line: Int; let column: Int }

    static let maxFramesPerStack = 100
    static let maxFramesPerRequest = 200
    private static let cacheLimit = 2000
    private static let requestTimeout: TimeInterval = 3

    private var cache: [Key: (value: Mapped, tick: Int)] = [:]
    private var tick = 0
    private var negative: [Key: Date] = [:]
    private var backoffUntil = Date.distantPast
    private static let negativeTTL: TimeInterval = 30
    private static let backoff: TimeInterval = 5
    private var inflight: [Key: Task<Void, Never>] = [:]
    private let session: URLSession = {
        let c = URLSessionConfiguration.ephemeral
        c.timeoutIntervalForRequest = requestTimeout
        c.timeoutIntervalForResource = requestTimeout + 1
        return URLSession(configuration: c)
    }()

    // MARK: Parsing

    private static let parenFrame = try! NSRegularExpression(pattern: #"^\s*(?:at\s+)?(.*?)\s*\((\S.*?):(\d+):(\d+)\)\s*$"#)
    private static let bareFrame = try! NSRegularExpression(pattern: #"^\s*at\s+(\S.*?):(\d+):(\d+)\s*$"#)
    private static let atSignFrame = try! NSRegularExpression(pattern: #"^\s*([^@\s]*)@(\S.*?):(\d+):(\d+)\s*$"#)

    /// Parses `fn (url:l:c)`, `at fn (url:l:c)`, `at url:l:c` and `fn@url:l:c`. Other lines become raw frames.
    nonisolated static func parse(_ stack: String) -> [StackFrame] {
        stack.split(separator: "\n", omittingEmptySubsequences: true).prefix(maxFramesPerStack).map { sub in
            let line = String(sub)
            func grp(_ m: NSTextCheckingResult, _ i: Int) -> String {
                Range(m.range(at: i), in: line).map { String(line[$0]) } ?? ""
            }
            let r = NSRange(line.startIndex..., in: line)
            if let m = parenFrame.firstMatch(in: line, range: r) {
                return StackFrame(raw: line, function: grp(m, 1), file: grp(m, 2), line: Int(grp(m, 3)) ?? 0, column: Int(grp(m, 4)) ?? 0)
            }
            if let m = bareFrame.firstMatch(in: line, range: r) {
                return StackFrame(raw: line, function: "", file: grp(m, 1), line: Int(grp(m, 2)) ?? 0, column: Int(grp(m, 3)) ?? 0)
            }
            if let m = atSignFrame.firstMatch(in: line, range: r) {
                return StackFrame(raw: line, function: grp(m, 1), file: grp(m, 2), line: Int(grp(m, 3)) ?? 0, column: Int(grp(m, 4)) ?? 0)
            }
            return StackFrame(raw: line, function: "", file: "", line: 0, column: 0)
        }
    }

    // MARK: API

    /// Symbolicates several stacks with one batched Metro request for all distinct uncached frames.
    func symbolicate(_ stacks: [String], metroURL: String, projectRoot: URL?) async -> [SymbolicatedStack] {
        var parsed = stacks.map { Self.parse($0) }
        var wanted: [Key] = []
        var seen = Set<Key>()
        let now = Date()
        let backingOff = now < backoffUntil
        for f in parsed.joined() where Self.isBundleURL(f.file) && f.line > 0 {
            let k = Key(file: f.file, line: f.line, column: f.column)
            if seen.insert(k).inserted, cache[k] == nil, !backingOff, (negative[k] ?? .distantPast) <= now { wanted.append(k) }
        }
        let fresh = wanted.filter { inflight[$0] == nil }
        var tasks: [Task<Void, Never>] = []
        var start = 0
        while start < fresh.count {
            let batch = Array(fresh[start..<min(start + Self.maxFramesPerRequest, fresh.count)])
            start += Self.maxFramesPerRequest
            let t = Task { await self.fetch(batch, metroURL: metroURL) }
            for k in batch { inflight[k] = t }
            tasks.append(t)
        }
        // Also wait on requests another caller already started for the same frames.
        for k in wanted { if let t = inflight[k] { tasks.append(t) } }
        for t in tasks { await t.value }

        let root = projectRoot?.standardizedFileURL.path
        for i in parsed.indices {
            for j in parsed[i].indices {
                let f = parsed[i][j]
                guard Self.isBundleURL(f.file), f.line > 0,
                      let entry = cache[Key(file: f.file, line: f.line, column: f.column)] else { continue }
                let m = entry.value
                tick += 1
                cache[Key(file: f.file, line: f.line, column: f.column)] = (m, tick)
                var out = f
                out.function = (m.function?.isEmpty == false ? m.function! : f.function)
                out.line = m.line
                out.column = m.column
                out.symbolicated = true
                out.isLibrary = m.file.contains("/node_modules/")
                if let root, m.file.hasPrefix(root + "/") {
                    out.file = String(m.file.dropFirst(root.count + 1))
                    out.absolutePath = m.file
                } else if let r = m.file.range(of: "/node_modules/", options: .backwards), out.isLibrary {
                    out.file = "node_modules/" + m.file[r.upperBound...]
                } else {
                    out.file = m.file
                }
                parsed[i][j] = out
            }
        }
        return parsed.map { frames in SymbolicatedStack(frames: frames, symbolicated: frames.contains { $0.symbolicated }) }
    }

    func symbolicate(_ stack: String, metroURL: String, projectRoot: URL?) async -> SymbolicatedStack {
        await symbolicate([stack], metroURL: metroURL, projectRoot: projectRoot)[0]
    }

    // MARK: Metro

    private nonisolated static func isBundleURL(_ s: String) -> Bool { s.hasPrefix("http://") || s.hasPrefix("https://") }

    private func fetch(_ keys: [Key], metroURL: String) async {
        defer { for k in keys { inflight[k] = nil } }
        guard let url = URL(string: metroURL.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/symbolicate") else { return }
        let body: [String: Any] = ["stack": keys.map {
            ["file": $0.file, "lineNumber": $0.line, "column": $0.column, "methodName": "?"] as [String: Any]
        }]
        guard let data = try? JSONSerialization.data(withJSONObject: body) else { return }
        var req = URLRequest(url: url, timeoutInterval: Self.requestTimeout)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = data
        guard let (respData, resp) = try? await session.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let obj = try? JSONSerialization.jsonObject(with: respData) as? [String: Any],
              let stack = obj["stack"] as? [[String: Any]], stack.count == keys.count else {
            backoffUntil = Date().addingTimeInterval(Self.backoff)
            return
        }
        for (k, f) in zip(keys, stack) {
            // Unmapped frames are negatively cached briefly so a reloaded bundle can still map later.
            guard let file = f["file"] as? String, !Self.isBundleURL(file), let line = (f["lineNumber"] as? NSNumber)?.intValue, line > 0 else {
                negative[k] = Date().addingTimeInterval(Self.negativeTTL)
                continue
            }
            let name = f["methodName"] as? String
            tick += 1
            cache[k] = (Mapped(function: name == "?" ? nil : name, file: file, line: line, column: (f["column"] as? NSNumber)?.intValue ?? 0), tick)
        }
        if negative.count > Self.cacheLimit { negative = negative.filter { $0.value > Date() } }
        if negative.count > Self.cacheLimit { negative.removeAll() }
        if cache.count > Self.cacheLimit {
            let drop = cache.sorted { $0.value.tick < $1.value.tick }.prefix(cache.count / 4)
            for (k, _) in drop { cache[k] = nil }
        }
    }
}

/// Runs `work` but gives up after `seconds`, returning nil. The work is not awaited past the deadline.
func withDeadline<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async -> T) async -> T? {
    await withCheckedContinuation { (cont: CheckedContinuation<T?, Never>) in
        let once = OnceBox()
        let job = Task {
            let v = await work()
            if once.claim() { cont.resume(returning: v) }
        }
        Task {
            try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
            if once.claim() { cont.resume(returning: nil); job.cancel() }
        }
    }
}

private final class OnceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    func claim() -> Bool { lock.lock(); defer { lock.unlock() }; if done { return false }; done = true; return true }
}
