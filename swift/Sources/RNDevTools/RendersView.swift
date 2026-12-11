import SwiftUI

struct RenderRow: Identifiable {
    let name: String
    let count: Int
    let windowCount: Int
    let lastMs: Double?
    let meanMs: Double?
    let maxMs: Double?
    let wasted: Int
    let reason: String
    var id: String { name }
}

/// Per-component re-render counts, timings and likely reasons from the in-app `react-renders` store.
struct RendersView: View {
    static let storeID = "react-renders"
    enum Sort: String, CaseIterable, Identifiable {
        case recent = "Window", count = "Total", last = "Last ms", mean = "Mean ms", max = "Max ms"
        var id: String { rawValue }
    }
    @Environment(DevtoolsModel.self) private var model
    @State private var sort: Sort = .recent
    @State private var filter = ""

    /// The picker mirrors the engine's window so it is right after reconnects and app restarts.
    private var window: Binding<Int> {
        Binding(
            get: { (root?["window"] as? NSNumber)?.intValue ?? 10 },
            set: { w in Task { await model.dispatch(store: Self.storeID, actionJSON: #"{"type":"window","seconds":\#(w)}"#) } }
        )
    }

    private var root: [String: Any]? { model.parsedState(Self.storeID) as? [String: Any] }

    private var rows: [RenderRow] {
        guard let arr = root?["rows"] as? [[String: Any]] else { return [] }
        func num(_ d: [String: Any], _ k: String) -> Double? { (d[k] as? NSNumber)?.doubleValue }
        var out = arr.map {
            RenderRow(name: $0["name"] as? String ?? "?", count: Int(num($0, "count") ?? 0), windowCount: Int(num($0, "windowCount") ?? 0),
                      lastMs: num($0, "lastMs"), meanMs: num($0, "meanMs"), maxMs: num($0, "maxMs"),
                      wasted: Int(num($0, "wasted") ?? 0), reason: $0["lastReason"] as? String ?? "")
        }
        if !filter.isEmpty { out = out.filter { $0.name.localizedCaseInsensitiveContains(filter) } }
        switch sort {
        case .recent: out.sort { $0.windowCount > $1.windowCount }
        case .count: out.sort { $0.count > $1.count }
        case .last: out.sort { ($0.lastMs ?? -1) > ($1.lastMs ?? -1) }
        case .mean: out.sort { ($0.meanMs ?? -1) > ($1.meanMs ?? -1) }
        case .max: out.sort { ($0.maxMs ?? -1) > ($1.maxMs ?? -1) }
        }
        return out
    }

    var body: some View {
        let list = rows
        let hot = max(1, list.map { sort == .recent ? $0.windowCount : $0.count }.max() ?? 1)
        VStack(spacing: 0) {
            header
            Divider()
            if let r = root, r["profiling"] as? Bool == false {
                Label("Render timings unavailable: React is not running in profiling mode (counts and reasons still work).", systemImage: "info.circle")
                    .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            columns
            Divider()
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(list) { r in row(r, hot: hot) }
                }
            }
        }
        .overlay { if !model.connected { ContentUnavailableView("Not connected", systemImage: "bolt.slash") } }
    }

    private var header: some View {
        HStack(spacing: 10) {
            TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(maxWidth: 200)
            Picker("Sort", selection: $sort) { ForEach(Sort.allCases) { Text($0.rawValue).tag($0) } }.frame(maxWidth: 190)
            Picker("Window", selection: window) {
                Text("10 s").tag(10); Text("60 s").tag(60); Text("All").tag(0)
            }
            .pickerStyle(.segmented).frame(width: 160)
            Button("Reset", systemImage: "arrow.counterclockwise") {
                Task { await model.dispatch(store: Self.storeID, actionJSON: #"{"type":"reset"}"#) }
            }
            Spacer()
            if let r = root {
                let renders = (r["totalRenders"] as? NSNumber)?.intValue ?? 0
                let commits = (r["commits"] as? NSNumber)?.intValue ?? 0
                Text("\(renders) renders · \(commits) commits").font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(8)
    }

    private var columns: some View {
        HStack(spacing: 8) {
            Text("Component").frame(maxWidth: .infinity, alignment: .leading)
            Text("Window").frame(width: 60, alignment: .trailing)
            Text("Total").frame(width: 60, alignment: .trailing)
            Text("Last").frame(width: 60, alignment: .trailing)
            Text("Mean").frame(width: 60, alignment: .trailing)
            Text("Max").frame(width: 60, alignment: .trailing)
            Text("Wasted").frame(width: 56, alignment: .trailing)
            Text("Last reason").frame(width: 200, alignment: .leading)
        }
        .font(.caption.bold()).foregroundStyle(.secondary).padding(.horizontal, 10).padding(.vertical, 4)
    }

    private func row(_ r: RenderRow, hot: Int) -> some View {
        let v = sort == .recent ? r.windowCount : r.count
        let heat = Double(v) / Double(hot)
        func ms(_ x: Double?) -> String { x.map { String(format: "%.1f", $0) } ?? "–" }
        return HStack(spacing: 8) {
            Text(r.name).font(.system(.callout, design: .monospaced)).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            Group {
                Text("\(r.windowCount)").frame(width: 60, alignment: .trailing)
                Text("\(r.count)").frame(width: 60, alignment: .trailing)
                Text(ms(r.lastMs)).frame(width: 60, alignment: .trailing)
                Text(ms(r.meanMs)).frame(width: 60, alignment: .trailing)
                Text(ms(r.maxMs)).frame(width: 60, alignment: .trailing)
                Text(r.wasted > 0 ? "\(r.wasted)" : "–").frame(width: 56, alignment: .trailing)
            }
            .font(.callout.monospacedDigit())
            Text(r.reason).font(.caption).foregroundStyle(.secondary).lineLimit(1).frame(width: 200, alignment: .leading)
        }
        .padding(.horizontal, 10).padding(.vertical, 3)
        .background(heat > 0.5 ? Color.red.opacity(0.18 * heat) : heat > 0.2 ? Color.orange.opacity(0.12) : .clear)
    }
}
