import Foundation
import Observation

struct ScreenSource: Hashable {
    let name: String
    /// File that implements the screen component (falls back to the declaring file).
    let file: String
    let line: Int
    let component: String?
    /// File that declares the `<X.Screen name="...">` entry.
    let declaredIn: String
    let declaredLine: Int
}

/// Best-effort static index from route name to source file, built by scanning `*.Screen` declarations.
@MainActor
@Observable
final class SourceIndex {
    private(set) var root: URL?
    private(set) var screens: [String: [ScreenSource]] = [:]
    private(set) var byDeclFile: [String: [ScreenSource]] = [:]
    @ObservationIgnored private var importCache: [String: [String]] = [:]
    private(set) var scanning = false

    private static let key = "rndt.projectRoot"

    init() {
        if let p = UserDefaults.standard.string(forKey: Self.key), FileManager.default.fileExists(atPath: p) {
            setRoot(URL(fileURLWithPath: p))
        }
    }

    func setRoot(_ url: URL) {
        root = url
        UserDefaults.standard.set(url.path, forKey: Self.key)
        rescan()
    }

    func rescan() {
        guard let root else { return }
        scanning = true
        Task.detached(priority: .utility) {
            let result = SourceScanner.scan(root: root)
            await MainActor.run {
                self.screens = result
                self.byDeclFile = Dictionary(grouping: result.values.flatMap { $0 }, by: \.declaredIn)
                self.importCache = [:]
                self.scanning = false
            }
        }
    }

    func sources(for route: String) -> [ScreenSource] { screens[route] ?? [] }

    struct Level { let name: String; let siblings: [String] }
    struct Resolution { let sources: [ScreenSource]; let exact: Bool }

    /// Resolves the focused route using the registered navigator tree: each level must be declared in the
    /// navigator that its parent screen renders, and the navigator's route names must match its declarations.
    func resolve(path levels: [Level]) -> Resolution {
        var frontier: [ScreenSource] = []
        var exact = true
        for (i, lv) in levels.enumerated() {
            var next: [ScreenSource] = []
            if i > 0 {
                for p in frontier {
                    for f in navigatorFiles(from: p.file) {
                        next += (byDeclFile[f] ?? []).filter { $0.name == lv.name }
                    }
                }
            }
            if next.isEmpty {
                if i > 0 { exact = false }
                next = screens[lv.name] ?? []
            }
            frontier = bestMatches(next, lv.siblings)
            if frontier.isEmpty { return Resolution(sources: [], exact: false) }
        }
        return Resolution(sources: frontier, exact: exact)
    }

    /// Keeps candidates whose declaring navigator file declares the most of the expected sibling routes.
    private func bestMatches(_ list: [ScreenSource], _ siblings: [String]) -> [ScreenSource] {
        var seen = Set<ScreenSource>()
        let unique = list.filter { seen.insert($0).inserted }
        guard !siblings.isEmpty else { return unique }
        let scored = unique.map { c -> (ScreenSource, Int) in
            let names = Set((byDeclFile[c.declaredIn] ?? []).map(\.name))
            return (c, siblings.filter(names.contains).count)
        }
        let best = scored.map(\.1).max() ?? 0
        return scored.filter { $0.1 == best }.map(\.0)
    }

    /// The file itself plus files it imports (two hops), where a rendered navigator's screens may be declared.
    private func navigatorFiles(from file: String) -> [String] {
        var seen: Set<String> = [file], layer = [file]
        for _ in 0..<2 {
            var nextLayer: [String] = []
            for f in layer {
                for i in imports(of: f) where seen.insert(i).inserted { nextLayer.append(i) }
            }
            layer = nextLayer
        }
        return Array(seen)
    }

    private func imports(of file: String) -> [String] {
        if let c = importCache[file] { return c }
        let r = root.map { SourceScanner.importedFiles(of: file, root: $0) } ?? []
        importCache[file] = r
        return r
    }

    func relative(_ path: String) -> String {
        guard let root else { return path }
        return path.hasPrefix(root.path + "/") ? String(path.dropFirst(root.path.count + 1)) : path
    }
}

enum SourceScanner {
    private static let exts = ["tsx", "ts", "jsx", "js"]
    private static let skip: Set<String> = ["node_modules", "ios", "android", "build", ".git", "Pods", "__tests__"]

    static func scan(root: URL) -> [String: [ScreenSource]] {
        let fm = FileManager.default
        let base = fm.fileExists(atPath: root.appendingPathComponent("src").path) ? root.appendingPathComponent("src") : root
        var out: [String: [ScreenSource]] = [:]
        guard let en = fm.enumerator(at: base, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return out }
        for case let url as URL in en {
            if skip.contains(url.lastPathComponent) { en.skipDescendants(); continue }
            guard exts.contains(url.pathExtension), let text = try? String(contentsOf: url, encoding: .utf8),
                  text.contains(".Screen") else { continue }
            for (name, s) in declarations(in: text, file: url, root: root, base: base) {
                var list = out[name, default: []]
                if !list.contains(where: { $0.file == s.file && $0.component == s.component }) { list.append(s) }
                out[name] = list
            }
        }
        return out
    }

