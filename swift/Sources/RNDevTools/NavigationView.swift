import SwiftUI

/// A route in a React Navigation state tree, flattened for display.
struct NavRoute: Identifiable {
    let id: String
    let name: String
    let params: Any?
    let active: Bool
    let path: [String]
    let navigatorType: String?
    let children: [NavRoute]
    let childIndex: Int?
    let siblings: [String]
}

enum NavParser {
    static func parse(_ json: String) -> [NavRoute]? {
        guard let d = json.data(using: .utf8),
              let o = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return routes(in: o, parentPath: [], parentActive: true)
    }

    private static func routes(in state: [String: Any], parentPath: [String], parentActive: Bool) -> [NavRoute] {
        let list = state["routes"] as? [[String: Any]] ?? []
        let index = state["index"] as? Int ?? max(list.count - 1, 0)
        let type = state["type"] as? String
        let names = state["routeNames"] as? [String] ?? list.compactMap { $0["name"] as? String }
        return list.enumerated().map { i, r in
            let name = r["name"] as? String ?? "?"
            let path = parentPath + [name]
            let active = parentActive && i == index
            let kids = (r["state"] as? [String: Any]).map { routes(in: $0, parentPath: path, parentActive: active) } ?? []
            let childIndex = (r["state"] as? [String: Any])?["index"] as? Int
            return NavRoute(id: (r["key"] as? String) ?? path.joined(separator: "/") + "#\(i)",
                            name: name, params: r["params"], active: active, path: path,
                            navigatorType: type, children: kids, childIndex: childIndex, siblings: names)
        }
    }

    /// Path of active routes from the root down to the focused screen.
    static func currentPath(_ routes: [NavRoute]) -> [NavRoute] {
        guard let r = routes.first(where: { $0.active }) else { return [] }
        return [r] + currentPath(r.children)
    }
}

struct NavigationView: View {
    @Environment(DevtoolsModel.self) private var model
    @Environment(SourceIndex.self) private var sources
    @State private var selectedID: String?
    @State private var screenName = ""
    @State private var screenParams = ""

    private let storeID = "navigation"

    private var routes: [NavRoute]? { model.stateByStore[storeID].flatMap(NavParser.parse) }

