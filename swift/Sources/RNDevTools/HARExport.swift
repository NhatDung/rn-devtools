import Foundation
import RndtCore

/// Pure HAR 1.2 encoder; unknown numeric values are -1 as the spec allows.
enum HARExport {
    struct Item: Sendable {
        let entry: NetworkEntryInfo
        /// Wall-clock arrival time; CDP timestamps are monotonic, so they can't produce a real date.
        let wallClock: Date
        /// Raw `getResponseBody` payload (`{"body","base64Encoded"}`), or nil when bodies are not exported.
        let rawBody: String?
    }

    static func encode(_ items: [Item], creatorVersion: String = "1.0") throws -> Data {
        let log: [String: Any] = [
            "version": "1.2",
            "creator": ["name": "RNDevTools", "version": creatorVersion],
            "entries": items.map(entry),
        ]
        return try JSONSerialization.data(
            withJSONObject: ["log": log], options: [.sortedKeys, .withoutEscapingSlashes])
    }

    static func entry(_ item: Item) -> [String: Any] {
        let e = item.entry
        let timeMs: Double = e.finishedAt.map { max(0, ($0 - e.startedAt) * 1000) } ?? 0
        let reqHeaders = headers(e.requestHeadersJson)
        let resHeaders = headers(e.responseHeadersJson)
        let mime = e.mimeType ?? ""

        var request: [String: Any] = [
            "method": e.method,
            "url": e.url,
            "httpVersion": "unknown",
            "cookies": [Any](),
            "headers": reqHeaders,
            "queryString": queryString(e.url),
            "headersSize": -1,
            "bodySize": e.requestBody.map { $0.utf8.count } ?? 0,
        ]
        if let body = e.requestBody {
            let type = reqHeaders.first { ($0["name"] as? String)?.lowercased() == "content-type" }?["value"] as? String
            request["postData"] = ["mimeType": type ?? "", "text": body]
        }

        var content: [String: Any] = ["size": -1, "mimeType": mime]
        var comment: String?
        if let raw = item.rawBody, let body = decodeBody(raw) {
            content["text"] = body.text
            content["size"] = body.size
            if body.base64 { content["encoding"] = "base64" }
        }
        if let err = e.error {
            comment = "Request failed: \(err)"
        } else if e.status == nil {
            comment = "Request pending"
        }

        let response: [String: Any] = [
            "status": Int(e.status ?? 0),
            "statusText": "",
            "httpVersion": "unknown",
            "cookies": [Any](),
            "headers": resHeaders,
            "content": content,
            "redirectURL": "",
            "headersSize": -1,
            "bodySize": e.encodedSize.map { Int($0) } ?? -1,
        ]

        let known = timeMs >= 0
        var out: [String: Any] = [
            "startedDateTime": iso.string(from: item.wallClock),
            "time": timeMs,
            "request": request,
            "response": response,
            "cache": [String: Any](),
            "timings": ["send": 0, "wait": known ? timeMs : 0, "receive": 0],
        ]
        if let comment { out["comment"] = comment }
        return out
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    static func headers(_ json: String) -> [[String: Any]] {
        guard let d = json.data(using: .utf8),
              let h = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return [] }
        return h.sorted { $0.key.lowercased() < $1.key.lowercased() }.flatMap { k, v -> [[String: Any]] in
            if let arr = v as? [Any] { return arr.map { ["name": k, "value": "\($0)"] } }
            return [["name": k, "value": "\(v)"]]
        }
    }

    static func queryString(_ url: String) -> [[String: String]] {
        guard let items = URLComponents(string: url)?.queryItems else { return [] }
        return items.map { ["name": $0.name, "value": $0.value ?? ""] }
    }

    private static func decodeBody(_ raw: String) -> (text: String, size: Int, base64: Bool)? {
        guard let d = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let body = obj["body"] as? String else { return nil }
        if (obj["base64Encoded"] as? Bool) == true {
            return (body, Data(base64Encoded: body)?.count ?? -1, true)
        }
        return (body, body.utf8.count, false)
    }
}
