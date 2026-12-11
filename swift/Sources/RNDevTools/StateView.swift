import SwiftUI

struct StateView: View {
    @Environment(DevtoolsModel.self) private var model
    @State private var selected: String?
    @State private var draft = ""
    @State private var dirty = false
    @State private var showTree = true
    @State private var selectText = false
    @State private var search = ""
    @State private var storeFilter = ""
    @State private var expandDepth = 1
    @State private var treeGeneration = 0
    @State private var path = ""
    @State private var pathValue = ""
    @State private var action = ""
    @State private var showActions = false
    @State private var previous: Any?
    @State private var changed: Set<String> = []
    @State private var changeToken = 0
    @State private var lastChange: (count: Int, date: Date)?
    @State private var viewingID: UUID?
    @State private var compareTo: UUID?
    @State private var confirmRestore = false
    @State private var loadCandidate: StateHistoryItem?

    private func viewed(_ store: String) -> StateHistoryItem? {
        viewingID.flatMap { id in model.history.first { $0.id == id && $0.store == store } }
    }

    private var stores: [StoreInfo] {
        storeFilter.isEmpty ? model.stores : model.stores.filter { $0.id.localizedCaseInsensitiveContains(storeFilter) }
    }

    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width >= 700
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                storeList(wide: wide)
                Divider()
                if let id = selected, let store = model.stores.first(where: { $0.id == id }) {
                    editor(store)
                } else {
                    Text("Select a store").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .onChange(of: selected) { _, id in
            dirty = false
            changed = []
            lastChange = nil
            viewingID = nil
            compareTo = nil
            confirmRestore = false
            loadCandidate = nil
            previous = id.flatMap { model.parsedState($0) }
            draft = showTree ? "" : (id.flatMap { model.stateByStore[$0] }.map(pretty) ?? "")
        }
        .onChange(of: showTree) { _, tree in
            if !tree, !dirty, let id = selected { draft = model.stateByStore[id].map(pretty) ?? "" }
        }
        .onChange(of: model.stateByStore) { _, all in
            guard let id = selected, let s = all[id] else { return }
            if !showTree && !dirty { draft = pretty(s) }
            trackChanges(id)
        }
        .onAppear { if selected == nil, model.stores.count == 1 { selected = model.stores.first?.id } }
    }

    // MARK: Store list

    private func storeList(wide: Bool) -> some View {
        VStack(spacing: 0) {
            if model.stores.count > 4 {
                TextField("Filter stores", text: $storeFilter).textFieldStyle(.roundedBorder).padding(6)
            }
            List(stores, selection: $selected) { s in
                HStack(spacing: 6) {
                    Image(systemName: icon(s.library)).foregroundStyle(.secondary).frame(width: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(s.id).font(.system(.body).weight(.semibold))
                        Text(s.library).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                    if !s.writable { Image(systemName: "lock.fill").font(.caption2).foregroundStyle(.tertiary).help("Read-only") }
                }
                .tag(s.id)
            }
            .overlay {
                if model.stores.isEmpty {
                    Text("No stores registered.\nCall registerStore() in your app.")
                        .multilineTextAlignment(.center).foregroundStyle(.secondary).padding()
                }
            }
        }
        .frame(minWidth: wide ? 170 : nil, maxWidth: wide ? 230 : .infinity, maxHeight: wide ? .infinity : 150)
    }

    private func icon(_ library: String) -> String {
        switch library {
        case "react-navigation": return "point.topleft.down.to.point.bottomright.curvepath"
        case "react-query": return "arrow.triangle.2.circlepath"
        case "redux": return "square.stack.3d.up"
        default: return "cylinder.split.1x2"
        }
    }

    // MARK: Editor

    private func editor(_ store: StoreInfo) -> some View {
        VSplitView {
            VStack(alignment: .leading, spacing: 8) {
                header(store)
                if let item = viewed(store.id), showTree {
                    pastBanner(store, item)
                    treeSection(store, past: item)
                    StateDiffPanel(store: store.id, item: item, items: model.history(for: store.id), compareTo: $compareTo)
                        .frame(minHeight: 120, maxHeight: 260)
                } else if showTree { treeSection(store, past: nil) } else { jsonEditor(store) }
                if let err = model.lastError { Text(err).foregroundStyle(.red).font(.caption) }
                actions(store)
            }
            .padding(10)
            .frame(minHeight: 280)

            historyList(store)
                .frame(minHeight: 110)
        }
    }

    private func header(_ store: StoreInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(store.id).font(.title3.bold())
                pill(store.library, .secondary)
                pill(store.writable ? "editable" : "read-only", store.writable ? .green : .orange)
                Spacer()
                Picker("", selection: $showTree) {
                    Text("Tree").tag(true)
                    Text("JSON").tag(false)
                }
                .pickerStyle(.segmented).labelsHidden().frame(width: 130)
            }
            if showTree {
                HStack(spacing: 8) {
                    HStack(spacing: 4) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        TextField("Search keys and values", text: $search).textFieldStyle(.plain)
                        if !search.isEmpty {
                            Button { search = "" } label: { Image(systemName: "xmark.circle.fill") }
                                .buttonStyle(.borderless).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                    Button("Expand all", systemImage: "arrow.down.right.and.arrow.up.left") { expandDepth = .max; treeGeneration += 1 }
                    Button("Collapse", systemImage: "arrow.up.left.and.arrow.down.right") { expandDepth = 1; treeGeneration += 1 }
                    Toggle("Select text", isOn: $selectText).toggleStyle(.checkbox)
                }
                .controlSize(.small)
                if let lastChange, !changed.isEmpty {
                    Label("\(lastChange.count) value\(lastChange.count == 1 ? "" : "s") changed · \(lastChange.date.formatted(date: .omitted, time: .standard))",
                          systemImage: "circle.fill")
                        .font(.caption).foregroundStyle(.orange)
                }
            }
        }
    }