    var body: some View {
        if let routes {
            let current = NavParser.currentPath(routes)
            VStack(spacing: 0) {
                header(current)
                sourceRow(current)
                Divider()
                GeometryReader { geo in
                    let wide = geo.size.width >= 700
                    let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                    layout {
                        ScrollView {
                            VStack(alignment: .leading, spacing: 2) {
                                ForEach(routes) { RouteRow(route: $0, depth: 0, selectedID: $selectedID) }
                            }
                            .padding(8)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Divider()
                        detail(find(selectedID, in: routes) ?? current.last)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                Divider()
                footer
            }
        } else {
            VStack(spacing: 6) {
                Text("No navigation state yet").font(.headline)
                Text("Register your navigation container in the app:")
                    .foregroundStyle(.secondary)
                Text("registerStore(navigationAdapter(navigationRef))")
                    .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(_ current: [NavRoute]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Current screen").font(.caption).foregroundStyle(.secondary)
            Text(current.last?.name ?? "—").font(.title2.bold()).textSelection(.enabled)
            if !current.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 4) {
                        ForEach(Array(current.enumerated()), id: \.offset) { i, r in
                            if i > 0 { Image(systemName: "chevron.right").font(.system(size: 8)).foregroundStyle(.secondary) }
                            Text(r.name).font(.system(.caption, design: .monospaced))
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.quaternary, in: Capsule())
                        }
                    }
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func sourceRow(_ current: [NavRoute]) -> some View {
        let r = current.last
        let (found, exact) = resolved(current)
        HStack(spacing: 8) {
            Image(systemName: "doc.text").foregroundStyle(.secondary)
            if let s = found.first {
                VStack(alignment: .leading, spacing: 1) {
                    Text("\(sources.relative(s.file))").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    if found.count > 1 {
                        Text("+\(found.count - 1) other match(es) — ambiguous across markets")
                            .font(.caption2).foregroundStyle(.orange)
                    } else if !exact {
                        Text("matched by name only (navigator chain not found in source)")
                            .font(.caption2).foregroundStyle(.secondary)
                    } else {
                        Text("matched via navigator tree: \(current.map(\.name).joined(separator: " › "))")
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
                Menu("Open") {
                    Button("Open in VS Code") { open("vscode://file\(s.file):\(s.line)") }
                    Button("Reveal in Finder") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: s.file)]) }
                    Button("Copy path") { copy(s.file) }
                    if s.declaredIn != s.file {
                        Divider()
                        Button("Open declaration (\(URL(fileURLWithPath: s.declaredIn).lastPathComponent):\(s.declaredLine))") {
                            open("vscode://file\(s.declaredIn):\(s.declaredLine)")
                        }
                    }
                }
                .menuStyle(.borderlessButton).fixedSize()
            } else {
                Text(sources.root == nil ? "Choose the project folder to show the source file"
                     : sources.scanning ? "Scanning source…" : "Source file not found for this route")
                    .font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            Button(sources.root == nil ? "Choose project…" : "Change…") { chooseRoot() }.controlSize(.small)
            if sources.root != nil { Button("Rescan") { sources.rescan() }.controlSize(.small) }
        }
        .padding(.horizontal, 10).padding(.bottom, 8)
    }

    private func resolved(_ path: [NavRoute]) -> ([ScreenSource], Bool) {
        let r = sources.resolve(path: path.map { .init(name: $0.name, siblings: $0.siblings) })
        return (r.sources, r.exact)
    }

    private func chooseRoot() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.message = "Select the React Native project folder"
        if p.runModal() == .OK, let url = p.url { sources.setRoot(url) }
    }

    private func open(_ s: String) {
        let enc = s.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.union(CharacterSet(charactersIn: ":/"))) ?? s
        if let u = URL(string: enc) { NSWorkspace.shared.open(u) }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    @ViewBuilder
    private func detail(_ r: NavRoute?) -> some View {
        if let r {
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    Text(r.name).font(.headline)
                    Text(r.path.joined(separator: " › ")).font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
                    if let s = resolved(routePath(r)).0.first {
                        Text(sources.relative(s.file)).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    }
                    Text("Key: \(r.id)").font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Text("Params").font(.subheadline.bold())
                    if let p = r.params, JSONSerialization.isValidJSONObject(p),
                       let d = try? JSONSerialization.data(withJSONObject: p),
                       let s = String(data: d, encoding: .utf8) {
                        JSONOrText(text: s)
                    } else {
                        Text("(none)").font(.caption).foregroundStyle(.secondary)
                    }
                }
                .padding()
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        } else {
            Text("Select a route").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            ViewThatFits(in: .horizontal) {
                navigateRow
                VStack(alignment: .leading) { navigateRow }
            }
            if let err = model.lastError { Text(err).foregroundStyle(.red).font(.caption) }
            let entries = model.history.filter { $0.store == storeID }
            if !entries.isEmpty {
                Text("History").font(.caption.bold())
                List(entries) { h in
                    HStack {
                        Text(h.date, style: .time).foregroundStyle(.secondary)
                        Text(NavParser.parse(h.stateJSON).map { NavParser.currentPath($0).map(\.name).joined(separator: " › ") } ?? "")
                            .lineLimit(1)
                    }
                    .font(.system(.caption, design: .monospaced))
                }
                .frame(height: 110)
            }
        }
        .padding(8)
    }

    private var navigateRow: some View {
        HStack {
            TextField("Screen name", text: $screenName).frame(minWidth: 120, maxWidth: 200)
            TextField(#"params JSON, e.g. {"id":1}"#, text: $screenParams)
            Button("Navigate") { navigate() }.disabled(screenName.isEmpty)
            Button("Go back") {
                Task { await model.dispatch(store: storeID, actionJSON: #"{"type":"GO_BACK"}"#) }
            }
        }
    }

    private func navigate() {
        var payload: [String: Any] = ["name": screenName]
        if let d = screenParams.data(using: .utf8),
           let p = try? JSONSerialization.jsonObject(with: d) { payload["params"] = p }
        guard let d = try? JSONSerialization.data(withJSONObject: ["type": "NAVIGATE", "payload": payload]),
              let s = String(data: d, encoding: .utf8) else { return }
        Task { await model.dispatch(store: storeID, actionJSON: s) }
    }

    /// Route chain root → r, rebuilt from the selected route's path names.
    private func routePath(_ r: NavRoute) -> [NavRoute] {
        guard let routes else { return [r] }
        var chain: [NavRoute] = []
        var level = routes
        for name in r.path {
            guard let n = level.first(where: { $0.name == name }) else { break }
            chain.append(n)
            level = n.children
        }
        return chain.isEmpty ? [r] : chain
    }

    private func find(_ id: String?, in routes: [NavRoute]) -> NavRoute? {
        guard let id else { return nil }
        for r in routes {
            if r.id == id { return r }
            if let f = find(id, in: r.children) { return f }
        }
        return nil
    }
}

private struct RouteRow: View {
    let route: NavRoute
    let depth: Int
    @Binding var selectedID: String?
    @State private var expanded = true

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: route.children.isEmpty ? "circle.fill" : "chevron.right")
                    .font(.system(size: route.children.isEmpty ? 5 : 8, weight: .bold))
                    .rotationEffect(.degrees(!route.children.isEmpty && expanded ? 90 : 0))
                    .foregroundStyle(route.active ? Color.green : .secondary)
                    .frame(width: 10)
                Text(route.name).font(.system(.caption, design: .monospaced).weight(route.active ? .bold : .regular))
                if let t = route.children.first.flatMap({ _ in route.navigatorType }) {
                    Text(t).font(.system(size: 9)).foregroundStyle(.secondary)
                }
                if route.active && route.children.isEmpty {
                    Text("focused").font(.system(size: 9, weight: .semibold)).foregroundStyle(.green)
                        .padding(.horizontal, 5).background(.green.opacity(0.15), in: Capsule())
                }
                Spacer(minLength: 0)
            }
            .padding(.vertical, 2).padding(.horizontal, 4)
            .background(selectedID == route.id ? Color.accentColor.opacity(0.2) : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
            .onTapGesture {
                selectedID = route.id
                if !route.children.isEmpty { withAnimation(.easeInOut(duration: 0.12)) { expanded.toggle() } }
            }
            if expanded {
                ForEach(route.children) { RouteRow(route: $0, depth: depth + 1, selectedID: $selectedID) }
                    .padding(.leading, 14)
            }
        }
    }
}
