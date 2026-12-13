import SwiftUI
import RndtCore

@main
struct RNDevToolsApp: App {
    @State private var model = DevtoolsModel()
    @State private var sources = SourceIndex()
    @State private var agent = AgentServer()

    init() {
        // A bare SwiftPM executable has no app bundle, so request a Dock icon and focus explicitly.
        NSApplication.shared.setActivationPolicy(.regular)
        NSApplication.shared.activate(ignoringOtherApps: true)
    }

    var body: some Scene {
        WindowGroup("RN DevTools") {
            ContentView()
                .environment(model)
                .environment(sources)
                .environment(agent)
                .task { agent.start(model: model, sources: sources) }
                .onOpenURL { url in Task { await model.handleOpenURL(url) } }
                .frame(minWidth: 900, minHeight: 560)
        }
        .handlesExternalEvents(matching: ["*"])
    }
}

enum Panel: String, CaseIterable, Identifiable {
    case network = "Network", state = "State", navigation = "Navigation", query = "React Query", performance = "Performance", components = "Components", renders = "Renders", console = "Console"
    var id: String { rawValue }
    /// Panels that stay disabled until the app registers this store.
    var requiredStore: String? {
        switch self {
        case .query: return QueryView.storeID
        case .components: return ComponentsView.storeID
        case .renders: return RendersView.storeID
        default: return nil
        }
    }
    var icon: String {
        switch self {
        case .network: return "network"
        case .state: return "cylinder.split.1x2"
        case .query: return "arrow.triangle.2.circlepath"
        case .navigation: return "point.topleft.down.to.point.bottomright.curvepath"
        case .performance: return "gauge.with.dots.needle.67percent"
        case .components: return "square.3.layers.3d"
        case .renders: return "arrow.triangle.2.circlepath.circle"
        case .console: return "terminal"
        }
    }
}

struct ContentView: View {
    @Environment(DevtoolsModel.self) private var model
    @Environment(AgentServer.self) private var agent
    @State private var panel: Panel = .network

    var body: some View {
        @Bindable var model = model
        @Bindable var agent = agent
        NavigationSplitView {
            List(Panel.allCases, selection: $panel) { p in
                let available = p.requiredStore.map { id in model.stores.contains { $0.id == id } } ?? true
                Label(p.rawValue, systemImage: p.icon)
                    .tag(p)
                    .selectionDisabled(!available)
                    .foregroundStyle(available ? .primary : .tertiary)
                    .help(available ? "" : "Not detected. Call \(p == .query ? "registerStore(reactQueryAdapter(queryClient))" : "reactAdapter()") in your app.")
            }
            .navigationSplitViewColumnWidth(min: 140, ideal: 160)
        } detail: {
            switch panel {
            case .network: NetworkView()
            case .state: StateView()
            case .navigation: NavigationView()
            case .query: QueryView()
            case .performance: PerformanceView()
            case .components: ComponentsView()
            case .renders: RendersView()
            case .console: ConsoleView()
            }
        }
        .toolbar {
            ToolbarItemGroup {
                TextField("Metro URL", text: $model.metroURL).frame(width: 190)
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await model.refreshTargets() } }
                Menu("Targets") {
                    Button("Detect active runtime", systemImage: "scope") { Task { await model.detectActive() } }
                        .disabled(model.connected || model.probing)
                    Divider()
                    ForEach(model.mainTargets, id: \.id) { t in
                        Button(model.label(t)) { Task { await model.connect(t) } }
                    }
                    if !model.otherTargets.isEmpty {
                        Divider()
                        Menu("Other runtimes") {
                            ForEach(model.otherTargets, id: \.id) { t in
                                Button("\(t.title) · page \(model.page(t))") { Task { await model.connect(t) } }
                            }
                        }
                    }
                }
                Menu {
                    Text(agent.running ? "Listening on \(agent.mcpURL)" : (agent.error ?? "Stopped"))
                    Text("\(agent.calls) tool calls")
                    Divider()
                    Button("Copy MCP URL") { copyText(agent.mcpURL) }
                    Button("Copy MCP config (JSON)") { copyText(agent.mcpConfigJSON) }
                    Button("Copy Claude Code command") { copyText(agent.claudeCommand) }
                    Divider()
                    Toggle("Allow agent writes (set state)", isOn: $agent.allowWrites)
                } label: {
                    Label("Agent", systemImage: agent.running ? "sparkles" : "exclamationmark.triangle")
                }
                Button("Disconnect", systemImage: "xmark.circle") { model.disconnect() }
                    .disabled(!model.connected)
                Text(model.status).font(.caption).foregroundStyle(model.connected ? .green : .secondary)
            }
        }
        .task { await model.autoConnectOnLaunch() }
    }
}

func copyText(_ s: String) {
    NSPasteboard.general.clearContents()
    NSPasteboard.general.setString(s, forType: .string)
}
