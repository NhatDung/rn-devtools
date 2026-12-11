import SwiftUI

/// Settings shared by every node of the state tree.
struct StateTreeContext {
    var query = ""
    /// Paths (joined) that match the search or lead to a match; nil when not searching.
    var visible: Set<String>?
    var changed: Set<String> = []
    var writable = false
    var expandDepth = 1
    var onSet: (_ path: [String], _ valueJSON: String) -> Void = { _, _ in }
}

func joinPath(_ p: [String]) -> String { p.joined(separator: "\u{1F}") }
func dottedPath(_ p: [String]) -> String { p.joined(separator: ".") }

/// Paths whose key or value contains `query`, plus all their ancestors.
func matchingPaths(_ root: Any, query: String, limit: Int = 5000) -> Set<String> {
    var out = Set<String>()
    func walk(_ v: Any, _ path: [String]) -> Bool {
        var hit = false
        if let d = v as? [String: Any] {
            for (k, c) in d {
                if out.count > limit { break }
                let selfHit = k.localizedCaseInsensitiveContains(query)
                let childHit = walk(c, path + [k])
                if selfHit || childHit { out.insert(joinPath(path + [k])); hit = true }
            }
        } else if let a = v as? [Any] {
            for (i, c) in a.enumerated() {
                if out.count > limit { break }
                if walk(c, path + ["\(i)"]) { out.insert(joinPath(path + ["\(i)"])); hit = true }
            }
        } else if leafText(v).localizedCaseInsensitiveContains(query) {
            hit = true
        }
        return hit
    }
    if walk(root, []) { out.insert("") }
    return out
}

/// Leaf paths whose value differs between two snapshots, plus their ancestors.
func changedPaths(old: Any?, new: Any?, limit: Int = 2000) -> Set<String> {
    var out = Set<String>()
    func same(_ a: Any, _ b: Any) -> Bool { (a as AnyObject).isEqual(b) }
    func walk(_ a: Any?, _ b: Any?, _ path: [String]) {
        if out.count > limit { return }
        switch (a, b) {
        case let (x as [String: Any], y as [String: Any]):
            for k in Set(x.keys).union(y.keys) { walk(x[k], y[k], path + [k]) }
        case let (x as [Any], y as [Any]):
            for i in 0..<max(x.count, y.count) { walk(i < x.count ? x[i] : nil, i < y.count ? y[i] : nil, path + ["\(i)"]) }
        default:
            let equal: Bool
            if let a, let b { equal = same(a, b) } else { equal = a == nil && b == nil }
            if !equal {
                for n in 1...max(path.count, 1) where n <= path.count { out.insert(joinPath(Array(path.prefix(n)))) }
            }
        }
    }
    walk(old, new, [])
    return out
}

/// Changed paths (with ancestors) derived directly from patch ops; replaced/added containers also mark their descendants.
func patchChangedPaths(opsJSON: String, limit: Int = 2000) -> Set<String>? {
    guard let data = opsJSON.data(using: .utf8),
          let ops = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
    var out = Set<String>()
    func descend(_ v: Any, _ path: [String]) {
        if out.count > limit { return }
        if let d = v as? [String: Any] {
            for (k, c) in d { out.insert(joinPath(path + [k])); descend(c, path + [k]) }
        } else if let a = v as? [Any] {
            for (i, c) in a.enumerated() { out.insert(joinPath(path + ["\(i)"])); descend(c, path + ["\(i)"]) }
        }
    }
    for o in ops {
        guard let path = o["path"] as? String else { return nil }
        let parts = path.isEmpty ? [] : path.components(separatedBy: "/").dropFirst()
            .map { $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~") }
        // Removing or inserting an array element shifts its siblings; let the caller fall back to a full diff.
        if o["op"] as? String != "replace", let last = parts.last, Int(last) != nil { return nil }
        for n in 1...max(parts.count, 1) where n <= parts.count { out.insert(joinPath(Array(parts.prefix(n)))) }
        if let v = o["value"], o["op"] as? String != "remove" { descend(v, parts) }
        if out.count > limit { return nil }
    }
    return out.count > limit ? nil : out
}

func leafText(_ v: Any) -> String {
    switch v {
    case is NSNull: return "null"
    case let s as String: return s
    case let n as NSNumber:
        return CFGetTypeID(n) == CFBooleanGetTypeID() ? (n.boolValue ? "true" : "false") : "\(n)"
    default: return "\(v)"
    }
}

private func jsonText(_ v: Any) -> String {
    if v is [String: Any] || v is [Any] {
        if let d = try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys]),
           let s = String(data: d, encoding: .utf8) { return s }
    }
    if let s = v as? String, let d = try? JSONSerialization.data(withJSONObject: [s]),
       let arr = String(data: d, encoding: .utf8) { return String(arr.dropFirst().dropLast()) }
    return leafText(v)
}

