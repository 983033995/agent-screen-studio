import Foundation
import SwiftUI

struct StudioCameraSample: Equatable {
    var x: Double = 0.5
    var y: Double = 0.5
    var scale: Double = 1.0
}

@MainActor
final class StudioCameraPlanEditorStore: ObservableObject {
    @Published private(set) var segments: [StudioZoomSegment]
    @Published private(set) var selectedID: String?
    @Published private(set) var undoStack: [[StudioZoomSegment]] = []
    @Published private(set) var redoStack: [[StudioZoomSegment]] = []
    @Published private(set) var isDirty = false
    @Published var errorMessage: String?

    private let sessionDir: URL
    private let durationMs: Int
    private var savedSegments: [StudioZoomSegment]

    convenience init(session: StudioSessionSummary) {
        self.init(sessionDir: session.sessionDir, durationMs: Int(clamping: session.manifest.durationMs), segments: session.cameraPlan?.zoomSegments ?? [])
    }

    init(sessionDir: URL, durationMs: Int, segments: [StudioZoomSegment]) {
        self.sessionDir = sessionDir
        self.durationMs = max(0, durationMs)
        self.segments = segments
        savedSegments = segments
        selectedID = segments.first?.id
    }

    var selectedSegment: StudioZoomSegment? { segments.first { $0.id == selectedID } }
    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    func select(_ id: String) { selectedID = id }

    func add(at requestedMs: Int) {
        guard durationMs >= 100 else { return }
        guard !isRequestedInsideShortGap(requestedMs) else { return }
        let gaps = availableGaps()
        guard let gap = gaps.first(where: { requestedMs >= $0.lowerBound && requestedMs <= $0.upperBound })
                ?? gaps.first(where: { $0.upperBound - $0.lowerBound >= 100 }) else { return }
        let start = min(max(gap.lowerBound, requestedMs - 300), gap.upperBound - 100)
        let end = min(gap.upperBound, max(start + 100, requestedMs + 500))
        guard end > start else { return }
        let id = "manual-\(UUID().uuidString.lowercased())"
        let x = 0.5, y = 0.5
        let span = end - start
        let points = [
            StudioZoomPoint(tMs: start, x: x, y: y, scale: 1.0, easing: "easeInOutCubic"),
            StudioZoomPoint(tMs: start + span / 4, x: x, y: y, scale: 1.8, easing: "easeInOutCubic"),
            StudioZoomPoint(tMs: start + span * 3 / 4, x: x, y: y, scale: 1.8, easing: "easeInOutCubic"),
            StudioZoomPoint(tMs: end, x: x, y: y, scale: 1.0, easing: "easeInOutCubic"),
        ]
        mutate { $0.append(StudioZoomSegment(id: id, startMs: start, endMs: end, reason: "手动运镜", points: points)) }
        selectedID = id
    }

    func removeSelected() {
        guard let selectedID else { return }
        mutate { $0.removeAll { $0.id == selectedID } }
        self.selectedID = segments.first?.id
    }

    func moveSelected(by deltaMs: Int) { updateSelected { seg in
        let span = seg.endMs - seg.startMs
        let lower = previousEnd(before: seg.id)
        let upper = nextStart(after: seg.id)
        let start = min(max(lower, seg.startMs + deltaMs), max(lower, upper - span))
        return replacing(seg, startMs: start, endMs: start + span, points: seg.points.map { point in
            StudioZoomPoint(tMs: min(max(start, point.tMs + start - seg.startMs), start + span), x: point.x, y: point.y, scale: point.scale, easing: point.easing, interpolation: point.interpolation)
        })
    } }

    func changeDuration(by deltaMs: Int) { updateSelected { seg in
        let end = min(nextStart(after: seg.id), max(seg.startMs + 100, seg.endMs + deltaMs))
        let oldSpan = max(1, seg.endMs - seg.startMs)
        let newSpan = end - seg.startMs
        let points = seg.points.map { point in
            StudioZoomPoint(tMs: seg.startMs + Int((Double(point.tMs - seg.startMs) * Double(newSpan) / Double(oldSpan)).rounded()), x: point.x, y: point.y, scale: point.scale, easing: point.easing, interpolation: point.interpolation)
        }
        return replacing(seg, endMs: end, points: points)
    } }

