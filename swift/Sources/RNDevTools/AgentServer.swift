import Foundation
import Network
import Observation
import RndtCore

/// Local HTTP endpoint that lets AI agents read the debugger's data.
/// - `POST /mcp`: Model Context Protocol (streamable HTTP, JSON responses).
/// - `GET /api/<tool>?arg=value`: the same tools as plain JSON for curl or scripts.
/// Bound to loopback only; state writes stay disabled until the user enables them.
@MainActor
@Observable
final class AgentServer {
    static let defaultPort: UInt16 = 9230

    var running = false
    var port: UInt16 = AgentServer.defaultPort
    var error: String?
    var allowWrites = false
    var calls = 0

    @ObservationIgnored private var listener: NWListener?
    @ObservationIgnored private weak var model: DevtoolsModel?
    @ObservationIgnored private weak var sources: SourceIndex?

    var url: String { "http://127.0.0.1:\(port)" }
    var mcpURL: String { url + "/mcp" }

    func start(model: DevtoolsModel, sources: SourceIndex) {
        guard listener == nil else { return }
        self.model = model
        self.sources = sources
        let saved = UserDefaults.standard.integer(forKey: "rndt.agentPort")
        if saved > 0 { port = UInt16(saved) }
        do {
            let params = NWParameters.tcp
            params.requiredInterfaceType = .loopback
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
            l.stateUpdateHandler = { [weak self] state in
                Task { @MainActor in
                    switch state {
                    case .ready: self?.running = true; self?.error = nil
                    case .failed(let e): self?.running = false; self?.error = e.localizedDescription; self?.listener = nil
                    default: break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in self?.accept(conn) }
            }
            l.start(queue: .global(qos: .utility))
            listener = l
        } catch {
            self.error = error.localizedDescription
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        running = false
    }

    // MARK: HTTP

    private func accept(_ conn: NWConnection) {
        conn.start(queue: .global(qos: .utility))
        receive(conn, buffer: Data())
    }

    private nonisolated func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, err in
            guard let self else { conn.cancel(); return }
            var buf = buffer
            if let data { buf.append(data) }
            if let req = HTTPRequest.parse(buf) {
                Task { @MainActor in
                    let resp = await self.handle(req)
                    conn.send(content: resp, completion: .contentProcessed { _ in conn.cancel() })
                }
            } else if done || err != nil || buf.count > 8 << 20 {
                conn.cancel()
            } else {
                self.receive(conn, buffer: buf)
            }
        }
    }

    private func handle(_ req: HTTPRequest) async -> Data {
        // Refuse browser-originated requests so a web page can't talk to the debugger (DNS rebinding / CSRF).
        let host = (req.headers["host"] ?? "").split(separator: ":").first.map(String.init) ?? ""
        guard req.headers["origin"] == nil, ["127.0.0.1", "localhost", "[::1]", ""].contains(host) else {
            return Self.response(403, ["error": "forbidden"])
        }
        let path = req.path.split(separator: "?").first.map(String.init) ?? req.path

        switch (req.method, path) {
        case ("GET", "/"), ("GET", "/health"):
            return Self.response(200, ["ok": true, "name": "rn-devtools", "mcp": mcpURL, "tools": Self.tools.map { $0.name }])
        case ("POST", "/mcp"):
            return await handleMCP(req.body)
        case ("GET", _) where path.hasPrefix("/api/"):
            let name = String(path.dropFirst(5))
            guard Self.tools.contains(where: { $0.name == name }) else { return Self.response(404, ["error": "unknown tool"]) }
            var args: [String: Any] = [:]
            for (k, v) in req.query { args[k] = v }
            let result = await call(name, args)
            return Self.response(result.isError ? 400 : 200, ["result": result.text])
        case ("DELETE", "/mcp"), ("GET", "/mcp"):
            return Self.raw(405, "text/plain", Data("Method Not Allowed".utf8))
        default:
            return Self.response(404, ["error": "not found"])
        }
    }

    // MARK: MCP

    private func handleMCP(_ body: Data) async -> Data {
        guard let msg = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return Self.response(400, ["jsonrpc": "2.0", "error": ["code": -32700, "message": "parse error"]])
        }
        let id = msg["id"]
        let method = msg["method"] as? String ?? ""
        let params = msg["params"] as? [String: Any] ?? [:]
        // Notifications carry no id and get no body.
        guard let id else { return Self.raw(202, "text/plain", Data()) }

