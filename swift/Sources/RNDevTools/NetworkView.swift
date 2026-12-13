import SwiftUI
import RndtCore

struct NetworkView: View {
    @Environment(DevtoolsModel.self) private var model
    @State private var includeBodies = false
    private static let methods = ["GET", "POST", "PUT", "PATCH", "DELETE", "HEAD", "OPTIONS"]

    var body: some View {
        @Bindable var model = model
        VStack(spacing: 0) {
            HStack {
                TextField("Filter URL", text: $model.networkFilter.query).textFieldStyle(.roundedBorder)
                TextField("MIME", text: $model.networkFilter.mimeQuery).textFieldStyle(.roundedBorder).frame(width: 100)
                Picker("Method", selection: $model.networkFilter.method) {
                    Text("Any method").tag("")
                    ForEach(Self.methods, id: \.self) { Text($0).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).frame(width: 130)
                Picker("Status", selection: $model.networkFilter.statusClass) {
                    ForEach(NetworkFilter.StatusClass.allCases) { Text($0 == .any ? "Any status" : $0.rawValue).tag($0) }
                }
                .labelsHidden().pickerStyle(.menu).frame(width: 130)
                Toggle("Failed", isOn: $model.networkFilter.failedOnly).toggleStyle(.checkbox)
                Menu("Export", systemImage: "square.and.arrow.up") {
                    Toggle("Include response bodies", isOn: $includeBodies)
                    Divider()
                    Button("All requests (\(model.requests.count))") { export(filtered: false) }
                        .disabled(model.requests.isEmpty)
                    Button("Filtered requests (\(model.displayedRequests.count))") { export(filtered: true) }
                        .disabled(!model.filterApplied || model.visibleRequests.isEmpty)
                }
                .menuStyle(.borderlessButton).fixedSize().disabled(model.exporting)
                if let p = model.exportProgress {
                    ProgressView(value: Double(p.done), total: Double(max(p.total, 1))).frame(width: 80)
                    Text("\(p.done)/\(p.total)").font(.caption).monospacedDigit()
                    Button("Cancel") { model.cancelExport() }
                }
                Button("Clear", systemImage: "trash") { model.clearNetwork() }
            }
            .padding(8)
            GeometryReader { geo in
            let wide = geo.size.width >= 760
            let layout = wide ? AnyLayout(HStackLayout(spacing: 0)) : AnyLayout(VStackLayout(spacing: 0))
            layout {
                Group {
                    if model.filterApplied && model.visibleRequests.isEmpty {
                        VStack(spacing: 8) {
                            Text("No matching requests").foregroundStyle(.secondary)
                            Button("Reset filters") { model.networkFilter = NetworkFilter() }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        table(wide: wide)
                    }
                }
                .frame(minWidth: wide ? 380 : nil, maxWidth: .infinity, maxHeight: .infinity)
                Divider()
                RequestDetail(entry: model.request(id: model.selectedRequestID))
                    .frame(minWidth: wide ? 300 : nil, maxWidth: .infinity, maxHeight: .infinity)
            }
            }
        }
        .onChange(of: model.selectedRequestID) { _, id in
            if let entry = model.request(id: id) { Task { await model.loadBody(for: entry) } }
        }
    }

    private func table(wide: Bool) -> some View {
        @Bindable var model = model
        return Table(model.displayedRequests, selection: $model.selectedRequestID) {
            TableColumn("Method") { Text($0.method) }.width(60)
            TableColumn("Status") { e in
                Text(e.error != nil ? "ERR" : e.status.map(String.init) ?? "…")
                    .foregroundStyle(color(e))
            }.width(55)
            TableColumn("URL") { e in
                // Drop the scheme and elide the middle, so both the host and the endpoint stay visible.
                Text(shortURL(e.url)).lineLimit(1).truncationMode(.middle).help(e.url)
            }
            TableColumn("Size") { e in Text(e.encodedSize.map { ByteCountFormatter.string(fromByteCount: Int64($0), countStyle: .file) } ?? "") }.width(70)
            TableColumn("Time") { e in
                Text(e.finishedAt.map { String(format: "%.0f ms", ($0 - e.startedAt) * 1000) } ?? "")
            }.width(70)
        }
    }

    private func export(filtered: Bool) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.nameFieldStringValue = "network.har"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let bodies = includeBodies
        Task { await model.exportHAR(to: url, filtered: filtered, includeBodies: bodies) }
    }

    private func shortURL(_ url: String) -> String {
        guard let r = url.range(of: "://") else { return url }
        return String(url[r.upperBound...])
    }

    private func color(_ e: NetworkEntryInfo) -> Color {
        if e.error != nil { return .red }
        guard let s = e.status else { return .secondary }
        return s >= 400 ? .red : s >= 300 ? .orange : .green
    }
}

struct RequestDetail: View {
    enum Tab: String, CaseIterable { case headers = "Headers", request = "Request", response = "Response" }
    @Environment(DevtoolsModel.self) private var model
    @State private var tab: Tab = .headers
    let entry: NetworkEntryInfo?