    func changeScale(by delta: Double) { updateSelected { seg in
        guard !seg.points.isEmpty else { return seg }
        let lastIndex = seg.points.index(before: seg.points.endIndex)
        let points = seg.points.enumerated().map { index, point in
            let keepsOneToOneAnchor = (index == seg.points.startIndex || index == lastIndex) && abs(point.scale - 1) < 0.000_001
            let scale = keepsOneToOneAnchor ? 1 : min(4, max(1, point.scale + delta))
            return StudioZoomPoint(tMs: point.tMs, x: point.x, y: point.y, scale: scale, easing: point.easing, interpolation: point.interpolation)
        }
        return replacing(seg, points: points)
    } }

    func setSelectedFocus(x: Double, y: Double, at playheadMs: Int) {
        updateSelected { seg in
            guard !seg.points.isEmpty else { return seg }
            let old = Self.sample(seg, at: playheadMs)
            let minX = seg.points.map(\.x).min() ?? old.x
            let maxX = seg.points.map(\.x).max() ?? old.x
            let minY = seg.points.map(\.y).min() ?? old.y
            let maxY = seg.points.map(\.y).max() ?? old.y
            let targetX = min(1, max(0, x))
            let targetY = min(1, max(0, y))
            let dx = min(max(targetX - old.x, -minX), 1 - maxX)
            let dy = min(max(targetY - old.y, -minY), 1 - maxY)
            let points = seg.points.map { point in
                StudioZoomPoint(tMs: point.tMs, x: point.x + dx, y: point.y + dy,
                                scale: point.scale, easing: point.easing, interpolation: point.interpolation)
            }
            return replacing(seg, points: points)
        }
    }

    func cameraSample(at sourceMs: Int) -> StudioCameraSample {
        guard let seg = segments.first(where: { sourceMs >= $0.startMs && sourceMs < $0.endMs }), !seg.points.isEmpty else { return StudioCameraSample() }
        return Self.sample(seg, at: sourceMs)
    }

    private static func sample(_ segment: StudioZoomSegment, at sourceMs: Int) -> StudioCameraSample {
        let points = segment.points.sorted { $0.tMs < $1.tMs }
        guard let first = points.first else { return StudioCameraSample() }
        if sourceMs <= first.tMs { return StudioCameraSample(x: first.x, y: first.y, scale: first.scale) }
        for pair in zip(points, points.dropFirst()) where sourceMs < pair.1.tMs {
            let span = max(1, pair.1.tMs - pair.0.tMs)
            let t = min(1, max(0, Double(sourceMs - pair.0.tMs) / Double(span)))
            let weight = pair.1.interpolation == "step" ? 0 : Self.easing(t, pair.1.easing)
            let x = pair.0.x + (pair.1.x - pair.0.x) * weight
            let y = pair.0.y + (pair.1.y - pair.0.y) * weight
            return StudioCameraSample(x: pair.1.easing == "easeOutBack" ? min(1, max(0, x)) : x,
                                      y: pair.1.easing == "easeOutBack" ? min(1, max(0, y)) : y,
                                      scale: max(1, pair.0.scale + (pair.1.scale - pair.0.scale) * weight))
        }
        let last = points.last!
        return StudioCameraSample(x: last.x, y: last.y, scale: last.scale)
    }

