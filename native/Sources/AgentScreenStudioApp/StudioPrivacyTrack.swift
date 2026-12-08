import Foundation

struct StudioPrivacyMask: Codable, Equatable, Identifiable, Sendable {
    var id: String
    var startMs: Int
    var endMs: Int
    var bbox: StudioRectBox

    func validate(duration: Int) throws {
        guard !id.isEmpty, startMs >= 0, endMs > startMs, endMs <= duration,
              bbox.x >= 0, bbox.y >= 0, bbox.w > 0, bbox.h > 0,
              bbox.x + bbox.w <= 1, bbox.y + bbox.h <= 1 else {
            throw CaptureBridgeError.processFailed("遮罩 \(id)（\(startMs)–\(endMs) ms）：请修正时间或区域。")
        }
    }
}

struct StudioPrivacyTrack: Codable, Equatable, Sendable {
    static let filename = "privacy-track.json"
    let schemaVersion: Int
    let sessionId: String
    let capturedMaskSeqs: [Int]
    var masks: [StudioPrivacyMask]

    struct Event: Decodable {
        let phase: String
        let seq: Int
        let geometryEpoch: Int
        let space: String
        let bbox: StudioRectBox?
    }

    static func events(_ session: StudioSessionSummary) throws -> [Event] {
        let root = session.sessionDir.resolvingSymlinksInPath().standardizedFileURL
        let url = root.appendingPathComponent(session.manifest.eventsPath).resolvingSymlinksInPath().standardizedFileURL
        guard url.path.hasPrefix(root.path + "/") else { throw CaptureBridgeError.processFailed("事件路径超出会话目录。") }
        return try String(contentsOf: url, encoding: .utf8).split(whereSeparator: \.isNewline).enumerated().map { index, line in
            do { return try JSONDecoder().decode(Event.self, from: Data(line.utf8)) }
            catch { throw CaptureBridgeError.processFailed("事件文件第 \(index + 1) 行无法校验。") }
        }
    }

    static func load(_ session: StudioSessionSummary, events: [Event]) throws -> Self {
        let captured = events.filter { $0.phase == "mask" }
        let seqs = captured.map(\.seq).sorted()
        guard Set(seqs).count == seqs.count else { throw CaptureBridgeError.processFailed("录制遮罩序号重复。") }
        let url = session.sessionDir.appendingPathComponent(filename)
        do {
            let track = try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
            guard track.schemaVersion == 1, track.sessionId == session.sessionId, track.capturedMaskSeqs == seqs,
                  Set(track.masks.map(\.id)).count == track.masks.count else {
                throw CaptureBridgeError.processFailed("脱敏轨版本、会话、录制遮罩或 ID 不匹配。")
            }
            return track
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            guard (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) == nil else { throw error }
        }
        let masks = captured.map { ev in
            let box = ev.bbox ?? StudioRectBox(x: 0, y: 0, w: 0, h: 0)
            let x = max(0, box.x), y = max(0, box.y)
            return StudioPrivacyMask(id: "mask_\(ev.seq)", startMs: 0, endMs: Int(session.manifest.durationMs),
                                     bbox: StudioRectBox(x: x, y: y, w: min(1, box.x + box.w) - x, h: min(1, box.y + box.h) - y))
        }
        return Self(schemaVersion: 1, sessionId: session.sessionId, capturedMaskSeqs: seqs, masks: masks)
    }

    func validate(in session: StudioSessionSummary, events: [Event]) throws {
        for mask in masks { try mask.validate(duration: Int(session.manifest.durationMs)) }
        guard let first = masks.first else { return }
        let manifest = session.manifest
        let epochs = (manifest.geometryEpochs ?? []).sorted { $0.startPtsUs < $1.startPtsUs }
        let observed = Set(events.map(\.geometryEpoch))
        if let base = epochs.first {
            for ep in epochs where ep.bounds.w <= 0 || ep.bounds.h <= 0 || ep.scaleFactor <= 0 ||
                abs(ep.bounds.w - base.bounds.w) > 1 || abs(ep.bounds.h - base.bounds.h) > 1 ||
                abs(ep.scaleFactor - base.scaleFactor) > 0.01 {
                throw CaptureBridgeError.processFailed("第 \(ep.startPtsUs / 1000) ms 的窗口尺寸或倍率无法确认；不能安全映射遮罩。")
            }
        }
        guard epochs.isEmpty ? observed.count <= 1 : observed.isSubset(of: Set(epochs.map(\.geometryEpoch))) else {
            throw CaptureBridgeError.processFailed("遮罩 \(first.id)：录制几何阶段缺失，无法验证区域。")
        }
        let ids = Set(masks.map(\.id))
        if let bad = events.first(where: { $0.phase == "mask" && ids.contains("mask_\($0.seq)") && $0.space != (session.isDisplayCapture ? "display_norm" : "window_norm") }) {
            throw CaptureBridgeError.processFailed("遮罩 mask_\(bad.seq) 坐标系与录制模式不符。")
        }
    }
}
