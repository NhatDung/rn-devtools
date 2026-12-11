import SwiftUI

struct ComponentNode: Identifiable, Hashable {
    let id: Int
    let parent: Int
    let name: String
    let key: String?
    let isHost: Bool
    let depth: Int
    let renders: Int
}

/// React component tree pulled on demand from the in-app `react-tree` store, with props/state/hooks of the selected node.
struct ComponentsView: View {
    static let storeID = "react-tree"
    @Environment(DevtoolsModel.self) private var model

    @State private var nodes: [ComponentNode] = []
    @State private var byID: [Int: ComponentNode] = [:]
    @State private var children: [Int: [Int]] = [:]
    @State private var roots: [Int] = []
    @State private var expanded: Set<Int> = []
    @State private var rows: [ComponentNode] = []
    @State private var search = ""
    @State private var applied = ""
    @State private var selectedID: Int?
    @State private var selected: [String: Any]?
    @State private var truncated = false
    @State private var includeHost = false
    @State private var autoRefresh = true
    @State private var loading = false
    @State private var reloadPending = false
    @State private var loaded = false
    @State private var loadTask: Task<Void, Never>?
    @State private var lastLoad = Date.distantPast

    private var ping: (version: Int, selectedRev: Int) {
        let d = model.parsedState(Self.storeID) as? [String: Any]
        return ((d?["version"] as? NSNumber)?.intValue ?? 0, (d?["selectedRev"] as? NSNumber)?.intValue ?? 0)
    }

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider()
            HSplitView {
                treeList.frame(minWidth: 280)
                details.frame(minWidth: 280)
            }
        }
        .overlay { if !model.connected { ContentUnavailableView("Not connected", systemImage: "bolt.slash") } }
        .task(id: model.connected) { if model.connected { await load() } }
        .task(id: search) {
            try? await Task.sleep(for: .milliseconds(300))
            if !Task.isCancelled { applied = search }
        }
        .onChange(of: applied) { rebuildRows() }
        .onChange(of: ping.version) { if autoRefresh { scheduleLoad() } }
        .onChange(of: ping.selectedRev) { if autoRefresh, selectedID != nil { scheduleLoad() } }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            TextField("Search components", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
            Button("Refresh", systemImage: "arrow.clockwise") { Task { await load() } }
            Toggle("Auto", isOn: $autoRefresh).toggleStyle(.checkbox)
            Toggle("Host views", isOn: $includeHost).toggleStyle(.checkbox)
                .onChange(of: includeHost) {
                    Task {
                        await model.dispatch(store: Self.storeID, actionJSON: #"{"type":"config","includeHost":\#(includeHost)}"#)
                        await load()
                    }
                }
            Button("Expand all") { expanded = Set(children.keys); rebuildRows() }
            Button("Collapse all") { expanded = []; rebuildRows() }
            Spacer()
            Text("\(nodes.count) components\(truncated ? " (truncated)" : "")").font(.caption).foregroundStyle(.secondary)
        }
        .buttonStyle(.link)
        .padding(8)
    }

    private var treeList: some View {
        ScrollView([.vertical, .horizontal]) {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(rows) { n in row(n) }
            }
            .padding(.vertical, 4)
        }
        .overlay {
            if rows.isEmpty && loaded {
                ContentUnavailableView(applied.isEmpty ? "No components" : "No matches", systemImage: "square.3.layers.3d")
            }
        }
    }

    private func row(_ n: ComponentNode) -> some View {
        let hasKids = !(children[n.id]?.isEmpty ?? true)
        let open = expanded.contains(n.id)
        let isMatch = !applied.isEmpty && n.name.localizedCaseInsensitiveContains(applied)
        return HStack(spacing: 4) {
            Image(systemName: hasKids ? (open ? "chevron.down" : "chevron.right") : "circle.fill")
                .font(.system(size: hasKids ? 9 : 3)).frame(width: 12).foregroundStyle(.secondary)
                .contentShape(Rectangle())
                .onTapGesture { toggle(n.id) }
            Text(n.isHost ? "<\(n.name)>" : n.name)
                .font(.system(.callout, design: .monospaced, weight: isMatch ? .bold : .regular))
                .foregroundStyle(n.isHost ? .secondary : .primary)
            if let k = n.key { Text("key=\(k)").font(.caption2).foregroundStyle(.secondary) }
            if n.renders > 0 {
                Text("×\(n.renders)").font(.caption2.monospacedDigit())
                    .foregroundStyle(n.renders > 50 ? .red : n.renders > 10 ? .orange : .secondary)
            }
        }
        .padding(.leading, CGFloat(min(n.depth, 40)) * 14 + 6).padding(.vertical, 2).padding(.trailing, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(selectedID == n.id ? Color.accentColor.opacity(0.25) : .clear)
        .contentShape(Rectangle())
        .onTapGesture { select(n.id) }
    }

    @ViewBuilder private var details: some View {
        if let s = selected, selectedID != nil {
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    if s["missing"] as? Bool == true {
                        Text("This component is no longer mounted.").foregroundStyle(.secondary)
                    } else {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(s["name"] as? String ?? "?").font(.title3.bold())
                            Text("\((s["renders"] as? NSNumber)?.intValue ?? 0) renders since reset").font(.caption).foregroundStyle(.secondary)
                            if let src = s["source"] as? [String: Any], let f = src["file"] as? String {
                                let line = (src["line"] as? NSNumber).map { ":\($0)" } ?? ""
                                Text("\(f)\(line)").font(.caption.monospaced()).textSelection(.enabled)
                            }
                        }
                        section("Props", s["props"])
                        if let st = s["state"], !(st is NSNull) { section("State", st) }
                        if let h = s["hooks"] as? [Any], !h.isEmpty { section("Hooks", h) }
                        if let c = s["context"] as? [Any], !c.isEmpty { section("Context", c) }
                    }
                }
                .padding().frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(selectedID)
        } else {
            ContentUnavailableView("Select a component", systemImage: "cursorarrow.click")
        }
    }

    private func section(_ title: String, _ value: Any?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            if let v = value, !(v is NSNull) { JSONTreeView(root: v, startExpanded: true) } else { Text("–").foregroundStyle(.secondary) }
        }
    }

    private func toggle(_ id: Int) {
        if expanded.contains(id) { expanded.remove(id) } else { expanded.insert(id) }
        rebuildRows()
    }

    private func select(_ id: Int) {
        selectedID = id
        selected = nil
        Task {
            await model.dispatch(store: Self.storeID, actionJSON: #"{"type":"select","id":\#(id)}"#)
            await load()
        }
    }

    /// At most one load per ~1.5 s; commit pings arrive faster than that in busy apps.
    private func scheduleLoad() {
        guard loadTask == nil else { return }
        let wait = max(0, 1.5 - Date().timeIntervalSince(lastLoad))
        loadTask = Task {
            try? await Task.sleep(for: .seconds(wait))
            if !Task.isCancelled { await load() }
            loadTask = nil
        }
    }

    private func load() async {
        guard model.connected else { return }
        if loading { reloadPending = true; return }
        loading = true
        defer {
            loading = false
            lastLoad = Date()
            if reloadPending { reloadPending = false; Task { await load() } }
        }
        guard let s = await model.pullReactTree(), let raw = s["nodes"] as? [[String: Any]] else { return }
        let parsed = raw.compactMap { d -> ComponentNode? in
            guard let id = (d["id"] as? NSNumber)?.intValue else { return nil }
            return ComponentNode(id: id, parent: (d["parent"] as? NSNumber)?.intValue ?? -1, name: d["name"] as? String ?? "?",
                                 key: (d["key"] as? String), isHost: d["kind"] as? String == "host",
                                 depth: (d["depth"] as? NSNumber)?.intValue ?? 0, renders: (d["renders"] as? NSNumber)?.intValue ?? 0)
        }
        var kids: [Int: [Int]] = [:]
        var rootIDs: [Int] = []
        var index: [Int: ComponentNode] = [:]
        index.reserveCapacity(parsed.count)
        for n in parsed {
            index[n.id] = n
            if n.parent < 0 { rootIDs.append(n.id) } else { kids[n.parent, default: []].append(n.id) }
        }
        let first = !loaded
        nodes = parsed; byID = index; children = kids; roots = rootIDs
        truncated = s["truncated"] as? Bool ?? false
        if first { expanded = Set(parsed.filter { $0.depth < 4 }.map(\.id)) }
        loaded = true
        selected = s["selected"] as? [String: Any]
        rebuildRows()
    }

    private func rebuildRows() {
        let q = applied.lowercased()
        var show: Set<Int>?
        if !q.isEmpty {
            var s = Set<Int>()
            for n in nodes where n.name.lowercased().contains(q) {
                var cur = n.id
                while !s.contains(cur) {
                    s.insert(cur)
                    guard let p = byID[cur]?.parent, p >= 0 else { break }
                    cur = p
                }
            }
            show = s
        }
        var out: [ComponentNode] = []
        out.reserveCapacity(show?.count ?? nodes.count)
        var stack = roots.reversed().map { $0 }
        while let id = stack.popLast() {
            guard let n = byID[id], show?.contains(id) ?? true else { continue }
            out.append(n)
            if show != nil || expanded.contains(id), let k = children[id] { stack.append(contentsOf: k.reversed()) }
        }
        rows = out
    }
}
