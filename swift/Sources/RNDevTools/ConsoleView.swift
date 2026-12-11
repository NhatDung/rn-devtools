import SwiftUI
import RndtCore

struct ConsoleView: View {
    @Environment(DevtoolsModel.self) private var model
    @State private var filter = ""
    @State private var levels: Set<String> = ["log", "info", "warn", "error", "debug"]


    var body: some View {
        let rows = model.consoleRows(levels: levels, filter: filter)
        VStack(spacing: 0) {
            HStack {
                TextField("Filter", text: $filter).textFieldStyle(.roundedBorder).frame(minWidth: 80)
                ForEach(["log", "info", "warn", "error", "debug"], id: \.self) { lvl in
                    Toggle(lvl, isOn: Binding(
                        get: { levels.contains(lvl) },
                        set: { if $0 { levels.insert(lvl) } else { levels.remove(lvl) } }
                    )).toggleStyle(.button)
                }
                Button("Clear", systemImage: "trash") { model.clearConsole() }
            }
            .padding(8)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 0) {
                        ForEach(rows) { line in
                    VStack(alignment: .leading, spacing: 2) {
                        if parseJSONContainer(line.info.text) != nil {
                            JSONOrText(text: line.info.text)
                        } else {
                            Text(line.info.text.utf8.count > 4000 ? String(line.info.text.prefix(4000)) + "… (\(line.info.text.count) chars)" : line.info.text)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(color(line.info.level))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if let stack = line.info.stack, line.info.level == "error" {
                            ErrorStackView(stack: stack)
                        }
                    }
                    .padding(.horizontal, 10).padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .id(line.id)
                        }
                    }
                }
                .onChange(of: model.consoleVersion) { _, _ in
                    if let last = model.consoleRows(levels: levels, filter: filter).last { proxy.scrollTo(last.id, anchor: .bottom) }
                }
            }
        }
    }

    private func color(_ level: String) -> Color {
        switch level {
        case "error": return .red
        case "warn": return .orange
        case "debug": return .secondary
        default: return .primary
        }
    }
}


/// Collapsed by default; symbolicates lazily the first time it is expanded.
private struct ErrorStackView: View {
    let stack: String
    @Environment(DevtoolsModel.self) private var model
    @Environment(SourceIndex.self) private var sources
    @State private var expanded = false
    @State private var result: SymbolicatedStack?
    @State private var loading = false
    @State private var showLibs = false
    private let font = Font.system(size: 10, design: .monospaced)

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Button { expanded.toggle() } label: {
                    Label(expanded ? "Hide stack" : "Stack", systemImage: expanded ? "chevron.down" : "chevron.right").font(.caption2)
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                if loading { ProgressView().controlSize(.mini) }
                if expanded, result?.symbolicated != true, !loading {
                    Button("Symbolicate") { Task { await load() } }.font(.caption2).buttonStyle(.link)
                }
            }
            if expanded {
                if let r = result, r.symbolicated {
                    let project = r.frames.filter { $0.symbolicated && !$0.isLibrary }
                    let libs = r.frames.filter { $0.symbolicated && $0.isLibrary }
                    ForEach(project) { frame in frameRow(frame) }
                    if !libs.isEmpty {
                        DisclosureGroup("\(libs.count) library frame\(libs.count == 1 ? "" : "s")", isExpanded: $showLibs) {
                            VStack(alignment: .leading, spacing: 1) { ForEach(libs) { frameRow($0) } }
                        }.font(.caption2)
                    }
                    let rest = r.frames.filter { !$0.symbolicated }
                    if !rest.isEmpty {
                        Text(rest.map(\.raw).joined(separator: "\n")).font(font).foregroundStyle(.tertiary).textSelection(.enabled)
                    }
                } else {
                    Text(stack).font(font).foregroundStyle(.secondary).textSelection(.enabled)
                }
            }
        }
        .task(id: expanded) { if expanded, result == nil { await load() } }
    }

    @ViewBuilder private func frameRow(_ f: StackFrame) -> some View {
        let loc = "\(f.displayPath):\(f.line)" + (f.column > 0 ? ":\(f.column)" : "")
        HStack(spacing: 6) {
            Text(f.function.isEmpty ? "(anonymous)" : f.function).font(font).foregroundStyle(f.isLibrary ? .tertiary : .secondary)
            if let abs = f.absolutePath, let url = URL(string: "vscode://file" + (abs.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? abs) + ":\(f.line):\(f.column + 1)") {
                Link(loc, destination: url).font(font)
            } else {
                Text(loc).font(font).foregroundStyle(.secondary).textSelection(.enabled)
            }
        }
        .contextMenu { Button("Copy location") { NSPasteboard.general.clearContents(); NSPasteboard.general.setString(loc, forType: .string) } }
    }

    private func load() async {
        loading = true
        let r = await model.symbolicator.symbolicate(stack, metroURL: model.metroURL, projectRoot: sources.root)
        result = r
        loading = false
    }
}
