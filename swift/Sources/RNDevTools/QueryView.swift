import SwiftUI
import RndtCore

private struct QueryItem: Identifiable {
    let id: String
    let key: String
    let status: String
    let fetchStatus: String
    let stale: Bool
    let observers: Int
    let updatedAt: Double
    let errorUpdatedAt: Double
    let fetchStartedAt: Double?
    let failureCount: Int
    let invalidated: Bool
    let data: Any?
    let error: Any?

    /// Display state similar to the React Query devtools.
    var label: String {
        if fetchStatus == "fetching" { return "fetching" }
        if fetchStatus == "paused" { return "paused" }
        if status == "error" { return "error" }
        if observers == 0 { return "inactive" }
        return stale ? "stale" : "fresh"
    }
}

private struct MutationItem: Identifiable {
    let id: String
    let key: String
    let status: String
    let variables: Any?
    let data: Any?
    let error: Any?
    let submittedAt: Double
}

private func json(_ v: Any?) -> String {
    guard let v, !(v is NSNull) else { return "null" }
    if JSONSerialization.isValidJSONObject(v), let d = try? JSONSerialization.data(withJSONObject: v),
       let s = String(data: d, encoding: .utf8) { return s }
    if let s = v as? String, let d = try? JSONSerialization.data(withJSONObject: [s]),
       let arr = String(data: d, encoding: .utf8) { return String(arr.dropFirst().dropLast()) }
    return "\(v)"
}

private func compact(_ v: Any?) -> String {
    let s = json(v)
    return s.count > 120 ? String(s.prefix(120)) + "…" : s
}

struct QueryView: View {
    static let storeID = "react-query"

    @Environment(DevtoolsModel.self) private var model
    @State private var filter = ""
    @State private var showMutations = false
    @State private var selectedID: String?
    @State private var tab = 0

    private var root: [String: Any]? { model.parsedState(Self.storeID) as? [String: Any] }

    private var queries: [QueryItem] {
        (root?["queries"] as? [[String: Any]] ?? []).map { q in
            QueryItem(id: q["hash"] as? String ?? "?", key: json(q["key"]),
                      status: q["status"] as? String ?? "", fetchStatus: q["fetchStatus"] as? String ?? "",
                      stale: q["stale"] as? Bool ?? false, observers: q["observers"] as? Int ?? 0,
                      updatedAt: q["dataUpdatedAt"] as? Double ?? 0,
                      errorUpdatedAt: q["errorUpdatedAt"] as? Double ?? 0, fetchStartedAt: q["fetchStartedAt"] as? Double, failureCount: q["failureCount"] as? Int ?? 0,
                      invalidated: q["invalidated"] as? Bool ?? false, data: q["data"], error: q["error"])
        }
        .filter { filter.isEmpty || $0.key.localizedCaseInsensitiveContains(filter) }
    }

    private var mutations: [MutationItem] {
        (root?["mutations"] as? [[String: Any]] ?? []).enumerated().map { i, m in
            MutationItem(id: "\(m["id"] ?? i)", key: json(m["key"]), status: m["status"] as? String ?? "",
                         variables: m["variables"], data: m["data"], error: m["error"],
                         submittedAt: m["submittedAt"] as? Double ?? 0)
        }
    }