    func save() throws {
        guard isDirty else { return }
        let url = sessionDir.appendingPathComponent("camera_plan.json")
        var root: [String: Any]
        do {
            guard let loaded = try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] else {
                throw CaptureBridgeError.processFailed("运镜方案格式无效，未保存编辑。")
            }
            root = loaded
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            let manifest = try JSONDecoder().decode(StudioSessionManifest.self,
                from: Data(contentsOf: sessionDir.appendingPathComponent("manifest.json")))
            root = ["schemaVersion": 1, "sessionId": manifest.sessionId, "durationMs": durationMs,
                    "fps": manifest.fps, "cursorTrack": [], "masks": []]
        }
        let existing = root["zoomSegments"] as? [[String: Any]] ?? []
        let previousByID = Dictionary(existing.compactMap { dict -> (String, [String: Any])? in
            guard let id = dict["id"] as? String else { return nil }
            return (id, dict)
        }, uniquingKeysWith: { first, _ in first })
        let encoder = JSONEncoder()
        root["zoomSegments"] = try segments.map { segment -> [String: Any] in
            var value = previousByID[segment.id] ?? ["triggerActionIds": [String]()]
            value["id"] = segment.id
            value["startMs"] = segment.startMs
            value["endMs"] = segment.endMs
            value["points"] = try JSONSerialization.jsonObject(with: encoder.encode(segment.points))
            if let reason = segment.reason { value["reason"] = reason }
            else { value.removeValue(forKey: "reason") }
            return value
        }
        root["editorCameraPlanOverride"] = true
        try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]).write(to: url, options: .atomic)
        savedSegments = segments
        isDirty = false
        errorMessage = nil
    }

    func undo() {
        guard let previous = undoStack.popLast() else { return }
        redoStack.append(segments)
        segments = previous
        refreshDirty()
    }

    func redo() {
        guard let next = redoStack.popLast() else { return }
        undoStack.append(segments)
        segments = next
        refreshDirty()
    }

    private func mutate(_ body: (inout [StudioZoomSegment]) -> Void) {
        var next = segments
        body(&next)
        guard next != segments else { return }
        undoStack.append(segments)
        if undoStack.count > 100 { undoStack.removeFirst() }
        redoStack.removeAll()
        segments = next.sorted { $0.startMs < $1.startMs }
        refreshDirty()
    }

    private func updateSelected(_ body: (StudioZoomSegment) -> StudioZoomSegment) {
        guard let selectedID, let index = segments.firstIndex(where: { $0.id == selectedID }) else { return }
        mutate { $0[index] = body($0[index]) }
    }

    private func refreshDirty() { isDirty = segments != savedSegments }

    private static func easing(_ value: Double, _ easing: String) -> Double {
        let u = min(1, max(0, value))
        switch easing {
        case "linear": return u
        case "easeInOutCubic": return u < 0.5 ? 4 * u * u * u : 1 - 4 * pow(1 - u, 3)
        case "easeOutExpo": return u == 0 || u == 1 ? u : 1 - pow(2, -10 * u)
        case "easeOutBack":
            let shifted = u - 1
            let overshoot = 1.70158
            return 1 + (overshoot + 1) * shifted * shifted * shifted + overshoot * shifted * shifted
        case "smootherstep": return u * u * u * (u * (u * 6 - 15) + 10)
        default:
            let normalization: Double = 1 - 8 * exp(-7.0 as Double)
            return (1 - (1 + 7 * u) * exp(-7 * u)) / normalization
        }
    }

    private func replacing(_ segment: StudioZoomSegment, startMs: Int? = nil, endMs: Int? = nil, points: [StudioZoomPoint]? = nil) -> StudioZoomSegment {
        StudioZoomSegment(id: segment.id, startMs: startMs ?? segment.startMs, endMs: endMs ?? segment.endMs, reason: segment.reason, points: points ?? segment.points)
    }

    private func previousEnd(before id: String) -> Int { segments.filter { $0.id != id && $0.endMs <= (segments.first { $0.id == id }?.startMs ?? 0) }.map(\.endMs).max() ?? 0 }
    private func nextStart(after id: String) -> Int { segments.filter { $0.id != id && $0.startMs >= (segments.first { $0.id == id }?.endMs ?? durationMs) }.map(\.startMs).min() ?? durationMs }

    private func availableGaps() -> [ClosedRange<Int>] {
        var result: [ClosedRange<Int>] = []
        var cursor = 0
        for segment in segments.sorted(by: { $0.startMs < $1.startMs }) {
            if segment.startMs - cursor >= 100 { result.append(cursor...segment.startMs) }
            cursor = max(cursor, segment.endMs)
        }
        if durationMs - cursor >= 100 { result.append(cursor...durationMs) }
        return result
    }

    private func isRequestedInsideShortGap(_ requestedMs: Int) -> Bool {
        var cursor = 0
        for segment in segments.sorted(by: { $0.startMs < $1.startMs }) {
            let gap = segment.startMs - cursor
            if requestedMs >= cursor && requestedMs <= segment.startMs {
                return gap < 100
            }
            cursor = max(cursor, segment.endMs)
        }
        return requestedMs >= cursor && requestedMs <= durationMs && durationMs - cursor < 100
    }
}