    var body: some View {
        if let e = entry {
            VStack(spacing: 0) {
                HStack {
                    Picker("", selection: $tab) {
                        ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.segmented).labelsHidden().frame(maxWidth: 260)
                    Spacer()
                    Menu("Copy", systemImage: "doc.on.doc") {
                        Button("Copy URL") { copy(e.url) }
                        Button("Copy as cURL") { copy(curl(e)) }
                        Divider()
                        Button("Copy request body") { copy(e.requestBody ?? "") }.disabled(e.requestBody == nil)
                        Button("Copy response body") { copy(responseText()) }
                        Button("Copy request headers") { copy(pretty(e.requestHeadersJson)) }
                        Button("Copy response headers") { copy(pretty(e.responseHeadersJson)) }
                    }
                    .menuStyle(.borderlessButton).fixedSize()
                }
                .padding(8)
                Divider()
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        switch tab {
                        case .headers:
                            section("General", general(e))
                            headerSection("Request headers", e.requestHeadersJson)
                            headerSection("Response headers", e.responseHeadersJson)
                            if let err = e.error { section("Error", err) }
                        case .request:
                            jsonSection("Request body", e.requestBody ?? "(no body)")
                        case .response:
                            jsonSection("Response body", responseText())
                        }
                    }
                    .padding()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        } else {
            Text("Select a request").foregroundStyle(.secondary).frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func general(_ e: NetworkEntryInfo) -> String {
        "URL: \(e.url)\nMethod: \(e.method)\nStatus: \(e.status.map(String.init) ?? "pending")"
    }

    private func headerLines(_ json: String) -> String {
        guard let d = json.data(using: .utf8),
              let h = try? JSONSerialization.jsonObject(with: d) as? [String: Any], !h.isEmpty else { return "(none)" }
        return h.sorted { $0.key.lowercased() < $1.key.lowercased() }.map { "\($0.key): \($0.value)" }.joined(separator: "\n")
    }

    private func responseText() -> String {
        guard let raw = model.responseBody else { return "Loading…" }
        // getResponseBody returns {"body": "...", "base64Encoded": bool}
        if let data = raw.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let body = obj["body"] as? String {
            return (obj["base64Encoded"] as? Bool) == true ? "<binary \(body.count) bytes base64>" : pretty(body)
        }
        return raw
    }

    private func section(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.bold())
            Text(text).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
        }
    }

    private func headerSection(_ title: String, _ json: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.bold())
            HeadersTree(json: json)
        }
    }

    private func jsonSection(_ title: String, _ text: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.subheadline.bold())
            JSONOrText(text: text)
        }
    }

    private func copy(_ s: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    private func curl(_ e: NetworkEntryInfo) -> String {
        var parts = ["curl", "-X", e.method, "'\(e.url)'"]
        if let d = e.requestHeadersJson.data(using: .utf8),
           let h = try? JSONSerialization.jsonObject(with: d) as? [String: Any] {
            for (k, v) in h.sorted(by: { $0.key < $1.key }) { parts += ["-H", "'\(k): \(v)'"] }
        }
        if let b = e.requestBody { parts += ["--data-raw", "'\(b.replacingOccurrences(of: "'", with: "'\\''"))'"] }
        return parts.joined(separator: " ")
    }
}

func pretty(_ json: String) -> String {
    guard let d = json.data(using: .utf8),
          let o = try? JSONSerialization.jsonObject(with: d, options: .fragmentsAllowed),
          let p = try? JSONSerialization.data(withJSONObject: o, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed]),
          let s = String(data: p, encoding: .utf8) else { return json }
    return s
}
