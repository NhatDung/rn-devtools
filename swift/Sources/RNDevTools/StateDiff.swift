import Foundation

enum DiffKind: String, CaseIterable {
    case added, removed, changed
}

struct DiffEntry: Identifiable, @unchecked Sendable {
    let id: Int
    let path: [String]
    let kind: DiffKind
    /// nil means the key/index is missing; `NSNull` is a real JSON null.
    let before: Any?
    let after: Any?

    var dotted: String { path.isEmpty ? "(root)" : path.joined(separator: ".") }
}

struct DiffResult: @unchecked Sendable {
    var entries: [DiffEntry] = []
    /// Set when the entry or node-visit budget was hit; the list is then incomplete.
    var truncated = false
    var visited = 0

    func count(_ kind: DiffKind) -> Int { entries.reduce(0) { $0 + ($1.kind == kind ? 1 : 0) } }
}

enum StateDiff {
    static let defaultMaxEntries = 5000
    static let defaultMaxNodes = 400_000

    private enum Tag { case dict, array, null, bool, number, string, other }

    private static func tag(_ v: Any) -> Tag {
        if v is NSNull { return .null }
        if v is [String: Any] { return .dict }
        if v is [Any] { return .array }
        if v is String { return .string }
        if let n = v as? NSNumber { return CFGetTypeID(n) == CFBooleanGetTypeID() ? .bool : .number }
        return .other
    }

    private static func sameLeaf(_ a: Any, _ b: Any, _ t: Tag) -> Bool {
        switch t {
        case .null: return true
        case .string: return (a as? String) == (b as? String)
        case .bool, .number: return (a as? NSNumber)?.isEqual(b as? NSNumber) ?? false
        default: return (a as AnyObject).isEqual(b)
        }
    }

    /// Structural diff. Added/removed containers are reported once at their root, not per descendant.
    /// Arrays are compared by index. `nil` is "missing", distinct from `NSNull`.
    /// Returns nil if the surrounding task was cancelled.
    static func diff(_ old: Any?, _ new: Any?, maxEntries: Int = defaultMaxEntries, maxNodes: Int = defaultMaxNodes) -> DiffResult? {
        var out = DiffResult()
        var path: [String] = []
        var stop = false
        var cancelled = false

        func emit(_ kind: DiffKind, _ b: Any?, _ a: Any?) {
            if out.entries.count >= maxEntries { out.truncated = true; stop = true; return }
            out.entries.append(DiffEntry(id: out.entries.count, path: path, kind: kind, before: b, after: a))
        }

        func walk(_ a: Any?, _ b: Any?) {
            if stop { return }
            out.visited += 1
            if out.visited > maxNodes { out.truncated = true; stop = true; return }
            if out.visited & 1023 == 0, Task.isCancelled { cancelled = true; stop = true; return }
            switch (a, b) {
            case (nil, nil): return
            case (nil, let y?): emit(.added, nil, y)
            case (let x?, nil): emit(.removed, x, nil)
            case let (x?, y?):
                let tx = tag(x), ty = tag(y)
                if tx != ty { emit(.changed, x, y); return }
                switch tx {
                case .dict:
                    let dx = x as! [String: Any], dy = y as! [String: Any]
                    for k in Set(dx.keys).union(dy.keys).sorted() {
                        if stop { return }
                        path.append(k)
                        walk(dx[k], dy[k])
                        path.removeLast()
                    }
                case .array:
                    let ax = x as! [Any], ay = y as! [Any]
                    for i in 0..<max(ax.count, ay.count) {
                        if stop { return }
                        path.append(String(i))
                        walk(i < ax.count ? ax[i] : nil, i < ay.count ? ay[i] : nil)
                        path.removeLast()
                    }
                default:
                    if !sameLeaf(x, y, tx) { emit(.changed, x, y) }
                }
            }
        }
        walk(old, new)
        return cancelled ? nil : out
    }

    /// Compact JSON for display; `limit` truncates with an ellipsis. nil renders as "∅" (missing).
    static func text(_ v: Any?, limit: Int? = nil) -> String {
        guard let v else { return "∅" }
        var s: String
        switch v {
        case is NSNull: s = "null"
        case let str as String:
            s = (try? JSONSerialization.data(withJSONObject: [str])).flatMap { String(data: $0, encoding: .utf8) }
                .map { String($0.dropFirst().dropLast()) } ?? "\"\(str)\""
        case let n as NSNumber:
            s = CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : "\(n)"
        default:
            if JSONSerialization.isValidJSONObject(v),
               let d = try? JSONSerialization.data(withJSONObject: v, options: [.sortedKeys, .fragmentsAllowed]) {
                s = String(decoding: d, as: UTF8.self)
            } else { s = "\(v)" }
        }
        if let limit, s.count > limit { s = String(s.prefix(limit)) + "…" }
        return s
    }
}

/// Small bounded LRU; capacities here are tiny so list reordering is fine.
struct LRUCache<K: Hashable, V> {
    private var map: [K: V] = [:]
    private var order: [K] = []
    let capacity: Int

    init(capacity: Int) { self.capacity = capacity }

    mutating func get(_ k: K) -> V? {
        guard let v = map[k] else { return nil }
        if let i = order.firstIndex(of: k) { order.remove(at: i); order.append(k) }
        return v
    }

    mutating func set(_ k: K, _ v: V) {
        if map[k] != nil, let i = order.firstIndex(of: k) { order.remove(at: i) }
        map[k] = v
        order.append(k)
        while order.count > capacity { map[order.removeFirst()] = nil }
    }
}

/// One side of a diff: a past history entry or the live state.
enum DiffSource: Hashable {
    case live
    case history(UUID)
}

enum DiffInput: @unchecked Sendable {
    case parsed(Any?)
    case json(String)

    fileprivate func value() -> Any? {
        switch self {
        case let .parsed(v): return v
        case let .json(s):
            return s.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) }
        }
    }
}

/// Runs diffs off the main actor and caches results by (store, from, to) where live is keyed by its version.
@MainActor
final class StateDiffService {
    private struct Key: Hashable { let store: String, from: String, to: String }
    private var cache = LRUCache<Key, DiffResult>(capacity: 16)

    func diff(store: String, from: (key: String, input: DiffInput), to: (key: String, input: DiffInput)) async -> DiffResult? {
        let key = Key(store: store, from: from.key, to: to.key)
        if let hit = cache.get(key) { return hit }
        let (a, b) = (from.input, to.input)
        let task = Task.detached(priority: .userInitiated) { () -> DiffResult? in
            let x = a.value(), y = b.value()
            if Task.isCancelled { return nil }
            return StateDiff.diff(x, y)
        }
        let result = await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
        if let result { cache.set(key, result) }
        return result
    }
}