    private static let nameRe = try! NSRegularExpression(pattern: #"\bname=(?:"([^"]+)"|'([^']+)'|\{\s*["']([^"']+)["']\s*\})"#)
    private static let componentRe = try! NSRegularExpression(pattern: #"\bcomponent=\{\s*([A-Za-z_$][\w$.]*)\s*\}"#)
    private static let childRe = try! NSRegularExpression(pattern: #"<\s*([A-Z][\w$.]*)"#)
    private static let declRe = try! NSRegularExpression(pattern: #"<\s*[A-Za-z_$][\w$]*\.Screen\b"#)

    private static func declarations(in text: String, file: URL, root: URL, base: URL) -> [(String, ScreenSource)] {
        let ns = text as NSString
        let imports = parseImports(text)
        var result: [(String, ScreenSource)] = []
        for m in declRe.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            // The element is cut at the next sibling Screen so props are not mixed up.
            let start = m.range.location + m.range.length
            let window = NSRange(location: start, length: min(900, ns.length - start))
            var chunk = ns.substring(with: window)
            if let next = declRe.firstMatch(in: chunk, range: NSRange(location: 0, length: (chunk as NSString).length)) {
                chunk = (chunk as NSString).substring(to: next.range.location)
            }
            let cs = chunk as NSString
            guard let nm = nameRe.firstMatch(in: chunk, range: NSRange(location: 0, length: cs.length)) else { continue }
            let name = (1...3).compactMap { nm.range(at: $0).location != NSNotFound ? cs.substring(with: nm.range(at: $0)) : nil }.first ?? ""

            var component: String?
            if let c = componentRe.firstMatch(in: chunk, range: NSRange(location: 0, length: cs.length)) {
                component = cs.substring(with: c.range(at: 1))
            } else if let c = childRe.firstMatch(in: chunk, range: NSRange(location: 0, length: cs.length)) {
                component = cs.substring(with: c.range(at: 1))
            }
            let declLine = ns.substring(to: m.range.location).reduce(1) { $1 == "\n" ? $0 + 1 : $0 }
            var target = (file.path, declLine)
            if let comp = component, let spec = imports[comp.components(separatedBy: ".").first ?? comp],
               let resolved = resolve(spec, from: file, root: root, base: base) {
                target = (followBarrel(resolved, root: root, base: base), 1)
            }
            result.append((name, ScreenSource(name: name, file: target.0, line: target.1, component: component,
                                              declaredIn: file.path, declaredLine: declLine)))
        }
        return result
    }

    static func importedFiles(of path: String, root: URL) -> [String] {
        let fm = FileManager.default
        let base = fm.fileExists(atPath: root.appendingPathComponent("src").path) ? root.appendingPathComponent("src") : root
        guard let text = try? String(contentsOfFile: path, encoding: .utf8) else { return [] }
        let url = URL(fileURLWithPath: path)
        var out: [String] = []
        for spec in Set(parseImports(text).values) {
            if let r = resolve(spec, from: url, root: root, base: base) { out.append(followBarrel(r, root: root, base: base)) }
        }
        return out
    }

    /// Maps a local identifier to its import specifier.
    private static func parseImports(_ text: String) -> [String: String] {
        var map: [String: String] = [:]
        let re = try! NSRegularExpression(pattern: #"import\s+([\s\S]*?)\s+from\s+['"]([^'"]+)['"]"#)
        let ns = text as NSString
        for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
            let clause = ns.substring(with: m.range(at: 1)), spec = ns.substring(with: m.range(at: 2))
            var rest = clause
            if let open = clause.firstIndex(of: "{"), let close = clause.firstIndex(of: "}") {
                for part in clause[clause.index(after: open)..<close].split(separator: ",") {
                    let names = part.split(separator: " ").map(String.init).filter { $0 != "as" && $0 != "type" }
                    if let local = names.last { map[local] = spec }
                }
                rest = String(clause[..<open])
            }
            let def = rest.trimmingCharacters(in: CharacterSet(charactersIn: ", \n"))
            if !def.isEmpty, !def.hasPrefix("*") { map[def] = spec }
        }
        return map
    }

    /// Follows `export { default } from './X'` style re-exports in index files to the real component file.
    private static func followBarrel(_ path: String, root: URL, base: URL) -> String {
        var current = path
        let re = try! NSRegularExpression(pattern: #"export\s+(?:\*|\{[^}]*\})\s+from\s+['"](\.[^'"]*)['"]"#)
        for _ in 0..<3 {
            let url = URL(fileURLWithPath: current)
            guard url.deletingPathExtension().lastPathComponent == "index",
                  let text = try? String(contentsOf: url, encoding: .utf8) else { break }
            let ns = text as NSString
            let hits = re.matches(in: text, range: NSRange(location: 0, length: ns.length))
            guard hits.count == 1, let next = resolve(ns.substring(with: hits[0].range(at: 1)), from: url, root: root, base: base) else { break }
            current = next
        }
        return current
    }

    private static func resolve(_ spec: String, from file: URL, root: URL, base: URL) -> String? {
        let candidates: [URL] = spec.hasPrefix(".")
            ? [file.deletingLastPathComponent().appendingPathComponent(spec)]
            : [base.appendingPathComponent(spec), root.appendingPathComponent(spec)]
        let fm = FileManager.default
        for c in candidates {
            for ext in [""] + exts.map { "." + $0 } {
                let p = c.path + ext
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: p, isDirectory: &isDir), !isDir.boolValue { return p }
            }
            for ext in exts {
                let p = c.appendingPathComponent("index.\(ext)").path
                if fm.fileExists(atPath: p) { return p }
            }
        }
        return nil
    }
}