        func ok(_ result: Any) -> Data { Self.response(200, ["jsonrpc": "2.0", "id": id, "result": result]) }
        func fail(_ code: Int, _ m: String) -> Data {
            Self.response(200, ["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": m]])
        }

        switch method {
        case "initialize":
            return ok([
                "protocolVersion": (params["protocolVersion"] as? String) ?? "2025-03-26",
                "capabilities": ["tools": [String: Any]()],
                "serverInfo": ["name": "rn-devtools", "version": "0.1.0"],
                "instructions": "Reads live data from a React Native app via RN DevTools: network requests, state stores (Zustand/Redux), React Navigation, React Query and console logs. Start with `status`.",
            ])
        case "ping":
            return ok([String: Any]())
        case "tools/list":
            return ok(["tools": Self.tools.map { ["name": $0.name, "description": $0.description, "inputSchema": $0.schema] }])
        case "tools/call":
            guard let name = params["name"] as? String, Self.tools.contains(where: { $0.name == name }) else {
                return fail(-32602, "unknown tool")
            }
            let r = await call(name, params["arguments"] as? [String: Any] ?? [:])
            return ok(["content": [["type": "text", "text": r.text]], "isError": r.isError])
        default:
            return fail(-32601, "method not found: \(method)")
        }
    }

    // MARK: Tools

    struct Tool {
        let name: String
        let description: String
        let schema: [String: Any]
    }

    private static func schema(_ props: [String: (String, String)] = [:], required: [String] = []) -> [String: Any] {
        var p: [String: Any] = [:]
        for (k, v) in props { p[k] = ["type": v.0, "description": v.1] }
        return ["type": "object", "properties": p, "required": required]
    }

    static let tools: [Tool] = [
        Tool(name: "status", description: "Connection state, current target, and which stores are registered. Call this first.", schema: schema()),
        Tool(name: "list_requests", description: "Network requests (newest last). Filter by url substring, method, status class or errors only.",
             schema: schema(["url": ("string", "substring of the URL"), "method": ("string", "HTTP method"),
                             "status": ("string", "exact status (404) or class (4xx, 5xx)"),
                             "failed": ("boolean", "only failed requests (error or status >= 400)"),
                             "limit": ("integer", "max rows, default 50")])),
        Tool(name: "get_request", description: "Full detail of one request: headers, request body and, when available, the response body.",
             schema: schema(["id": ("string", "id from list_requests"), "include_response_body": ("boolean", "default true"),
                             "max_chars": ("integer", "truncate bodies, default 20000")], required: ["id"])),
        Tool(name: "list_stores", description: "Registered state stores (Zustand, Redux, navigation, react-query).", schema: schema()),
        Tool(name: "get_state", description: "Current state of a store. Optional dotted path (e.g. user.profile.0.name) selects a subtree.",
             schema: schema(["store": ("string", "store id"), "path": ("string", "dotted path"),
                             "max_chars": ("integer", "truncate output, default 20000")], required: ["store"])),
        Tool(name: "get_state_history", description: "Recent state updates (action names) for a store, newest first; `index` 0 = newest (usable as from/to in get_state_diff).",
             schema: schema(["store": ("string", "store id"), "limit": ("integer", "default 20")], required: ["store"])),
        Tool(name: "get_state_diff", description: "Read-only structural diff between two states of a store. Entries are {path (dotted), pathParts (array, unambiguous for keys containing dots), kind: added|removed|changed, before, after}; a missing key is omitted, null is null. History indexes count from 0 = newest recorded state (see get_state_history for times/actions). Values under secret-looking keys are redacted.",
             schema: schema(["store": ("string", "store id"),
                             "from": ("string", "history index, 'previous' (second newest entry) or 'current'; default 'previous'"),
                             "to": ("string", "history index or 'current'; default 'current'"),
                             "limit": ("integer", "max entries, default 100, max 500")], required: ["store"])),
        Tool(name: "get_navigation", description: "Raw React Navigation state (routes, params, focused index). Requires navigationAdapter to be registered.", schema: schema()),
        Tool(name: "get_react_query", description: "React Query cache (queries and mutations). Optional text filter on the query key.",
             schema: schema(["filter": ("string", "substring of the query key/hash"), "max_chars": ("integer", "default 20000")])),
        Tool(name: "get_performance", description: "JS heap usage over time plus JS FPS and event-loop lag (the latter needs performanceAdapter registered). Use to find jank and memory growth.",
             schema: schema(["limit": ("integer", "last N samples, default 30")])),
        Tool(name: "get_component_tree", description: "React component tree (needs reactAdapter registered). Nested by default, or a flat list with parent ids. Filter by name substring (matches keep their ancestors). Each node has id (use with get_component_props), name, key and renders (since last reset).",
             schema: schema(["filter": ("string", "component name substring"), "depth": ("integer", "max depth, default 12"),
                             "limit": ("integer", "max nodes, default 200, max 500"), "flat": ("boolean", "flat list instead of nested, default false")])),
        Tool(name: "get_component_props", description: "Props, state, hooks, context and source of one component by id (from get_component_tree) or name. Also selects it in the Components tab. Secret-looking keys are redacted.",
             schema: schema(["id": ("integer", "node id"), "name": ("string", "component name (exact match preferred, else substring)")])),
        Tool(name: "get_render_stats", description: "Re-render counts per component with mean/max self render time (when React profiling is available) and the last reason (props: keys | state | hooks | context | parent). Use to find unnecessary re-renders.",
             schema: schema(["sortBy": ("string", "window | count | last | mean | max, default window"), "filter": ("string", "name substring"),
                             "limit": ("integer", "default 25, max 200")])),
        Tool(name: "get_console", description: "Console logs from the app.",
             schema: schema(["level": ("string", "log | info | warn | error | debug"), "search": ("string", "substring"),
                             "limit": ("integer", "last N lines, default 100")])),
        Tool(name: "explain_error", description: "Read-only debugging bundle for a console error: stack, nearby console lines, failed/in-flight/recent network requests, current route, React Query errors and recent state actions. Defaults to the newest error. Secrets are redacted.",
             schema: schema(["errorIndex": ("integer", "0 = newest error (default), 1 = the one before, ... among matches"),
                             "messageContains": ("string", "only errors whose text contains this (case-insensitive)"),
                             "windowSeconds": ("integer", "network correlation window around the error, default 10, 1-60"),
                             "nearbySeconds": ("integer", "console correlation window, default 5, 0-30")])),
        Tool(name: "get_frame_timings", description: "Frame timings from the last Performance-tab frame recording (RN Fusebox Tracing; stable in RN 0.89): summary stats plus the worst frames. No images; use get_frame_screenshot for one frame.",
             schema: schema(["worst": ("integer", "number of slowest frames to return, default 20, 1-200")])),
        Tool(name: "get_frame_screenshot", description: "Base64 screenshot captured for one frame of the last recording (seq from get_frame_timings). Returns the nearest earlier screenshot if that frame has none; downscales to JPEG if the encoded size exceeds 1 MB.",
             schema: schema(["seq": ("integer", "frame sequence id")], required: ["seq"])),
        Tool(name: "start_frame_recording", description: "WRITE: start recording frame timings and screenshots (adds overhead; auto-stops after 60 s). Disabled unless the user enabled writes in the Agent menu.",
             schema: schema()),
        Tool(name: "stop_frame_recording", description: "WRITE: stop the frame recording and collect results (can take a few seconds), then read them with get_frame_timings. Disabled unless the user enabled writes in the Agent menu.",
             schema: schema()),
        Tool(name: "set_state_path", description: "WRITE: set one value in a store. Disabled unless the user enabled writes in the Agent menu.",
             schema: schema(["store": ("string", "store id"), "path": ("string", "dotted path"), "value_json": ("string", "JSON value")],
                            required: ["store", "path", "value_json"])),
    ]

    private struct Result { let text: String; var isError = false }

    private func call(_ name: String, _ a: [String: Any]) async -> Result {
        calls += 1
        guard let model else { return Result(text: "app not ready", isError: true) }
        func str(_ k: String) -> String? { (a[k] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (a[k] as? NSNumber)?.stringValue }
        func int(_ k: String, _ d: Int) -> Int { (a[k] as? Int) ?? Int(str(k) ?? "") ?? d }
        func bool(_ k: String, _ d: Bool) -> Bool {
            if let b = a[k] as? Bool { return b }
            if let s = str(k) { return ["true", "1", "yes"].contains(s.lowercased()) }
            return d
        }
        let maxChars = max(1000, int("max_chars", 20000))

        switch name {
        case "status":
            return json([
                "connected": model.connected, "status": model.status, "metro": model.metroURL,
                "target": model.activeTargetID ?? "",
                "stores": model.stores.map { ["id": $0.id, "library": $0.library, "writable": $0.writable] },
                "requestCount": model.requests.count, "consoleCount": model.console.count,
                "writesEnabled": allowWrites,
            ])

        case "list_requests":
            let status = str("status")?.lowercased()
            var rows = model.requests.filter { r in
                if let u = str("url"), !r.url.localizedCaseInsensitiveContains(u) { return false }
                if let m = str("method"), r.method.caseInsensitiveCompare(m) != .orderedSame { return false }
                if let s = status {
                    guard let c = r.status else { return false }
                    if s.hasSuffix("xx") { if "\(c / 100)" != String(s.prefix(1)) { return false } }
                    else if "\(c)" != s { return false }
                }
                if bool("failed", false), !(r.error != nil || (r.status ?? 0) >= 400) { return false }
                return true
            }
            let total = rows.count
            rows = Array(rows.suffix(int("limit", 50)))
            return json(["total": total, "requests": rows.map(summary)])

        case "get_request":
            guard let id = str("id"), let r = model.request(id: id) else { return Result(text: "request not found", isError: true) }
            var d = summary(r)
            d["requestHeaders"] = parse(r.requestHeadersJson)
            d["responseHeaders"] = parse(r.responseHeadersJson)
            if let b = r.requestBody { d["requestBody"] = clip(b, maxChars) }
            if bool("include_response_body", true), r.finishedAt != nil {
                d["responseBody"] = clip(await model.fetchBody(for: r), maxChars)
            }
            return json(d)

        case "list_stores":
            return json(model.stores.map { ["id": $0.id, "library": $0.library, "writable": $0.writable] })

        case "get_state":
            guard let store = str("store"), model.stateByStore[store] != nil else { return Result(text: "unknown store; see list_stores", isError: true) }
            var v: Any? = model.parsedState(store)
            if let p = str("path"), !p.isEmpty {
                for part in p.split(separator: ".").map(String.init) {
                    if let d = v as? [String: Any] { v = d[part] }
                    else if let arr = v as? [Any], let i = Int(part), arr.indices.contains(i) { v = arr[i] }
                    else { return Result(text: "path not found at '\(part)'", isError: true) }
                }
            }
            return Result(text: clip(pretty(v ?? NSNull()), maxChars))

        case "get_state_history":
            guard let store = str("store") else { return Result(text: "store required", isError: true) }
            let h = model.history(for: store).prefix(max(1, min(int("limit", 20), 100)))
            return json(h.enumerated().map { ["index": $0.offset, "time": ISO8601DateFormatter().string(from: $0.element.date), "action": $0.element.action ?? "", "bytes": $0.element.stateJSON.utf8.count] as [String: Any] })

        case "get_state_diff":
            guard let store = str("store"), model.stateByStore[store] != nil else { return Result(text: "unknown store; see list_stores", isError: true) }
            let hist = model.history(for: store)
            func source(_ k: String, _ def: String) -> (DiffSource, String)? {
                let v = (str(k) ?? def).lowercased()
                if v == "current" { return (.live, "current") }
                let idx = v == "previous" ? 1 : Int(v)
                guard let i = idx, hist.indices.contains(i) else { return nil }
                return (.history(hist[i].id), "history[\(i)] \(ISO8601DateFormatter().string(from: hist[i].date)) \(hist[i].action ?? "")")
            }
            guard let from = source("from", "previous") else {
                return Result(text: "'from' must be 'current', 'previous' or a history index 0..<\(hist.count)", isError: true)
            }
            guard let to = source("to", "current") else {
                return Result(text: "'to' must be 'current' or a history index 0..<\(hist.count)", isError: true)
            }
            guard let r = await model.stateDiff(store: store, from: from.0, to: to.0) else { return Result(text: "state not available", isError: true) }
            let limit = min(500, max(1, int("limit", 100)))
            let byteCap = 50_000
            var bytes = 0
            var items: [[String: Any]] = []
            var capped = false
            for e in r.entries {
                if items.count >= limit { capped = true; break }
                let secret = e.path.contains(where: Self.isSensitive)
                func val(_ v: Any?) -> Any {
                    guard let v else { return NSNull() }
                    if secret { return "[REDACTED]" }
                    let red = redact(v)
                    let t = StateDiff.text(red, limit: 400)
                    return t.hasSuffix("…") ? t : red
                }
                var item: [String: Any] = ["path": e.path.joined(separator: "."), "pathParts": e.path, "kind": e.kind.rawValue]
                if e.kind != .added { item["before"] = val(e.before) }
                if e.kind != .removed { item["after"] = val(e.after) }
                let size = (try? JSONSerialization.data(withJSONObject: item, options: [.fragmentsAllowed]))?.count ?? 200
                if bytes + size > byteCap { capped = true; break }
                bytes += size
                items.append(item)
            }
            return json(["store": store, "from": from.1, "to": to.1, "total": r.entries.count, "returned": items.count,
                         "truncated": r.truncated || capped, "changes": items])

        case "get_navigation":
            guard let raw = model.parsedState("navigation") else { return Result(text: "navigation store not registered", isError: true) }
            return Result(text: clip(pretty(raw), maxChars))

        case "get_react_query":
            guard let raw = model.parsedState("react-query") else { return Result(text: "react-query store not registered", isError: true) }
            var v = raw
            if let f = str("filter")?.lowercased(), var d = raw as? [String: Any], let qs = d["queries"] as? [[String: Any]] {
                d["queries"] = qs.filter { pretty($0["queryKey"] ?? "").lowercased().contains(f) || (($0["hash"] as? String)?.lowercased().contains(f) ?? false) }
                v = d
            }
            return Result(text: clip(pretty(v), maxChars))

        case "get_performance":
            let n = int("limit", 30)
            let heap = model.heap.suffix(n).map { ["time": ISO8601DateFormatter().string(from: $0.date), "usedMB": ($0.used / 1_048_576 * 10).rounded() / 10, "totalMB": ($0.total / 1_048_576 * 10).rounded() / 10] as [String: Any] }
            var out: [String: Any] = ["heap": heap]
            if let root = model.parsedState("performance") as? [String: Any], let s = root["samples"] as? [[String: Any]] {
                let tail = Array(s.suffix(n))
                out["js"] = tail
                let fps = tail.compactMap { ($0["fps"] as? NSNumber)?.doubleValue }
                let lag = tail.compactMap { ($0["lagMs"] as? NSNumber)?.doubleValue }
                if !fps.isEmpty { out["summary"] = ["avgFps": (fps.reduce(0, +) / Double(fps.count)).rounded(), "minFps": fps.min()!, "maxLagMs": lag.max() ?? 0] }
            } else {
                out["note"] = "performanceAdapter not registered; only heap is available"
            }
            return json(out)

        case "get_component_tree":
            guard model.stores.contains(where: { $0.id == "react-tree" }) else { return Result(text: "react-tree store not registered; call reactAdapter() in the app", isError: true) }
            guard let s = await model.pullReactTree(), let raw = s["nodes"] as? [[String: Any]] else { return Result(text: "component tree unavailable", isError: true) }
            let maxDepth = int("depth", 12)
            let limit = min(500, max(1, int("limit", 200)))
            var parentOf: [Int: Int] = [:]
            for n in raw { if let id = (n["id"] as? NSNumber)?.intValue { parentOf[id] = (n["parent"] as? NSNumber)?.intValue ?? -1 } }
            var keep: Set<Int>?
            if let f = str("filter")?.lowercased() {
                var k = Set<Int>()
                for n in raw where ((n["name"] as? String)?.lowercased().contains(f) ?? false) {
                    var cur = (n["id"] as? NSNumber)?.intValue ?? -1
                    while cur >= 0, !k.contains(cur) { k.insert(cur); cur = parentOf[cur] ?? -1 }
                }
                keep = k
            }
            var picked: [[String: Any]] = []
            for n in raw {
                guard let id = (n["id"] as? NSNumber)?.intValue, ((n["depth"] as? NSNumber)?.intValue ?? 0) <= maxDepth, keep?.contains(id) ?? true else { continue }
                if picked.count >= limit { break }
                var d: [String: Any] = ["id": id, "name": n["name"] ?? "?", "renders": n["renders"] ?? 0]
                if let k = n["key"] as? String { d["key"] = k }
                if bool("flat", false) { d["parent"] = n["parent"] ?? -1; d["depth"] = n["depth"] ?? 0 }
                picked.append(d)
            }
            let truncated = picked.count >= limit || (s["truncated"] as? Bool ?? false)
            if bool("flat", false) { return json(["total": raw.count, "returned": picked.count, "truncated": truncated, "nodes": picked]) }
            let ids = Set(picked.compactMap { ($0["id"] as? NSNumber)?.intValue })
            var kids: [Int: [Int]] = [:], roots: [Int] = []
            for d in picked {
                guard let id = (d["id"] as? NSNumber)?.intValue else { continue }
                if let p = parentOf[id], p >= 0, ids.contains(p) { kids[p, default: []].append(id) } else { roots.append(id) }
            }
            let byID = Dictionary(picked.compactMap { d in (d["id"] as? NSNumber).map { ($0.intValue, d) } }, uniquingKeysWith: { a, _ in a })
            func nest(_ id: Int) -> [String: Any] {
                var d = byID[id] ?? [:]
                if let k = kids[id] { d["children"] = k.map(nest) }
                return d
            }
            return json(["total": raw.count, "returned": picked.count, "truncated": truncated, "tree": roots.map(nest)])

        case "get_component_props":
            guard model.stores.contains(where: { $0.id == "react-tree" }) else { return Result(text: "react-tree store not registered; call reactAdapter() in the app", isError: true) }
            var id: Int? = a["id"] != nil ? int("id", -1) : nil
            var note: String?
            if id == nil {
                guard let name = str("name") else { return Result(text: "id or name required", isError: true) }
                guard let s = await model.pullReactTree(), let raw = s["nodes"] as? [[String: Any]] else { return Result(text: "component tree unavailable", isError: true) }
                let exact = raw.filter { ($0["name"] as? String)?.lowercased() == name.lowercased() }
                let found = exact.isEmpty ? raw.filter { ($0["name"] as? String)?.localizedCaseInsensitiveContains(name) ?? false } : exact
                guard let first = found.first else { return Result(text: "no component matches '\(name)'", isError: true) }
                id = (first["id"] as? NSNumber)?.intValue
                if found.count > 1 { note = "\(found.count) components match; showing the first. Use get_component_tree for ids." }
            }
            await model.dispatch(store: "react-tree", actionJSON: #"{"type":"select","id":\#(id ?? -1)}"#)
            guard let s = await model.pullReactTree(), var sel = s["selected"] as? [String: Any] else { return Result(text: "component not found", isError: true) }
            if let note { sel["note"] = note }
            return Result(text: clip(pretty(redactComponent(sel)), maxChars))

        case "get_render_stats":
            guard model.stores.contains(where: { $0.id == "react-renders" }) else { return Result(text: "react-renders store not registered; call reactAdapter() in the app", isError: true) }
            guard let root = await model.pullState(store: "react-renders") as? [String: Any], var rows = root["rows"] as? [[String: Any]] else { return Result(text: "render stats unavailable", isError: true) }
            if let f = str("filter")?.lowercased() { rows = rows.filter { ($0["name"] as? String)?.lowercased().contains(f) ?? false } }
            let key = ["count": "count", "last": "lastMs", "mean": "meanMs", "max": "maxMs"][str("sortBy") ?? ""] ?? "windowCount"
            rows.sort { ((($0[key] as? NSNumber)?.doubleValue) ?? -1) > ((($1[key] as? NSNumber)?.doubleValue) ?? -1) }
            let n = min(200, max(1, int("limit", 25)))
            var out: [String: Any] = ["windowSeconds": root["window"] ?? 0, "totalRenders": root["totalRenders"] ?? 0, "commits": root["commits"] ?? 0,
                                      "profiling": root["profiling"] ?? false, "rows": Array(rows.prefix(n))]
            if root["profiling"] as? Bool != true { out["note"] = "timings unavailable (React not in profiling mode); counts and reasons are valid" }
            return json(out)

        case "get_console":
            let level = str("level")?.lowercased()
            let search = str("search")
            let lines = model.console.map(\.info).filter { l in
                if let level, l.level.lowercased() != level { return false }
                if let search, !l.text.localizedCaseInsensitiveContains(search) { return false }
                return true
            }.suffix(int("limit", 100))
            let sym = await symbolicatedStacks(lines.compactMap(\.stack), model: model)
            var next = 0
            return json(lines.map { l -> [String: Any] in
                var stack: Any = NSNull()
                var symbolicated = false
                if let raw = l.stack {
                    if let s = sym?[next], s.symbolicated { stack = safeText(s.text); symbolicated = true } else { stack = safeText(raw) }
                    next += 1
                }
                return ["level": l.level, "time": l.timestamp, "text": clip(l.text, 4000), "stack": stack, "symbolicated": symbolicated]
            })

        case "explain_error":
            return await explainError(model, errorIndex: int("errorIndex", 0), contains: str("messageContains"),
                                window: min(60, max(1, int("windowSeconds", 10))), nearby: min(30, max(0, int("nearbySeconds", 5))))
        case "get_frame_timings":
            guard let d = model.frameData else {
                return Result(text: "no frame recording yet. Record in the Performance tab, or call start_frame_recording then stop_frame_recording (needs 'Allow agent writes').", isError: true)
            }
            let n = min(200, max(1, int("worst", 20)))
            let t0 = d.frames.first?.startUs ?? 0
            let worst = d.frames.filter { !$0.idle }.sorted { $0.durationMs > $1.durationMs }.prefix(n).map { f -> [String: Any] in
                ["seq": f.seq, "durationMs": (f.durationMs * 100).rounded() / 100, "tSeconds": ((f.startUs - t0) / 10_000).rounded() / 100,
                 "hasScreenshot": f.hasScreenshot]
            }
            let st = d.stats
            var out: [String: Any] = [
                "summary": ["frames": st.frames, "idleFrames": st.idleFrames, "avgFps": (st.avgFps * 10).rounded() / 10,
                            "p50Ms": (st.p50 * 100).rounded() / 100, "p95Ms": (st.p95 * 100).rounded() / 100, "maxMs": (st.max * 100).rounded() / 100,
                            "jankyOver16_7ms": st.janky, "frozenOver33ms": st.frozen, "droppedEstimate": st.dropped,
                            "screenshots": d.shotSeqs.count, "dataLoss": d.dataLoss, "thinned": d.truncated],
                "worstFrames": worst,
            ]
            if let e = model.frameError { out["lastError"] = e }
            return json(out)

        case "get_frame_screenshot":
            guard model.frameData != nil else { return Result(text: "no frame recording yet", isError: true) }
            guard let raw = str("seq"), let seq = UInt64(raw) else { return Result(text: "seq (non-negative integer) required", isError: true) }
            guard let d = model.frameData, let f = d.frame(seq: seq) else { return Result(text: "unknown frame seq \(seq)", isError: true) }
            guard let shot = f.hasScreenshot ? seq : d.screenshotSeq(for: seq), let bytes = model.frameImages.bytes(shot) else {
                return Result(text: "no screenshots were captured in this recording", isError: true)
            }
            let limit = 1_048_576
            var out = bytes
            var mime = bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) ? "image/png" : "image/jpeg"
            var downscaled = false
            if (bytes.count + 2) / 3 * 4 > limit {
                guard let small = FrameImageStore.shrunk(bytes, maxEncodedBytes: limit) else {
                    return Result(text: "screenshot too large even after downscaling (limit \(limit) bytes encoded)", isError: true)
                }
                out = small; mime = "image/jpeg"; downscaled = true
            }
            return json(["seq": seq, "screenshotSeq": shot, "exact": shot == seq, "mime": mime, "bytes": out.count,
                         "downscaled": downscaled, "base64": out.base64EncodedString()])

        case "start_frame_recording":
            guard allowWrites else { return Result(text: "writes are disabled. Ask the user to enable 'Allow agent writes' in the Agent menu.", isError: true) }
            guard model.connected else { return Result(text: "not connected", isError: true) }
            if model.frameState != .idle { return Result(text: "a frame recording is already in progress", isError: true) }
            await model.startFrameRecording()
            if let e = model.frameError { return Result(text: e, isError: true) }
            return Result(text: "recording started (auto-stops after \(DevtoolsModel.maxFrameRecordingSeconds) s). Call stop_frame_recording when done.")

        case "stop_frame_recording":
            guard allowWrites else { return Result(text: "writes are disabled. Ask the user to enable 'Allow agent writes' in the Agent menu.", isError: true) }
            guard case .recording = model.frameState else { return Result(text: "no frame recording in progress", isError: true) }
            await model.stopFrameRecording()
            if let e = model.frameError { return Result(text: e, isError: true) }
            return Result(text: "stopped; \(model.frameData?.stats.frames ?? 0) frames collected. Read them with get_frame_timings.")

        case "set_state_path":
            guard allowWrites else { return Result(text: "writes are disabled. Ask the user to enable 'Allow agent writes' in the Agent menu.", isError: true) }
            guard let store = str("store"), let path = str("path"), let v = str("value_json") else { return Result(text: "store, path, value_json required", isError: true) }
            await model.setPath(store: store, path: path, valueJSON: v)
            if let e = model.lastError { return Result(text: e, isError: true) }
            return Result(text: "ok")

        default:
            return Result(text: "unknown tool", isError: true)
        }
    }

    // MARK: Helpers

    private func summary(_ r: NetworkEntryInfo) -> [String: Any] {
        var d: [String: Any] = ["id": r.id, "method": r.method, "url": r.url, "startedAt": r.startedAt]
        if let s = r.status { d["status"] = s }
        if let m = r.mimeType { d["mimeType"] = m }
        if let s = r.encodedSize { d["bytes"] = s }
        if let f = r.finishedAt { d["durationMs"] = Int((f - r.startedAt) * (f > 1e11 ? 1 : 1000)) }
        if let e = r.error { d["error"] = e }
        return d
    }

    private func parse(_ s: String) -> Any {
        (try? JSONSerialization.jsonObject(with: Data(s.utf8), options: .fragmentsAllowed)) ?? s
    }

    private func clip(_ s: String, _ n: Int) -> String {
        s.count > n ? String(s.prefix(n)) + "\n…[truncated \(s.count - n) chars; raise max_chars]" : s
    }

    private func pretty(_ v: Any) -> String {
        guard JSONSerialization.isValidJSONObject(v),
              let d = try? JSONSerialization.data(withJSONObject: v, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
              let s = String(data: d, encoding: .utf8) else { return "\(v)" }
        return s
    }

    private func json(_ v: Any) -> Result { Result(text: pretty(v)) }

    nonisolated static func response(_ code: Int, _ obj: Any) -> Data {
        let body = (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
        return raw(code, "application/json", body)
    }

    nonisolated static func raw(_ code: Int, _ type: String, _ body: Data) -> Data {
        let reason = [200: "OK", 202: "Accepted", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed"][code] ?? "OK"
        var out = Data("HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n".utf8)
        out.append(body)
        return out
    }

    /// Ready-to-paste client configuration.
    var mcpConfigJSON: String {
        #"{ "mcpServers": { "rn-devtools": { "type": "http", "url": "\#(mcpURL)" } } }"#
    }
    var claudeCommand: String { "claude mcp add --transport http rn-devtools \(mcpURL)" }
}

struct HTTPRequest {
    let method: String
    let path: String
    let headers: [String: String]
    let body: Data

    var query: [(String, String)] {
        guard let q = path.split(separator: "?", maxSplits: 1).dropFirst().first else { return [] }
        return q.split(separator: "&").map { pair in
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            let dec = { (s: String) in s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? s }
            return (dec(kv[0]), kv.count > 1 ? dec(kv[1]) : "")
        }
    }

    /// Returns nil until the whole request (head plus Content-Length bytes) has arrived.
    static func parse(_ data: Data) -> HTTPRequest? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)),
              let head = String(data: data[..<end.lowerBound], encoding: .utf8) else { return nil }
        var lines = head.components(separatedBy: "\r\n")
        let first = lines.removeFirst().split(separator: " ").map(String.init)
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines {
            if let i = l.firstIndex(of: ":") {
                headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let len = Int(headers["content-length"] ?? "") ?? 0
        let bodyStart = end.upperBound
        guard data.count - bodyStart >= len else { return nil }
        return HTTPRequest(method: first[0], path: first[1], headers: headers, body: data[bodyStart..<(bodyStart + len)])
    }
}

// MARK: explain_error
extension AgentServer {
    private static let sensitiveKey = try! NSRegularExpression(
        pattern: "authorization|cookie|token|api[-_]?key|apikey|password|passwd|secret|session[-_]?id", options: .caseInsensitive)
    private static let sensitiveText = try! NSRegularExpression(
        pattern: "(?i)((?:authorization|cookie|set-cookie|token|api[-_]?key|apikey|password|passwd|secret)[\"']?\\s*[:=]\\s*[\"']?)(?:Bearer\\s+|Basic\\s+)?[^\\s\"',;&}]+|(Bearer|Basic)\\s+[A-Za-z0-9._~+/=-]{8,}")
    /// Whole-value headers: everything up to the end of the line or closing quote is the secret.
    private static let sensitiveLine = try! NSRegularExpression(
        pattern: "(?i)((?:authorization|cookie|set-cookie)[\"']?\\s*[:=]\\s*[\"']?)[^\"'\\r\\n}]+")
    private static let sensitiveQuery = try! NSRegularExpression(
        pattern: "(?i)([?&](?:[^=&#\\s]*(?:token|secret|password|passwd|api[-_]?key|apikey|authorization|session[-_]?id|sig|key))=)[^&#\\s]*")
    private static let urlCreds = try! NSRegularExpression(pattern: "(://)[^/@\\s]+@")
    private static let outputCap = 100_000
    private static let textCap = 4000

    private static func isSensitive(_ key: String) -> Bool {
        sensitiveKey.firstMatch(in: key, range: NSRange(key.startIndex..., in: key)) != nil
    }

    /// Masks secret-looking `key=value` / `Bearer x` fragments and caps length.
    private func safeText(_ s: String) -> String {
        // Bound the regex work on huge messages.
        var t = s.count > 16_000 ? String(s.prefix(16_000)) : s
        var r = NSRange(t.startIndex..., in: t)
        t = Self.sensitiveLine.stringByReplacingMatches(in: t, range: r, withTemplate: "$1[REDACTED]")
        r = NSRange(t.startIndex..., in: t)
        t = Self.sensitiveText.stringByReplacingMatches(in: t, range: r, withTemplate: "$1$2 [REDACTED]")
        return t.count > Self.textCap ? String(t.prefix(Self.textCap)) + "…[truncated]" : t
    }

    private func safeURL(_ s: String) -> String {
        var raw = Self.urlCreds.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        raw = Self.sensitiveQuery.stringByReplacingMatches(in: raw, range: NSRange(raw.startIndex..., in: raw), withTemplate: "$1[REDACTED]")
        guard var c = URLComponents(string: raw), let items = c.queryItems, !items.isEmpty else { return safeText(raw) }
        c.queryItems = items.map { Self.isSensitive($0.name) ? URLQueryItem(name: $0.name, value: "[REDACTED]") : $0 }
        c.user = nil; c.password = nil
        return safeText((c.string ?? s).replacingOccurrences(of: "%5BREDACTED%5D", with: "[REDACTED]"))
    }

    /// Recursively redacts values under sensitive keys and caps strings.
    private func redact(_ v: Any) -> Any {
        if let d = v as? [String: Any] {
            return d.reduce(into: [String: Any]()) { $0[$1.key] = Self.isSensitive($1.key) ? "[REDACTED]" : redact($1.value) }
        }
        if let a = v as? [Any] { return a.map(redact) }
        if let s = v as? String { return safeText(s) }
        return v
    }

    private static let tokenLike = try! NSRegularExpression(
        pattern: "eyJ[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]{5,}\\.[A-Za-z0-9_-]*|^[A-Za-z0-9+/=_-]{32,}$|(?i)(Bearer|Basic)\\s+[A-Za-z0-9._~+/=-]{8,}")

    /// Redacts like `redact`, and additionally masks token-like strings (JWT, Bearer, long base64-ish) at any depth.
    private func redactDeep(_ v: Any) -> Any {
        if let s = v as? String {
            let t = safeText(s)
            let range = NSRange(t.startIndex..., in: t)
            return Self.tokenLike.firstMatch(in: t, range: range) != nil ? "[REDACTED]" : t
        }
        if let d = v as? [String: Any] {
            return d.reduce(into: [String: Any]()) { $0[$1.key] = Self.isSensitive($1.key) ? "[REDACTED]" : redactDeep($1.value) }
        }
        if let a = v as? [Any] { return a.map(redactDeep) }
        return v
    }

    /// Hook and context entries are keyed by hook kind / context name, which decides whether the whole value is masked.
    private func redactComponent(_ sel: [String: Any]) -> [String: Any] {
        var out = redactDeep(sel) as? [String: Any] ?? [:]
        func entries(_ key: String, label: String) {
            guard let list = sel[key] as? [[String: Any]] else { return }
            out[key] = list.map { e -> [String: Any] in
                var e = e
                let name = e[label] as? String ?? ""
                e["value"] = Self.isSensitive(name) ? "[REDACTED]" : redactDeep(e["value"] ?? NSNull())
                return e
            }
        }
        entries("hooks", label: "kind")
        entries("context", label: "name")
        return out
    }

    /// CDP console timestamps are epoch milliseconds in Hermes; accept epoch seconds too.
    /// Anything smaller (0, monotonic clocks) has no wall-clock meaning and returns nil.
    private func epoch(_ ts: Double) -> Date? {
        if ts > 1e11 { return Date(timeIntervalSince1970: ts / 1000) }
        if ts > 1e9 { return Date(timeIntervalSince1970: ts) }
        return nil
    }

    private func iso(_ d: Date?) -> Any { d.map { ISO8601DateFormatter.string(from: $0, timeZone: .current, formatOptions: [.withInternetDateTime, .withFractionalSeconds]) } ?? NSNull() }

    /// Symbolicates stacks in one batch, giving up after ~2s (callers then keep the raw stacks).
    private func symbolicatedStacks(_ stacks: [String], model: DevtoolsModel) async -> [SymbolicatedStack]? {
        guard !stacks.isEmpty else { return nil }
        let metro = model.metroURL, root = sources?.root, sym = model.symbolicator
        return await withDeadline(2) { await sym.symbolicate(stacks, metroURL: metro, projectRoot: root) }
    }

    private func explainError(_ model: DevtoolsModel, errorIndex: Int, contains: String?, window: Int, nearby: Int) async -> Result {
        let lines = model.console
        let errors = lines.indices.reversed().filter { i in
            let l = lines[i].info
            guard l.level.lowercased() == "error" else { return false }
            if let c = contains { return l.text.localizedCaseInsensitiveContains(c) }
            return true
        }
        guard !errors.isEmpty else {
            return json(["found": false, "error": NSNull(), "matchCount": 0,
                         "message": contains.map { "no error-level console line contains '\($0)'" } ?? "no error-level console lines captured",
                         "consoleCount": lines.count])
        }
        guard errorIndex >= 0, errorIndex < errors.count else {
            return Result(text: "errorIndex \(errorIndex) out of range; \(errors.count) matching error(s), valid 0...\(errors.count - 1)", isError: true)
        }
        let at = errors[errorIndex]
        let err = lines[at].info
        let errTime = epoch(err.timestamp)
        var notes: [String] = []
        var truncated = false

        // Console: by time when timestamps are wall-clock, else by position (±10 lines).
        var near: [ConsoleLine] = []
        if let t0 = errTime {
            near = lines.enumerated().filter { i, l in
                guard i != at, let t = epoch(l.info.timestamp) else { return false }
                return abs(t.timeIntervalSince(t0)) <= Double(nearby)
            }.sorted { abs(epoch($0.element.info.timestamp)!.timeIntervalSince(t0)) < abs(epoch($1.element.info.timestamp)!.timeIntervalSince(t0)) }
             .prefix(50).sorted { $0.offset < $1.offset }.map(\.element)
            if lines.enumerated().filter({ $0.offset != at && epoch($0.element.info.timestamp) != nil
                && abs(epoch($0.element.info.timestamp)!.timeIntervalSince(t0)) <= Double(nearby) }).count > 50 { truncated = true }
        } else {
            near = (max(0, at - 10)..<min(lines.count, at + 11)).filter { $0 != at }.map { lines[$0] }
            notes.append("console timestamp is not wall-clock; nearbyConsole uses the 10 lines before/after, and network is correlated to the current time instead of the error time")
        }
        let nearbyOut: [[String: Any]] = near.map {
            ["timestamp": iso(epoch($0.info.timestamp)), "level": $0.info.level, "text": safeText($0.info.text)]
        }

        // Network: seenAt is the local arrival Date; console timestamps come from the device clock, so skew is assumed small.
        let anchor = errTime ?? Date()
        func state(_ r: NetworkEntryInfo) -> String {
            if r.error != nil || (r.status ?? 0) >= 400 { return "failed" }
            return r.finishedAt == nil ? "in-flight" : "ok"
        }
        func rank(_ s: String) -> Int { s == "failed" ? 0 : (s == "in-flight" ? 1 : 2) }
        let inWindow = model.requests.compactMap { r -> (NetworkEntryInfo, Date, String)? in
            guard let seen = model.seenAt[r.id], abs(seen.timeIntervalSince(anchor)) <= Double(window) else { return nil }
            return (r, seen, state(r))
        }
        let picked = inWindow.sorted { a, b in
            rank(a.2) != rank(b.2) ? rank(a.2) < rank(b.2) : a.1 > b.1
        }.prefix(50).sorted { $0.1 < $1.1 }
        if inWindow.count > 50 { truncated = true }
        let net: [[String: Any]] = picked.map { r, seen, st in
            var d: [String: Any] = ["seenAt": iso(seen), "method": r.method, "url": safeURL(r.url),
                                    "status": r.status.map { Int($0) } as Any? ?? NSNull(), "state": st]
            if let e = r.error { d["error"] = safeText(e) }
            return d
        }

        var navigation: Any = NSNull()
        if var node = model.parsedState("navigation") as? [String: Any] {
            var path: [String] = []
            while let routes = node["routes"] as? [[String: Any]], !routes.isEmpty {
                let i = (node["index"] as? Int) ?? routes.count - 1
                let route = routes[routes.indices.contains(i) ? i : routes.count - 1]
                if let n = route["name"] as? String { path.append(n) }
                if let child = route["state"] as? [String: Any] { node = child; continue }
                navigation = ["name": route["name"] ?? NSNull(), "path": path.joined(separator: " > "),
                              "params": redact(route["params"] ?? NSNull())]
                break
            }
        } else {
            notes.append("navigation store not registered or not ready")
        }

        var rq: [[String: Any]] = []
        var rqTotal = 0
        if let root = model.parsedState("react-query") as? [String: Any], let qs = root["queries"] as? [[String: Any]] {
            let bad = qs.filter { ($0["status"] as? String) == "error" }
            rqTotal = bad.count
            rq = bad.prefix(25).map { q in
                let e = q["error"] as? [String: Any]
                return ["queryKey": redact(q["key"] ?? NSNull()), "hash": (q["hash"] as? String).map(safeText) as Any? ?? NSNull(),
                        "error": (e?["message"] as? String).map(safeText) as Any? ?? NSNull(),
                        "errorUpdatedAt": q["errorUpdatedAt"] ?? NSNull()]
            }
            if rqTotal > 25 { truncated = true }
        } else {
            notes.append("react-query store not registered")
        }

        let hist: [[String: Any]] = model.history.suffix(50).map {
            ["time": iso($0.date), "store": $0.store, "action": $0.action.map(safeText) as Any? ?? NSNull()]
        }
        if model.history.isEmpty { notes.append("no state history recorded") }
        notes.append("headers and bodies are omitted; use get_request for details (secrets are redacted in this output)")

        var stackText = err.stack
        var symbolicated = false
        if let raw = err.stack, let s = await symbolicatedStacks([raw], model: model)?.first, s.symbolicated {
            stackText = s.text
            symbolicated = true
        }
        var out: [String: Any] = [
            "found": true,
            "error": ["timestamp": iso(errTime), "message": safeText(err.text), "stack": stackText.map(safeText) as Any? ?? NSNull(),
                      "symbolicated": symbolicated] as [String: Any],
            "matchCount": errors.count, "errorIndex": errorIndex,
            "nearbyConsole": nearbyOut, "network": net, "navigation": navigation,
            "reactQueryErrors": rq, "stateHistory": hist,
            "windowSeconds": window, "nearbySeconds": nearby, "truncated": truncated, "notes": notes,
        ]
        func size(_ o: [String: Any]) -> Int {
            JSONSerialization.isValidJSONObject(o) ? ((try? JSONSerialization.data(withJSONObject: o))?.count ?? 0) : 0
        }
        // Halve the arrays until the payload fits the cap.
        while size(out) > Self.outputCap {
            out["truncated"] = true
            var shrunk = false
            for k in ["nearbyConsole", "network", "stateHistory", "reactQueryErrors"] {
                if var a = out[k] as? [[String: Any]], !a.isEmpty { a.removeLast((a.count + 1) / 2); out[k] = a; shrunk = true }
            }
            if !shrunk { out["navigation"] = NSNull(); out["notes"] = ["output truncated to fit 100 KB"]; break }
        }
        return json(out)
    }
}
