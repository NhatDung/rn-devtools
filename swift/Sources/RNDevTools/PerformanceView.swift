import SwiftUI
import Charts

struct PerfSample: Identifiable {
    let id: Double
    let date: Date
    let fps: Double
    let maxFrameMs: Double
    let lagMs: Double
}

/// JS heap (polled over CDP) plus JS frame rate and event-loop lag (from the in-app performance adapter).
struct PerformanceView: View {
    static let storeID = "performance"
    @Environment(DevtoolsModel.self) private var model

    private var samples: [PerfSample] {
        guard let root = model.parsedState(Self.storeID) as? [String: Any],
              let arr = root["samples"] as? [[String: Any]] else { return [] }
        return arr.compactMap { d in
            guard let t = (d["t"] as? NSNumber)?.doubleValue else { return nil }
            return PerfSample(id: t, date: Date(timeIntervalSince1970: t / 1000),
                              fps: (d["fps"] as? NSNumber)?.doubleValue ?? 0,
                              maxFrameMs: (d["maxFrameMs"] as? NSNumber)?.doubleValue ?? 0,
                              lagMs: (d["lagMs"] as? NSNumber)?.doubleValue ?? 0)
        }
    }

    var body: some View {
        let s = Self.downsample(samples)
        let hasAdapter = model.stores.contains { $0.id == Self.storeID }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                summary(s)
                heapChart
                FrameTimingsView()
                if hasAdapter {
                    fpsChart(s)
                    lagChart(s)
                } else {
                    Label("Register performanceAdapter() in the app to see JS FPS and event-loop lag.", systemImage: "info.circle")
                        .font(.callout).foregroundStyle(.secondary)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 6))
                }
            }
            .padding()
        }
        .onAppear { model.performanceVisible = true }
        .onDisappear { model.performanceVisible = false }
        .overlay { if !model.connected { ContentUnavailableView("Not connected", systemImage: "bolt.slash") } }
    }

    private func summary(_ s: [PerfSample]) -> some View {
        HStack(spacing: 12) {
            card("JS heap", model.heap.last.map { Self.mb($0.used) } ?? "–", sub: model.heap.last.map { "of \(Self.mb($0.total))" })
            card("JS FPS", s.last.map { String(Int($0.fps)) } ?? "–", sub: s.last.map { "worst frame \(Int($0.maxFrameMs)) ms" },
                 tint: (s.last?.fps ?? 60) < 30 ? .red : (s.last?.fps ?? 60) < 50 ? .orange : .green)
            card("Event-loop lag", s.last.map { "\(Int($0.lagMs)) ms" } ?? "–", sub: nil,
                 tint: (s.last?.lagMs ?? 0) > 100 ? .red : (s.last?.lagMs ?? 0) > 50 ? .orange : .green)
            Spacer()
            Button("Collect garbage", systemImage: "trash") { Task { await model.collectGarbage() } }
                .disabled(!model.connected)
        }
    }

    private func card(_ title: String, _ value: String, sub: String?, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.title2, design: .rounded, weight: .semibold)).foregroundStyle(tint)
            if let sub { Text(sub).font(.caption2).foregroundStyle(.secondary) }
        }
        .padding(10).frame(minWidth: 130, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var heapChart: some View {
        chart("JS heap (MB)") {
            Chart(Self.downsample(model.heap)) { h in
                AreaMark(x: .value("Time", h.date), y: .value("MB", h.used / 1_048_576)).foregroundStyle(.blue.opacity(0.2))
                LineMark(x: .value("Time", h.date), y: .value("MB", h.used / 1_048_576)).foregroundStyle(.blue)
            }
        }
    }

    private func fpsChart(_ s: [PerfSample]) -> some View {
        chart("JS frames per second") {
            Chart(s) { p in
                LineMark(x: .value("Time", p.date), y: .value("FPS", p.fps)).foregroundStyle(.green)
                RuleMark(y: .value("Target", 60)).foregroundStyle(.secondary.opacity(0.4)).lineStyle(StrokeStyle(dash: [4]))
            }
            .chartYScale(domain: 0...65)
        }
    }

    private func lagChart(_ s: [PerfSample]) -> some View {
        chart("Event-loop lag and worst frame (ms)") {
            Chart(s) { p in
                BarMark(x: .value("Time", p.date), y: .value("ms", p.lagMs)).foregroundStyle(.orange)
                LineMark(x: .value("Time", p.date), y: .value("ms", p.maxFrameMs), series: .value("s", "frame")).foregroundStyle(.purple)
            }
        }
    }

    private func chart<C: View>(_ title: String, @ViewBuilder _ content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.headline)
            content().frame(height: 140)
        }
    }

    /// Strided downsample to ~300 points, always keeping the newest sample.
    static func downsample<T>(_ a: [T], limit: Int = 300) -> [T] {
        guard a.count > limit else { return a }
        let stride = (a.count + limit - 1) / limit
        var out = Swift.stride(from: a.count - 1, through: 0, by: -stride).map { a[$0] }
        out.reverse()
        return out
    }

    static func mb(_ bytes: Double) -> String { String(format: "%.1f MB", bytes / 1_048_576) }
}