    private func pastBanner(_ store: StoreInfo, _ item: StateHistoryItem) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "clock.arrow.circlepath")
            Text("Viewing state from \(item.date.formatted(date: .omitted, time: .standard)) (\(item.action.map { String($0.prefix(60)) } ?? "state update"))")
                .lineLimit(1)
            Spacer()
            if store.writable {
                Button("Restore this state") { confirmRestore = true }
            }
            Button("Back to live") { viewingID = nil; compareTo = nil }.buttonStyle(.borderedProminent)
        }
        .font(.caption).controlSize(.small)
        .padding(.horizontal, 8).padding(.vertical, 5)
        .background(.orange.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
        .confirmationDialog("Replace the live state of “\(store.id)” with this snapshot?", isPresented: $confirmRestore, titleVisibility: .visible) {
            Button("Restore", role: .destructive) {
                let json = item.stateJSON
                viewingID = nil
                compareTo = nil
                Task { await model.replaceState(store: store.id, json: json) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This overwrites the running app's current state.")
        }
    }

    private func treeSection(_ store: StoreInfo, past: StateHistoryItem?) -> some View {
        let root = past.map { model.parsedHistory($0) } ?? model.parsedState(store.id)
        var ctx = StateTreeContext()
        ctx.writable = store.writable && past == nil
        ctx.changed = past == nil ? changed : []
        ctx.expandDepth = expandDepth
        ctx.query = search
        if !search.isEmpty, let root { ctx.visible = matchingPaths(root, query: search) }
        if past == nil { ctx.onSet = { p, json in Task { await model.setPath(store: store.id, parts: p, valueJSON: json) } } }
        return ScrollView {
            Group {
                if let root, root is [String: Any] || root is [Any] {
                    if let vis = ctx.visible, vis.isEmpty {
                        Text("No matches for “\(search)”").foregroundStyle(.secondary).padding(.top, 20)
                    } else if selectText {
                        SelectableJSONText(root: root)
                    } else {
                        StateTreeView(root: root, context: ctx)
                            .id("\(store.id)-\(treeGeneration)-\(search)-\(past?.id.uuidString ?? "live")")
                    }
                } else if let raw = past?.stateJSON ?? model.stateByStore[store.id] {
                    Text(raw).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                } else {
                    Text("Waiting for state…").foregroundStyle(.secondary)
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(.quaternary.opacity(0.25), in: RoundedRectangle(cornerRadius: 8))
    }

    private func jsonEditor(_ store: StoreInfo) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            TextEditor(text: Binding(get: { draft }, set: { draft = $0; dirty = true }))
                .font(.system(.body, design: .monospaced))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
            HStack {
                Button("Apply (replace state)") {
                    Task { await model.replaceState(store: store.id, json: draft); dirty = false }
                }
                .disabled(!store.writable)
                .buttonStyle(.borderedProminent)
                Button("Reload") {
                    dirty = false
                    if let s = model.stateByStore[store.id] { draft = pretty(s) }
                }
                if dirty { Text("unsaved edits — live updates paused").font(.caption).foregroundStyle(.orange) }
            }
        }
    }

    private func actions(_ store: StoreInfo) -> some View {
        DisclosureGroup("Actions", isExpanded: $showActions) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    TextField("path.to.key", text: $path).frame(minWidth: 100, maxWidth: 200)
                    TextField("JSON value", text: $pathValue)
                    Button("Set path") { Task { await model.setPath(store: store.id, path: path, valueJSON: pathValue) } }
                        .disabled(!store.writable || path.isEmpty)
                }
                HStack {
                    TextField(#"{"type":"counter/increment"}"#, text: $action)
                    Button("Dispatch") { Task { await model.dispatch(store: store.id, actionJSON: action) } }
                        .disabled(action.isEmpty)
                }
            }
            .textFieldStyle(.roundedBorder)
            .padding(.top, 4)
        }
        .font(.subheadline)
    }

    private func loadIntoEditor(_ h: StateHistoryItem) {
        dirty = true
        draft = pretty(h.stateJSON)
        showTree = false
        viewingID = nil
    }

    private func historyList(_ store: StoreInfo) -> some View {
        let items = model.history(for: store.id)
        return VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("History").font(.caption.bold())
                Text("\(items.count)").font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Text("click to view read-only and diff · right-click for more").font(.caption2).foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            Divider()
            List(Array(items.enumerated()), id: \.element.id) { i, h in
                HStack(spacing: 8) {
                    Text(h.date, style: .time).font(.caption).foregroundStyle(.secondary).frame(width: 70, alignment: .leading)
                    Text(h.action ?? "state update").font(.system(.caption, design: .monospaced)).lineLimit(2)
                    Spacer(minLength: 0)
                    HistoryChangeBadge(store: store.id, item: h, older: i + 1 < items.count ? items[i + 1] : nil)
                }
                .padding(.vertical, 1)
                .background(viewingID == h.id ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 4))
                .contentShape(Rectangle())
                .onTapGesture { viewingID = h.id; compareTo = nil; showTree = true }
                .contextMenu {
                    Button("Load into JSON editor") {
                        if dirty { loadCandidate = h } else { loadIntoEditor(h) }
                    }
                }
            }
            .overlay { if items.isEmpty { Text("No updates yet").font(.caption).foregroundStyle(.secondary) } }
        }
        .confirmationDialog("Discard unsaved edits in the JSON editor?", isPresented: Binding(get: { loadCandidate != nil }, set: { if !$0 { loadCandidate = nil } }), titleVisibility: .visible) {
            Button("Discard and load", role: .destructive) { if let h = loadCandidate { loadIntoEditor(h) }; loadCandidate = nil }
            Button("Cancel", role: .cancel) { loadCandidate = nil }
        }
    }

    // MARK: Helpers

    private func pill(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .semibold))
            .padding(.horizontal, 7).padding(.vertical, 2)
            .foregroundStyle(color).background(color.opacity(0.15), in: Capsule())
    }

    /// Highlights what changed since the previous snapshot, then fades the highlight.
    private func trackChanges(_ id: String) {
        let new = model.parsedState(id)
        let diff = model.takeChangedPaths(id) ?? changedPaths(old: previous, new: new)
        previous = new
        guard !diff.isEmpty else { return }
        changed = diff
        // Ancestors are in the set for highlighting; count only the leaf paths that actually changed.
        let leaves = diff.count > 500 ? diff.count : diff.filter { p in !diff.contains { $0 != p && $0.hasPrefix(p + "\u{1F}") } }.count
        lastChange = (leaves, Date())
        changeToken += 1
        let token = changeToken
        Task {
            try? await Task.sleep(for: .seconds(3))
            if token == changeToken { changed = [] }
        }
    }
}
