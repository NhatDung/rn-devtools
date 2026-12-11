import SwiftUI

/// Parses `text` as JSON; returns nil when it isn't an object or array.
func parseJSONContainer(_ text: String) -> Any? {
    // Cheap pre-check so plain log lines never hit the parser.
    guard let first = text.utf8.first(where: { $0 != 32 && $0 != 10 && $0 != 9 && $0 != 13 }),
          first == UInt8(ascii: "{") || first == UInt8(ascii: "[") else { return nil }
    let key = text as NSString
    if let hit = jsonCache.object(forKey: key) { return hit.value }
    let parsed = text.data(using: .utf8)
        .flatMap { try? JSONSerialization.jsonObject(with: $0) }
        .flatMap { $0 is [String: Any] || $0 is [Any] ? $0 : nil }
    jsonCache.setObject(JSONBox(parsed), forKey: key, cost: text.utf8.count)
    return parsed
}

private final class JSONBox { let value: Any?; init(_ v: Any?) { value = v } }
private let jsonCache: NSCache<NSString, JSONBox> = {
    let c = NSCache<NSString, JSONBox>()
    c.totalCostLimit = 32 * 1024 * 1024
    return c
}()

/// Whole value as one selectable block, so any range of text can be dragged and copied.
struct SelectableJSONText: View {
    let root: Any
    private static let limit = 300_000

    var body: some View {
        let full = Self.render(root)
        let truncated = full.count > Self.limit
        VStack(alignment: .leading, spacing: 4) {
            Text(truncated ? String(full.prefix(Self.limit)) : full)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
            if truncated {
                Text("Showing the first \(Self.limit / 1000)k of \(full.count / 1000)k characters. Use Copy all for the full text.")
                    .font(.caption2).foregroundStyle(.orange)
            }
        }
    }

    static func render(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return "\(v)" }
        return s
    }
}

/// Expandable, syntax-colored JSON viewer.
struct JSONTreeView: View {
    let root: Any
    var startExpanded = false
    @State private var expandDepth: Int
    init(root: Any, startExpanded: Bool = false) {
        self.root = root
        self.startExpanded = startExpanded
        _expandDepth = State(initialValue: startExpanded ? 2 : 1)
    }
    @State private var generation = 0
    @State private var selectMode = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Button("Expand all") { expandDepth = .max; generation += 1 }
                Button("Collapse all") { expandDepth = 0; generation += 1 }
                Toggle("Select text", isOn: $selectMode).toggleStyle(.checkbox)
                Button("Copy all") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(SelectableJSONText.render(root), forType: .string)
                }
            }
            .buttonStyle(.link).font(.caption)
            if selectMode {
                SelectableJSONText(root: root)
            } else {
                JSONNodeView(key: nil, value: root, depth: 0, expandDepth: expandDepth)
                    .id(generation)
            }
        }
    }
}

private struct JSONNodeView: View {
    let key: String?
    let value: Any
    let depth: Int
    let expandDepth: Int
    @State private var expanded: Bool
    @State private var shown = 100

    init(key: String?, value: Any, depth: Int, expandDepth: Int) {
        self.key = key
        self.value = value
        self.depth = depth
        self.expandDepth = expandDepth
        _expanded = State(initialValue: depth < expandDepth)
    }

    /// Number of children (nil for leaves); cheap, so collapsed nodes never materialize their children.
    private var childCount: Int? {
        if let d = value as? [String: Any] { return d.count }
        if let a = value as? [Any] { return a.count }
        return nil
    }

    private func makeChildren(limit: Int) -> [(String, Any)] {
        if let d = value as? [String: Any] { return d.sorted { $0.key < $1.key }.prefix(limit).map { ($0.key, $0.value) } }
        if let a = value as? [Any] { return a.prefix(limit).enumerated().map { ("\($0.offset)", $0.element) } }
        return []
    }

    var body: some View {
        if let count = childCount {
            let isArray = value is [Any]
            VStack(alignment: .leading, spacing: 2) {
                HStack(alignment: .firstTextBaseline, spacing: 4) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 8, weight: .bold))
                        .rotationEffect(.degrees(expanded ? 90 : 0))
                        .foregroundStyle(.secondary)
                        .frame(width: 10)
                    (keyText + Text(isArray ? "Array(\(count))" : "{\(count)}").foregroundColor(.secondary)
                        + Text(expanded ? "" : (isArray ? "  […]" : "  {…}")).foregroundColor(.secondary))
                        .lineLimit(1)
                        .textSelection(.enabled)
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
                .onTapGesture { withAnimation(.easeInOut(duration: 0.12)) { expanded.toggle() } }
                .contextMenu { copyMenu }
                if expanded {
                    let kids = makeChildren(limit: shown)
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(kids, id: \.0) { k, v in
                            JSONNodeView(key: k, value: v, depth: depth + 1, expandDepth: expandDepth)
                        }
                        if count > kids.count {
                            Button("Show \(min(200, count - kids.count)) more (\(count - kids.count) hidden)") { shown += 200 }
                                .buttonStyle(.link)
                        }
                    }
                    .padding(.leading, 14)
                    .overlay(alignment: .leading) {
                        Rectangle().fill(.quaternary).frame(width: 1).padding(.leading, 4)
                    }
                }
            }
            .font(.system(.caption, design: .monospaced))
            .frame(maxWidth: .infinity, alignment: .leading)
        } else {
            (keyText + leaf)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .padding(.leading, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contextMenu { copyMenu }
        }
    }

    @ViewBuilder
    private var copyMenu: some View {
        if let key { Button("Copy key") { Self.copy(key) } }
        Button("Copy value") { Self.copy(SelectableJSONText.render(value)) }
    }

    private static func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    private var keyText: Text {
        guard let key else { return Text("") }
        return Text(key).foregroundColor(Color(nsColor: .systemPurple)) + Text(": ").foregroundColor(.secondary)
    }

    private var leaf: Text {
        switch value {
        case is NSNull:
            return Text("null").foregroundColor(.secondary)
        case let s as String:
            return Text("\"\(s)\"").foregroundColor(Color(nsColor: .systemRed))
        case let n as NSNumber:
            if CFGetTypeID(n) == CFBooleanGetTypeID() {
                return Text(n.boolValue ? "true" : "false").foregroundColor(Color(nsColor: .systemOrange))
            }
            return Text("\(n)").foregroundColor(Color(nsColor: .systemBlue))
        default:
            return Text("\(String(describing: value))")
        }
    }
}

/// Shows JSON as a tree, falling back to selectable monospaced text.
struct JSONOrText: View {
    let text: String

    var body: some View {
        if let root = parseJSONContainer(text) {
            JSONTreeView(root: root)
        } else {
            Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Renders a header JSON object as a tree (leaf strings stay selectable).
struct HeadersTree: View {
    let json: String

    var body: some View {
        if let root = parseJSONContainer(json), let d = root as? [String: Any], !d.isEmpty {
            JSONTreeView(root: root, startExpanded: true)
        } else {
            Text("(none)").font(.caption).foregroundStyle(.secondary)
        }
    }
}
