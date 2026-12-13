import SwiftUI
import Charts
import ImageIO
import RndtCore

enum FrameRecordingState: Equatable {
    case idle
    case starting
    case recording(Date)
    case collecting
}

struct FrameStats {
    var frames = 0
    var idleFrames = 0
    var avgFps = 0.0
    var p50 = 0.0
    var p95 = 0.0
    var max = 0.0
    var janky = 0
    var frozen = 0
    var dropped = 0
}

/// Parsed recording without image bytes; those live in `FrameImageStore`.
struct FrameRecordingData {
    static let jankyMs = 16.7
    static let frozenMs = 33.0

    let frames: [FrameInfo]
    let shotSeqs: [UInt64]
    let dataLoss: Bool
    let truncated: Bool
    let stats: FrameStats
    let worstFrame: FrameInfo?
    private let indexBySeq: [UInt64: Int]

    init(_ r: FrameRecordingInfo) {
        frames = r.frames.sorted { $0.startUs < $1.startUs }
        shotSeqs = r.screenshots.map(\.seq).sorted()
        dataLoss = r.dataLoss
        truncated = r.truncated
        var idx: [UInt64: Int] = [:]
        for (i, f) in frames.enumerated() { idx[f.seq] = i }
        indexBySeq = idx

        let drawn = frames.filter { !$0.idle }
        worstFrame = drawn.max { $0.durationMs < $1.durationMs }
        var s = FrameStats(frames: drawn.count, idleFrames: frames.count - drawn.count)
        if !drawn.isEmpty {
            let d = drawn.map(\.durationMs).sorted()
            func pct(_ p: Double) -> Double { d[Swift.min(d.count - 1, Int((Double(d.count - 1) * p).rounded()))] }
            s.p50 = pct(0.5); s.p95 = pct(0.95); s.max = d.last ?? 0
            s.janky = d.filter { $0 > Self.jankyMs }.count
            s.frozen = d.filter { $0 > Self.frozenMs }.count
            // Active time skips idle gaps (> 100 ms between frames) so a still screen doesn't read as low FPS.
            var active = 0.0
            for (i, f) in drawn.enumerated() {
                if i + 1 < drawn.count {
                    let gap = (drawn[i + 1].startUs - f.startUs) / 1000
                    active += Swift.min(gap, 100)
                    if gap <= 100 { s.dropped += Swift.max(0, Int((gap / 16.67).rounded()) - 1) }
                } else {
                    active += Swift.max(f.durationMs, 16.67)
                }
            }
            s.avgFps = active > 0 ? Double(drawn.count) / (active / 1000) : 0
        }
        stats = s
    }

    func frame(seq: UInt64) -> FrameInfo? { indexBySeq[seq].map { frames[$0] } }

    /// Screenshot for the frame, or the closest earlier one.
    func screenshotSeq(for seq: UInt64) -> UInt64? {
        shotSeqs.last { $0 <= seq } ?? shotSeqs.first
    }

    static func color(_ ms: Double) -> Color { ms <= jankyMs ? .green : ms <= frozenMs ? .yellow : .red }
}

/// Screenshot bytes plus lazily decoded thumbnails. Not observable: decoding must never invalidate views.
final class FrameImageStore: @unchecked Sendable {
    private let lock = NSLock()
    private var data: [UInt64: Data] = [:]
    private let thumbs = NSCache<NSNumber, NSImage>()
    private let full = NSCache<NSNumber, NSImage>()

    init() {
        thumbs.countLimit = 200
        full.countLimit = 3
    }

    func set(_ shots: [ScreenshotInfo]) {
        lock.lock(); defer { lock.unlock() }
        data = Dictionary(shots.map { ($0.seq, $0.bytes) }, uniquingKeysWith: { _, b in b })
        thumbs.removeAllObjects(); full.removeAllObjects()
    }

    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        data = [:]
        thumbs.removeAllObjects(); full.removeAllObjects()
    }

    func bytes(_ seq: UInt64) -> Data? {
        lock.lock(); defer { lock.unlock() }
        return data[seq]
    }

    func thumbnail(_ seq: UInt64) -> NSImage? {
        if let c = thumbs.object(forKey: NSNumber(value: seq)) { return c }
        guard let d = bytes(seq),
              let src = CGImageSourceCreateWithData(d as CFData, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 360,
              ] as CFDictionary) else { return nil }
        let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        thumbs.setObject(img, forKey: NSNumber(value: seq), cost: cg.width * cg.height * 4)
        return img
    }

    /// Downscales to a JPEG so the encoded (base64) size fits `maxEncodedBytes`; nil if it still doesn't.
    static func shrunk(_ data: Data, maxEncodedBytes: Int) -> Data? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        for (pixels, quality) in [(1280, 0.7), (800, 0.5), (480, 0.4)] as [(Int, Double)] {
            guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixels,
            ] as CFDictionary) else { return nil }
            let out = NSMutableData()
            guard let dst = CGImageDestinationCreateWithData(out, "public.jpeg" as CFString, 1, nil) else { return nil }
            CGImageDestinationAddImage(dst, cg, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
            guard CGImageDestinationFinalize(dst) else { return nil }
            if (out.length + 2) / 3 * 4 <= maxEncodedBytes { return out as Data }
        }
        return nil
    }

    func fullImage(_ seq: UInt64) -> NSImage? {
        if let c = full.object(forKey: NSNumber(value: seq)) { return c }
        guard let d = bytes(seq), let img = NSImage(data: d) else { return nil }
        full.setObject(img, forKey: NSNumber(value: seq))
        return img
    }
}