struct StudioCameraPlanEditorView: View {
    @ObservedObject var store: StudioCameraPlanEditorStore
    let playheadMs: Int
    let enabled: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Label("运镜编辑", systemImage: "viewfinder")
                    .font(.system(size: 11, weight: .semibold))
                Picker("镜头", selection: Binding(get: { store.selectedID ?? "" }, set: { id in store.select(id) })) {
                    ForEach(store.segments) { segment in Text(segment.reason ?? "手动镜头").tag(segment.id) }
                }
                .labelsHidden().frame(maxWidth: 190).disabled(store.segments.isEmpty || !enabled)
                Button { store.add(at: playheadMs) } label: { Label("新增", systemImage: "plus") }.disabled(!enabled)
                Button { store.removeSelected() } label: { Image(systemName: "trash") }.disabled(!enabled || store.selectedSegment == nil)
                Divider().frame(height: 16)
                Button { store.undo() } label: { Image(systemName: "arrow.uturn.backward") }.disabled(!store.canUndo || !enabled)
                Button { store.redo() } label: { Image(systemName: "arrow.uturn.forward") }.disabled(!store.canRedo || !enabled)
                Spacer(minLength: 2)
                if store.isDirty { Text("未保存").foregroundStyle(StudioDesign.clipAmber) }
            }
            if let segment = store.selectedSegment {
                HStack(spacing: 7) {
                    Text("\(StudioClipTimeFormatter.compactSeconds(ms: segment.startMs))–\(StudioClipTimeFormatter.compactSeconds(ms: segment.endMs))")
                        .monospacedDigit().frame(minWidth: 100, alignment: .leading)
                    Button("← 0.1秒") { store.moveSelected(by: -100) }.disabled(!enabled)
                    Button("0.1秒 →") { store.moveSelected(by: 100) }.disabled(!enabled)
                    Button("时长 −") { store.changeDuration(by: -100) }.disabled(!enabled)
                    Button("时长 +") { store.changeDuration(by: 100) }.disabled(!enabled)
                    Button("倍率 −") { store.changeScale(by: -0.1) }.disabled(!enabled)
                    Button("倍率 +") { store.changeScale(by: 0.1) }.disabled(!enabled)
                    Text(String(format: "%.1f×", segment.peakScale)).monospacedDigit()
                    Spacer(minLength: 2)
                    Text("拖动焦点")
                    let point = segment.points.min { abs($0.tMs - playheadMs) < abs($1.tMs - playheadMs) }
                    FocusPad(focus: CGPoint(x: point?.x ?? 0.5, y: point?.y ?? 0.5)) { x, y in
                        store.setSelectedFocus(x: x, y: y, at: playheadMs)
                    }
                        .frame(width: 78, height: 42).disabled(!enabled)
                }
                .font(.system(size: 10.5))
            } else {
                Text("当前片段没有运镜。点击“新增”添加镜头，原有自动镜头保持独立。")
                    .font(.system(size: 10.5)).foregroundStyle(StudioDesign.textSecondary)
            }
            if let error = store.errorMessage { Text(error).font(.caption2).foregroundStyle(.red) }
        }
        .padding(.horizontal, 10).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 9).fill(StudioDesign.panelBg))
    }

    private struct FocusPad: View {
        let focus: CGPoint
        var onChange: (Double, Double) -> Void
        var body: some View {
            GeometryReader { geometry in
                ZStack {
                    RoundedRectangle(cornerRadius: 6).fill(Color.black.opacity(0.12))
                    Path { path in
                        path.move(to: CGPoint(x: geometry.size.width / 2, y: 0)); path.addLine(to: CGPoint(x: geometry.size.width / 2, y: geometry.size.height))
                        path.move(to: CGPoint(x: 0, y: geometry.size.height / 2)); path.addLine(to: CGPoint(x: geometry.size.width, y: geometry.size.height / 2))
                    }.stroke(StudioDesign.textSecondary.opacity(0.3), lineWidth: 1)
                    Circle().fill(StudioDesign.actionBlue).frame(width: 8, height: 8)
                        .position(x: focus.x * geometry.size.width, y: focus.y * geometry.size.height)
                }
                .contentShape(Rectangle())
                .gesture(DragGesture(minimumDistance: 0).onEnded { value in
                    guard geometry.size.width > 0, geometry.size.height > 0 else { return }
                    onChange(min(1, max(0, value.location.x / geometry.size.width)), min(1, max(0, value.location.y / geometry.size.height)))
                })
            }
            .accessibilityLabel("拖动运镜焦点")
        }
    }
}