    var body: some View {
        // Build the item arrays once per render; they were rebuilt by every subview before.
        let qs = queries, ms = mutations
        return VStack(spacing: 0) {
            toolbar(qs.count, ms.count)
            Divider()
            GeometryReader { geo in
                let wide = geo.size.width >= 760
                let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
                layout {
                    list(qs, ms).frame(minWidth: wide ? 300 : nil, maxWidth: wide ? 420 : .infinity, maxHeight: .infinity)
                    Divider()
                    detail(qs, ms).frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }

    private func toolbar(_ queryCount: Int, _ mutationCount: Int) -> some View {
        HStack {
            TextField("Filter query key", text: $filter).textFieldStyle(.roundedBorder).frame(minWidth: 100)
            Picker("", selection: $showMutations) {
                Text("Queries (\(queryCount))").tag(false)
                Text("Mutations (\(mutationCount))").tag(true)
            }
            .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 260)
            Menu("All") {
                Button("Refetch all") { send(["type": "refetch"]) }
                Button("Invalidate all") { send(["type": "invalidate"]) }
                Button("Reset all") { send(["type": "reset"]) }
                Button("Remove all", role: .destructive) { send(["type": "remove"]) }
            }
            .fixedSize()
        }
        .padding(8)
    }

    @ViewBuilder
    private func list(_ queries: [QueryItem], _ mutations: [MutationItem]) -> some View {
        if showMutations {
            List(mutations, selection: $selectedID) { m in
                VStack(alignment: .leading, spacing: 2) {
                    HStack { badge(m.status, color(m.status)); Text(m.key).lineLimit(1) }
                    Text(m.submittedAt > 0 ? Date(timeIntervalSince1970: m.submittedAt / 1000).formatted(date: .omitted, time: .standard) : "")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                .font(.system(.caption, design: .monospaced)).tag(m.id)
            }
        } else {
            List(queries, selection: $selectedID) { q in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        badge(q.label, color(q.label))
                        Text(q.key).lineLimit(1)
                        Spacer(minLength: 0)
                        if q.observers > 0 { Text("\(q.observers)").foregroundStyle(.secondary) }
                    }
                }
                .font(.system(.caption, design: .monospaced)).tag(q.id)
            }
            .overlay { if queries.isEmpty { Text("No queries").foregroundStyle(.secondary) } }
        }
    }

    @ViewBuilder
    private func detail(_ queries: [QueryItem], _ mutations: [MutationItem]) -> some View {
        if showMutations, let m = mutations.first(where: { $0.id == selectedID }) {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    Text(m.key).font(.headline).textSelection(.enabled)
                    badge(m.status, color(m.status))
                    valueBlock("Variables", m.variables)
                    valueBlock("Data", m.data)
                    if m.error != nil && !(m.error is NSNull) { block("Error", json(m.error)) }
                }
                .padding().frame(maxWidth: .infinity, alignment: .leading)
            }
        } else if !showMutations, let q = queries.first(where: { $0.id == selectedID }) {
            VStack(spacing: 0) {
                HStack {
                    Picker("", selection: $tab) {
                        Text("Data").tag(0); Text("Details").tag(1); Text("Error").tag(2)
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 240)
                    Spacer()
                    Button("Refetch") { send(["type": "refetch", "hash": q.id]) }
                    Button("Invalidate") { send(["type": "invalidate", "hash": q.id]) }
                    Button("Remove", role: .destructive) { send(["type": "remove", "hash": q.id]) }
                }
                .padding(8)
                Divider()
                requestsBar(q)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        switch tab {
                        case 0:
                            valueBlock("Data", q.data)
                        case 1:
                            block("Query key", json(try? JSONSerialization.jsonObject(with: Data(q.key.utf8), options: .fragmentsAllowed)))
                            Text("""
                            Status: \(q.status)
                            Fetch status: \(q.fetchStatus)
                            Stale: \(q.stale)   Invalidated: \(q.invalidated)
                            Observers: \(q.observers)
                            Failures: \(q.failureCount)
                            Updated: \(q.updatedAt > 0 ? Date(timeIntervalSince1970: q.updatedAt / 1000).formatted() : "never")
                            Hash: \(q.id)
                            """)
                            .font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        default:
                            if q.error != nil && !(q.error is NSNull) { block("Error", json(q.error)) }
                            else { Text("No error").foregroundStyle(.secondary) }
                        }
                    }
                    .padding().frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            Text("Select a \(showMutations ? "mutation" : "query")").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    /// Network requests made by a query's fetch, found by time window and by key/URL overlap.
    private func relatedRequests(_ q: QueryItem) -> (entries: [NetworkEntryInfo], byKey: Bool) {
        let nowMs = Date().timeIntervalSince1970 * 1000
        let end = q.fetchStatus == "fetching" ? nowMs : max(q.updatedAt, q.errorUpdatedAt)
        guard end > 0 else { return ([], false) }
        let start = q.fetchStartedAt ?? (end - 3000)
        let lo = Date(timeIntervalSince1970: (start - 300) / 1000), hi = Date(timeIntervalSince1970: (end + 300) / 1000)
        let inWindow = model.requests.filter { e in
            guard let t = model.seenAt[e.id] else { return false }
            return t >= lo && t <= hi
        }
        let tokens = keyTokens(q.key)
        let byKey = inWindow.filter { e in tokens.contains { e.url.localizedCaseInsensitiveContains($0) } }
        // Fall back to any request in the window when the key shares nothing with the URL.
        if !byKey.isEmpty { return (byKey, true) }
        // Keys such as ["/api/users", id] carry the path; match those even outside the time window.
        let paths = tokens.filter { $0.contains("/") }
        let direct = model.requests.filter { e in paths.contains { e.url.localizedCaseInsensitiveContains($0) } }
        return direct.isEmpty ? (inWindow, false) : (direct, true)
    }

    /// Strings from the query key that may appear in a request URL.
    private func keyTokens(_ key: String) -> [String] {
        guard let d = key.data(using: .utf8), let o = try? JSONSerialization.jsonObject(with: d, options: .fragmentsAllowed) else { return [] }
        var out: [String] = []
        func walk(_ v: Any) {
            if let s = v as? String, s.count >= 3 { out.append(s) }
            else if let a = v as? [Any] { a.forEach(walk) }
            else if let o = v as? [String: Any] { o.values.forEach(walk) }
        }
        walk(o)
        return out
    }

    private func requestsBar(_ q: QueryItem) -> some View {
        let (entries, byKey) = relatedRequests(q)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("Request URL").font(.caption.bold())
                Text(entries.isEmpty ? "" : byKey ? "matched by query key" : "matched by timing")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            if entries.isEmpty {
                Text(model.requests.isEmpty ? "No network requests captured yet" : "No request matched this fetch (served from cache or not captured)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            ForEach(entries.prefix(5), id: \.id) { e in
                HStack(spacing: 6) {
                    Text(e.method).font(.system(size: 9, weight: .bold)).foregroundStyle(.secondary)
                    Text(e.url).font(.system(.caption, design: .monospaced)).textSelection(.enabled).lineLimit(2)
                    Text(e.status.map(String.init) ?? "…").font(.caption2)
                        .foregroundStyle((e.status ?? 0) >= 400 ? .red : .green)
                    Spacer(minLength: 0)
                    Button { copyText(e.url) } label: { Image(systemName: "doc.on.doc") }.buttonStyle(.borderless).help("Copy URL")
                    Button { model.selectedRequestID = e.id } label: { Image(systemName: "arrow.up.right.square") }
                        .buttonStyle(.borderless).help("Select in Network tab")
                }
            }
            if entries.count > 5 { Text("+\(entries.count - 5) more").font(.caption2).foregroundStyle(.secondary) }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func copyText(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    @ViewBuilder
    private func valueBlock(_ title: String, _ value: Any?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.bold())
            if let v = value, v is [String: Any] || v is [Any] {
                JSONTreeView(root: v)
            } else {
                Text(json(value)).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
            }
        }
    }

    private func block(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.bold())
            JSONOrText(text: text)
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text).font(.system(size: 9, weight: .semibold))
            .padding(.horizontal, 6).padding(.vertical, 1)
            .foregroundStyle(color).background(color.opacity(0.18), in: Capsule())
    }

    private func color(_ s: String) -> Color {
        switch s {
        case "fresh", "success": return .green
        case "fetching", "pending", "loading": return .blue
        case "stale": return .yellow
        case "error": return .red
        case "paused": return .purple
        default: return .secondary
        }
    }

    private func send(_ action: [String: Any]) {
        guard let d = try? JSONSerialization.data(withJSONObject: action), let s = String(data: d, encoding: .utf8) else { return }
        Task { await model.dispatch(store: Self.storeID, actionJSON: s) }
    }
}