private struct FrameBar: Identifiable {
    let id: Int
    let seq: UInt64
    let ms: Double
    /// Indices (among drawn frames) of the frames this bar stands for.
    let range: Range<Int>
}

struct FrameTimingsView: View {
    @Environment(DevtoolsModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if let e = model.frameError {
                Label(e, systemImage: "exclamationmark.triangle")
                    .font(.callout).foregroundStyle(.orange)
                    .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 6))
            }
            if let data = model.frameData {
                if data.stats.frames == 0 {
                    Text("No frames were recorded. Interact with the app while recording.")
                        .font(.callout).foregroundStyle(.secondary)
                } else {
                    stats(data)
                    FrameBarChart(data: data)
                    selectedDetail(data)
                }
                if !data.shotSeqs.isEmpty { FrameFilmstrip(data: data) }
                if data.dataLoss {
                    Text("The runtime reported data loss; some frames may be missing.").font(.caption).foregroundStyle(.secondary)
                }
                if data.truncated {
                    Text("Very long recording: frames or screenshots were thinned to stay within memory limits.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else if model.frameState == .idle && model.frameError == nil {
                Text("Record while using the app, then stop to see per-frame durations and screenshots. Recording adds overhead and stops automatically after \(DevtoolsModel.maxFrameRecordingSeconds) s.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            Text("Frame timings").font(.headline)
            switch model.frameState {
            case .idle:
                Button("Record", systemImage: "record.circle") { Task { await model.startFrameRecording() } }
                    .disabled(!model.connected)
            case let .recording(start):
                Button("Stop", systemImage: "stop.circle.fill") { Task { await model.stopFrameRecording() } }
                TimelineView(.periodic(from: start, by: 1)) { ctx in
                    Text(Self.clock(ctx.date.timeIntervalSince(start))).monospacedDigit().foregroundStyle(.red)
                }
            case .starting, .collecting:
                ProgressView().controlSize(.small)
                Text(model.frameState == .starting ? "Starting…" : "Collecting…").foregroundStyle(.secondary)
            }
            Spacer()
            if model.frameData != nil || model.frameError != nil {
                Button("Clear", systemImage: "xmark.circle") { model.clearFrameRecording() }
                    .disabled(model.frameState != .idle)
            }
        }
    }

    private func stats(_ d: FrameRecordingData) -> some View {
        let s = d.stats
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 10) {
                stat("Frames", "\(s.frames)", sub: s.idleFrames > 0 ? "\(s.idleFrames) idle" : nil)
                stat("Avg FPS", String(format: "%.1f", s.avgFps), tint: s.avgFps < 30 ? .red : s.avgFps < 50 ? .orange : .green)
                stat("p50", String(format: "%.1f ms", s.p50))
                stat("p95", String(format: "%.1f ms", s.p95))
                stat("Max", String(format: "%.1f ms", s.max), tint: FrameRecordingData.color(s.max))
                stat("Janky", "\(s.janky)", sub: "> 16.7 ms", tint: s.janky > 0 ? .yellow : .green)
                stat("Frozen", "\(s.frozen)", sub: "> 33 ms", tint: s.frozen > 0 ? .red : .green)
                stat("Dropped", "~\(s.dropped)", sub: "estimate")
            }
        }
    }

    private func stat(_ title: String, _ value: String, sub: String? = nil, tint: Color = .primary) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title).font(.caption).foregroundStyle(.secondary)
            Text(value).font(.system(.title3, design: .rounded, weight: .semibold)).foregroundStyle(tint)
            if let sub { Text(sub).font(.caption2).foregroundStyle(.secondary) }
        }
        .padding(8).frame(minWidth: 84, alignment: .leading)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    @ViewBuilder
    private func selectedDetail(_ d: FrameRecordingData) -> some View {
        if let seq = model.selectedFrameSeq, let f = d.frame(seq: seq) {
            let shotSeq = f.hasScreenshot ? seq : d.screenshotSeq(for: seq)
            HStack(alignment: .top, spacing: 12) {
                if let shotSeq, let img = model.frameImages.fullImage(shotSeq) {
                    Image(nsImage: img).resizable().scaledToFit().frame(maxHeight: 360)
                        .clipShape(RoundedRectangle(cornerRadius: 6))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("Frame \(f.seq)").font(.subheadline.weight(.semibold))
                    if f.idle {
                        Text("Idle (no draw)").foregroundStyle(.secondary)
                    } else {
                        Text(String(format: "%.2f ms", f.durationMs)).font(.title3.monospacedDigit())
                            .foregroundStyle(FrameRecordingData.color(f.durationMs))
                    }
                    Text(String(format: "t = %.2f s", (f.startUs - (d.frames.first?.startUs ?? 0)) / 1_000_000))
                        .font(.caption).foregroundStyle(.secondary)
                    if !f.hasScreenshot {
                        Text(shotSeq == nil ? "No screenshots captured" : "No screenshot for this frame; showing the nearest earlier one (\(shotSeq!))")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
        }
    }

    static func clock(_ t: TimeInterval) -> String {
        let s = Int(t)
        return String(format: "%d:%02d", s / 60, s % 60)
    }
}

private struct FrameBarChart: View {
    @Environment(DevtoolsModel.self) private var model
    let data: FrameRecordingData

    private var drawn: [FrameInfo] { data.frames.filter { !$0.idle } }

    private func bars(_ drawn: [FrameInfo]) -> [FrameBar] {
        let limit = 400
        guard drawn.count > limit else { return drawn.enumerated().map { FrameBar(id: $0, seq: $1.seq, ms: $1.durationMs, range: $0..<($0 + 1)) } }
        // Worst frame in each bucket, so spikes survive downsampling.
        return (0..<limit).compactMap { b in
            let lo = b * drawn.count / limit, hi = (b + 1) * drawn.count / limit
            guard lo < hi, let w = drawn[lo..<hi].max(by: { $0.durationMs < $1.durationMs }) else { return nil }
            return FrameBar(id: b, seq: w.seq, ms: w.durationMs, range: lo..<hi)
        }
    }

    var body: some View {
        let drawn = drawn
        let bars = bars(drawn)
        let selectedIndex = model.selectedFrameSeq.flatMap { s in drawn.firstIndex { $0.seq == s } }
        Chart {
            ForEach(bars) { b in
                BarMark(x: .value("Frame", b.id), y: .value("ms", b.ms))
                    .foregroundStyle(FrameRecordingData.color(b.ms))
                    .opacity(selectedIndex == nil || b.range.contains(selectedIndex!) ? 1 : 0.55)
            }
            RuleMark(y: .value("16.7", 16.7)).foregroundStyle(.green.opacity(0.7)).lineStyle(StrokeStyle(dash: [4]))
                .annotation(position: .top, alignment: .leading) { Text("16.7 ms").font(.caption2).foregroundStyle(.secondary) }
            RuleMark(y: .value("33", 33)).foregroundStyle(.red.opacity(0.7)).lineStyle(StrokeStyle(dash: [4]))
                .annotation(position: .top, alignment: .leading) { Text("33 ms").font(.caption2).foregroundStyle(.secondary) }
        }
        .chartXAxis(.hidden)
        .chartOverlay { proxy in
            GeometryReader { geo in
                Rectangle().fill(.clear).contentShape(Rectangle())
                    .onTapGesture { p in
                        guard let plot = proxy.plotFrame, let x: Int = proxy.value(atX: p.x - geo[plot].origin.x),
                              let bar = bars.min(by: { abs($0.id - x) < abs($1.id - x) }) else { return }
                        model.selectedFrameSeq = bar.seq
                    }
            }
        }
        .frame(height: 160)
    }
}

private struct FrameFilmstrip: View {
    @Environment(DevtoolsModel.self) private var model
    let data: FrameRecordingData

    var body: some View {
        ScrollView(.horizontal) {
            LazyHStack(spacing: 6) {
                ForEach(data.shotSeqs, id: \.self) { seq in
                    FrameThumb(seq: seq, ms: data.frame(seq: seq)?.durationMs, selected: model.selectedFrameSeq == seq,
                               store: model.frameImages)
                        .onTapGesture { model.selectedFrameSeq = seq }
                }
            }
            .padding(.vertical, 4)
        }
        .frame(height: 170)
    }
}

private struct FrameThumb: View {
    let seq: UInt64
    let ms: Double?
    let selected: Bool
    let store: FrameImageStore
    @State private var image: NSImage?

    var body: some View {
        VStack(spacing: 2) {
            Group {
                if let image {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    Rectangle().fill(.quaternary).frame(width: 60)
                }
            }
            .frame(height: 120)
            .overlay(RoundedRectangle(cornerRadius: 3).stroke(selected ? Color.accentColor : .clear, lineWidth: 2))
            if let ms {
                Text(String(format: "%.1f ms", ms)).font(.caption2.monospacedDigit())
                    .foregroundStyle(FrameRecordingData.color(ms))
            }
        }
        .task(id: seq) {
            let (s, id) = (store, seq)
            image = await Task.detached(priority: .utility) { s.thumbnail(id) }.value
        }
        .onDisappear { image = nil }
    }
}