private func copy(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}

/// Searchable, editable, change-highlighting tree for store state.
struct StateTreeView: View {
    let root: Any
    let context: StateTreeContext

    var body: some View {
        StateNodeView(key: nil, value: root, path: [], ctx: context)
    }
}

private struct StateNodeView: View {
    let key: String?
    let value: Any
    let path: [String]
    let ctx: StateTreeContext

    @State private var expanded: Bool
    @State private var shown = 100
    @State private var editing = false
    @State private var draft = ""

    init(key: String?, value: Any, path: [String], ctx: StateTreeContext) {
        self.key = key
        self.value = value
        self.path = path
        self.ctx = ctx
        let searching = ctx.visible != nil
        _expanded = State(initialValue: searching ? (ctx.visible?.contains(joinPath(path)) ?? false) : path.count < ctx.expandDepth)
    }

    private var isChanged: Bool { ctx.changed.contains(joinPath(path)) }

    private var count: Int? {
        if let d = value as? [String: Any] { return d.count }
        if let a = value as? [Any] { return a.count }
        return nil
    }

    private func children(limit: Int) -> [(String, Any)] {
        var items: [(String, Any)]
        if let d = value as? [String: Any] { items = d.sorted { $0.key < $1.key }.map { ($0.key, $0.value) } }
        else if let a = value as? [Any] { items = a.enumerated().map { ("\($0.offset)", $0.element) } }
        else { return [] }
        if let vis = ctx.visible { items = items.filter { vis.contains(joinPath(path + [$0.0])) } }
        return Array(items.prefix(limit))
    }

    var body: some View {
        if let count {
            container(count)
        } else {
            leaf
        }
    }

    private func container(_ count: Int) -> some View {
        let isArray = value is [Any]
        return VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Image(systemName: "chevron.right")
                    .font(.system(size: 8, weight: .bold))
                    .rotationEffect(.degrees(expanded ? 90 : 0))
                    .foregroundStyle(.secondary).frame(width: 10)
                keyLabel.textSelection(.enabled)
                Text(isArray ? "Array(\(count))" : "{\(count)}").foregroundStyle(.secondary).textSelection(.enabled)
                if !expanded { Text(preview).foregroundStyle(.tertiary).lineLimit(1).textSelection(.enabled) }
                if isChanged && !expanded { Circle().fill(.orange).frame(width: 6, height: 6) }
                Spacer(minLength: 0)
            }
            .font(.system(.caption, design: .monospaced))
            .padding(.vertical, 1)
            .background(isChanged ? Color.orange.opacity(0.10) : .clear, in: RoundedRectangle(cornerRadius: 3))
            .contentShape(Rectangle())
            .onTapGesture { withAnimation(.easeInOut(duration: 0.12)) { expanded.toggle() } }
            .contextMenu { menu }

            if expanded {
                let kids = children(limit: shown)
                let all = ctx.visible == nil ? count : children(limit: .max).count
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(kids, id: \.0) { k, v in
                        StateNodeView(key: k, value: v, path: path + [k], ctx: ctx)
                    }
                    if all > kids.count {
                        Button("Show \(min(200, all - kids.count)) more (\(all - kids.count) hidden)") { shown += 200 }
                            .buttonStyle(.link).font(.caption)
                    }
                }
                .padding(.leading, 14)
                .overlay(alignment: .leading) { Rectangle().fill(.quaternary).frame(width: 1).padding(.leading, 4) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    /// One-line summary shown when a node is collapsed.
    private var preview: String {
        if let d = value as? [String: Any] {
            let keys = d.keys.sorted().prefix(4).joined(separator: ", ")
            return "  " + keys + (d.count > 4 ? ", …" : "")
        }
        if let a = value as? [Any] {
            let items = a.prefix(3).map { v -> String in
                v is [String: Any] || v is [Any] ? "…" : leafText(v)
            }.joined(separator: ", ")
            return "  [" + items + (a.count > 3 ? ", …" : "") + "]"
        }
        return ""
    }

    @ViewBuilder
    private var leaf: some View {
        HStack(alignment: .firstTextBaseline, spacing: 4) {
            Spacer().frame(width: 14)
            keyLabel.textSelection(.enabled)
            if editing {
                TextField("JSON value", text: $draft)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.caption, design: .monospaced))
                    .onSubmit(commit)
                    .onExitCommand { editing = false }
                Button("Save", action: commit).controlSize(.small)
                Button("Cancel") { editing = false }.controlSize(.small)
            } else {
                valueText.lineLimit(3).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            if isChanged { Circle().fill(.orange).frame(width: 6, height: 6) }
        }
        .font(.system(.caption, design: .monospaced))
        .padding(.vertical, 1)
        .background(isChanged ? Color.orange.opacity(0.22) : .clear, in: RoundedRectangle(cornerRadius: 3))
        .animation(.easeOut(duration: 0.4), value: isChanged)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { if ctx.writable { beginEdit() } }
        .contextMenu { menu }
        .help(ctx.writable ? "Double-click to edit" : "Read-only store")
    }

