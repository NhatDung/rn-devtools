import SwiftUI

/// Diff of a past history entry against the live state (default) or another entry, grouped by kind.
struct StateDiffPanel: View {
    @Environment(DevtoolsModel.self) private var model
    let store: String
    let item: StateHistoryItem
    let items: [StateHistoryItem]
    @Binding var compareTo: UUID?

    @State private var result: DiffResult?
    @State private var loading = false
    @State private var filter = ""
    @State private var shown: [DiffEntry] = []

    private struct TaskKey: Hashable {
        let item: UUID, other: UUID?, live: Int, tick: Int
    }

    private var key: TaskKey {
        TaskKey(item: item.id, other: compareTo, live: compareTo == nil ? (model.stateByStore[store]?.utf8.count ?? 0) : 0,
                tick: compareTo == nil ? model.patchTick : 0)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("Diff").font(.caption.bold())
                Picker("Compare with", selection: $compareTo) {
                    Text("Current state").tag(UUID?.none)
                    ForEach(items.filter { $0.id != item.id }) { h in
                        Text("\(h.date.formatted(date: .omitted, time: .standard)) · \(h.action.map { String($0.prefix(40)) } ?? "state update")")
                            .tag(UUID?.some(h.id))
                    }
                }
                .labelsHidden().frame(maxWidth: 280)
                if loading { ProgressView().controlSize(.mini) }
                if let r = result {
                    Text("+\(r.count(.added))  −\(r.count(.removed))  ~\(r.count(.changed))")
                        .font(.system(.caption, design: .monospaced)).foregroundStyle(.secondary)
                    if r.truncated {
                        Label("truncated", systemImage: "exclamationmark.triangle.fill")
                            .font(.caption).foregroundStyle(.orange)
                            .help("Diff budget reached; only the first \(r.entries.count) differences are listed.")
                    }
                }
                Spacer()
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField("Filter paths", text: $filter).textFieldStyle(.plain).frame(maxWidth: 160)
                }
                .padding(.horizontal, 6).padding(.vertical, 2)
                .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
            }
            .controlSize(.small)

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 1) {
                    ForEach(DiffKind.allCases, id: \.self) { kind in
                        let rows = shown.filter { $0.kind == kind }
                        if !rows.isEmpty {
                            Text("\(label(kind)) (\(rows.count))").font(.caption.bold()).foregroundStyle(color(kind)).padding(.top, 4)
                            ForEach(rows) { row($0) }
                        }
                    }
                    if let result, shown.isEmpty, !loading {
                        Text(result.entries.isEmpty ? "No differences" : "No paths match “\(filter)”")
                            .font(.caption).foregroundStyle(.secondary).padding(.top, 6)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .task(id: key) { await load() }
        .onChange(of: filter) { _, _ in refilter() }
    }

    private func label(_ k: DiffKind) -> String {
        switch k { case .added: "Added"; case .removed: "Removed"; case .changed: "Changed" }
    }

    private func color(_ k: DiffKind) -> Color {
        switch k { case .added: .green; case .removed: .red; case .changed: .orange }
    }

    private func row(_ e: DiffEntry) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Text(e.dotted).foregroundStyle(Color(nsColor: .systemPurple)).lineLimit(1).truncationMode(.middle)
                .frame(minWidth: 120, maxWidth: 260, alignment: .leading)
            Group {
                switch e.kind {
                case .added: Text(StateDiff.text(e.after, limit: 160)).foregroundStyle(.green)
                case .removed: Text(StateDiff.text(e.before, limit: 160)).foregroundStyle(.red).strikethrough()
                case .changed:
                    Text(StateDiff.text(e.before, limit: 80)).foregroundStyle(.red)
                    + Text(" → ").foregroundStyle(.secondary)
                    + Text(StateDiff.text(e.after, limit: 80)).foregroundStyle(.green)
                }
            }
            .lineLimit(2).textSelection(.enabled)
            Spacer(minLength: 0)
            Button { copy(e) } label: { Image(systemName: "doc.on.doc") }
                .buttonStyle(.borderless).foregroundStyle(.secondary).help("Copy path and values")
        }
        .font(.system(.caption, design: .monospaced))
    }

    private func copy(_ e: DiffEntry) {
        let s = "\(e.dotted) [\(e.kind.rawValue)]\nbefore: \(StateDiff.text(e.before))\nafter: \(StateDiff.text(e.after))"
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    private func refilter() {
        guard let result else { shown = []; return }
        shown = filter.isEmpty ? result.entries : result.entries.filter { $0.dotted.localizedCaseInsensitiveContains(filter) }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        result = nil
        shown = []
        if let c = compareTo, !items.contains(where: { $0.id == c }) { compareTo = nil; return }
        if compareTo == nil { try? await Task.sleep(for: .milliseconds(150)) }
        if Task.isCancelled { return }
        let other: DiffSource = compareTo.map { .history($0) } ?? .live
        guard let r = await model.stateDiff(store: store, from: .history(item.id), to: other) else { return }
        if Task.isCancelled { return }
        result = r
        refilter()
    }
}

/// Lazily computed changed-count of a history entry against the next older one.
struct HistoryChangeBadge: View {
    @Environment(DevtoolsModel.self) private var model
    let store: String
    let item: StateHistoryItem
    let older: StateHistoryItem?
    @State private var text: String?

    private struct BadgeKey: Hashable { let item: UUID, older: UUID? }

    var body: some View {
        Text(text ?? " ")
            .font(.system(size: 10, weight: .semibold, design: .monospaced))
            .padding(.horizontal, 5).padding(.vertical, 1)
            .foregroundStyle(.secondary)
            .background(text == nil ? .clear : Color.secondary.opacity(0.15), in: Capsule())
            .task(id: BadgeKey(item: item.id, older: older?.id)) {
                guard let older else { text = nil; return }
                text = nil
                await BadgeLimiter.shared.acquire()
                defer { Task { await BadgeLimiter.shared.release() } }
                if Task.isCancelled { return }
                guard let r = await model.stateDiff(store: store, from: .history(older.id), to: .history(item.id)) else { return }
                text = r.entries.isEmpty ? "=" : "Δ\(r.entries.count)\(r.truncated ? "+" : "")"
            }
    }
}

/// Limits concurrent badge diffs; waiters that are cancelled while queued still resume and are skipped by the caller.
actor BadgeLimiter {
    static let shared = BadgeLimiter()
    private var running = 0
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func acquire() async {
        if running < 2 { running += 1; return }
        await withCheckedContinuation { waiters.append($0) }
    }

    func release() {
        if waiters.isEmpty { running -= 1 } else { waiters.removeFirst().resume() }
    }
}