    @ViewBuilder
    private var menu: some View {
        if let k = path.last { Button("Copy key") { copy(k) } }
        Button("Copy path") { copy(dottedPath(path)) }
        Button("Copy value") { copy(jsonText(value)) }
        if count == nil && ctx.writable { Button("Edit value") { beginEdit() } }
    }

    private var keyLabel: Text {
        guard let key else { return Text("root ").foregroundColor(.secondary) }
        return Text(key).foregroundColor(Color(nsColor: .systemPurple)) + Text(": ").foregroundColor(.secondary)
    }

    private var valueText: Text {
        let base: Text
        switch value {
        case is NSNull: base = Text("null").foregroundColor(.secondary)
        case let s as String: base = Text("\"\(s)\"").foregroundColor(Color(nsColor: .systemRed))
        case let n as NSNumber:
            base = CFGetTypeID(n) == CFBooleanGetTypeID()
                ? Text(n.boolValue ? "true" : "false").foregroundColor(Color(nsColor: .systemOrange))
                : Text("\(n)").foregroundColor(Color(nsColor: .systemBlue))
        default: base = Text("\(String(describing: value))")
        }
        return base
    }

    private func beginEdit() {
        draft = jsonText(value)
        editing = true
    }

    private func commit() {
        // Valid JSON is sent as-is; anything else is treated as a plain string.
        let trimmed = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        let isJSON = trimmed.data(using: .utf8).flatMap { try? JSONSerialization.jsonObject(with: $0, options: .fragmentsAllowed) } != nil
        let json = isJSON ? trimmed : jsonText(trimmed)
        editing = false
        ctx.onSet(path, json)
    }
}

enum PatchError: Error { case invalid(String) }

/// Applies JSON-Patch-like ops (add/remove/replace, RFC 6901 paths) to a parsed JSON value.
/// Containers along each path are copied (copy-on-write), so earlier snapshots stay intact.
func applyPatch(_ root: Any?, opsJSON: String) throws -> Any? {
    guard let data = opsJSON.data(using: .utf8),
          let ops = try JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { throw PatchError.invalid("ops") }
    var doc = root
    for o in ops {
        guard let op = o["op"] as? String, let path = o["path"] as? String else { throw PatchError.invalid("op") }
        if path.isEmpty {
            guard op != "remove", let v = o["value"] else { throw PatchError.invalid("root") }
            doc = v
            continue
        }
        guard path.hasPrefix("/"), let d = doc else { throw PatchError.invalid("path \(path)") }
        let parts = path.components(separatedBy: "/").dropFirst()
            .map { $0.replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~") }
        doc = try patchNode(d, parts[...], op, o["value"])
    }
    return doc
}

private func patchNode(_ node: Any, _ parts: ArraySlice<String>, _ op: String, _ value: Any?) throws -> Any {
    guard let key = parts.first else { throw PatchError.invalid("empty path") }
    let last = parts.count == 1
    if var d = node as? [String: Any] {
        if !last {
            guard let child = d[key] else { throw PatchError.invalid("missing \(key)") }
            d[key] = try patchNode(child, parts.dropFirst(), op, value)
            return d
        }
        switch op {
        case "add":
            guard d[key] == nil, let v = value else { throw PatchError.invalid("add \(key)") }
            d[key] = v
        case "replace":
            guard d[key] != nil, let v = value else { throw PatchError.invalid("replace \(key)") }
            d[key] = v
        case "remove":
            guard d.removeValue(forKey: key) != nil else { throw PatchError.invalid("remove \(key)") }
        default: throw PatchError.invalid("op \(op)")
        }
        return d
    }
    if var a = node as? [Any] {
        guard let i = Int(key), i >= 0, i < a.count else { throw PatchError.invalid("index \(key)") }
        if last {
            guard op == "replace", let v = value else { throw PatchError.invalid("array op") }
            a[i] = v
        } else {
            a[i] = try patchNode(a[i], parts.dropFirst(), op, value)
        }
        return a
    }
    throw PatchError.invalid("not a container")
}
