import Foundation

struct StudioSourceRange: Codable, Equatable, Hashable, Sendable {
    let startMs: Int
    let endMs: Int
    var speed: Double? = nil

    var durationMs: Int { max(0, endMs - startMs) }
}

struct StudioClipItem: Codable, Equatable, Hashable, Identifiable, Sendable {
    static let minSpeed: Double = 0.25
    static let maxSpeed: Double = 4.0
    static let speedPresets: [Double] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0, 3.0]

    let id: UUID
    var startMs: Int
    var endMs: Int
    var speed: Double
    var colorGrade: StudioClipColorGrade
    var transitionOut: StudioClipTransition

    init(
        id: UUID = UUID(),
        startMs: Int,
        endMs: Int,
        speed: Double = 1.0,
        colorGrade: StudioClipColorGrade = .identity,
        transitionOut: StudioClipTransition = .none
    ) {
        self.id = id
        self.startMs = startMs
        self.endMs = endMs
        self.speed = Self.sanitizeSpeed(speed)
        self.colorGrade = colorGrade.clamped()
        self.transitionOut = transitionOut
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        let startMs = try c.decode(Int.self, forKey: .startMs)
        let endMs = try c.decode(Int.self, forKey: .endMs)
        let speed = try c.decodeIfPresent(Double.self, forKey: .speed) ?? 1.0
        let grade = try c.decodeIfPresent(StudioClipColorGrade.self, forKey: .colorGrade) ?? .identity
        let trans = try c.decodeIfPresent(StudioClipTransition.self, forKey: .transitionOut) ?? .none
        self.init(id: id, startMs: startMs, endMs: endMs, speed: speed, colorGrade: grade, transitionOut: trans)
    }

    var sourceRange: StudioSourceRange {
        StudioSourceRange(startMs: startMs, endMs: endMs, speed: hasSpeedChange ? clampedSpeed : nil)
    }

    var sourceDurationMs: Int {
        max(0, endMs - startMs)
    }

    var clampedSpeed: Double {
        Self.sanitizeSpeed(speed)
    }

    var hasSpeedChange: Bool {
        abs(clampedSpeed - 1.0) >= 0.001
    }

    var outputDurationMs: Int {
        guard sourceDurationMs > 0 else { return 0 }
        return max(1, Int((Double(sourceDurationMs) / clampedSpeed).rounded()))
    }

    var isV1Plain: Bool {
        !hasSpeedChange && colorGrade.isIdentity && transitionOut.isNone
    }

    func hasSameContent(as other: StudioClipItem) -> Bool {
        startMs == other.startMs
            && endMs == other.endMs
            && abs(clampedSpeed - other.clampedSpeed) < 0.0001
            && colorGrade.approxEquals(other.colorGrade)
            && transitionOut == other.transitionOut
    }

    static func sanitizeSpeed(_ raw: Double) -> Double {
        guard raw.isFinite, raw > 0 else { return 1.0 }
        let clamped = min(maxSpeed, max(minSpeed, raw))
        return (clamped * 100.0).rounded() / 100.0
    }
}

struct StudioClipPlacement: Equatable, Identifiable, Sendable {
    let clipIndex: Int
    let clip: StudioClipItem
    let outputStartMs: Int
    let outputEndMs: Int
    let overlapInMs: Int
    let overlapOutMs: Int
    let fadeInMs: Int
    let fadeOutMs: Int

    var id: UUID { clip.id }
    var outputDurationMs: Int { max(0, outputEndMs - outputStartMs) }
}

private struct StudioClipDraftPayloadV2: Codable {
    let version: Int
    let clips: [StudioClipItem]
}

private struct StudioCompatArrayClip: Decodable {
    let startMs: Int
    let endMs: Int
    let speed: Double?
    let look: String?
}

struct StudioClipDraft: Equatable, Sendable {
    static let minimumClipMs = 50
    static let minimumOutputClipMs = 34
    static let maxClipCount = 64
    static let currentFormatVersion = 2

    let durationMs: Int
    private(set) var clips: [StudioClipItem]

    var ranges: [StudioSourceRange] {
        clips.map(\.sourceRange)
    }

    init(durationMs: Int) {
        let safeDuration = max(0, durationMs)
        self.durationMs = safeDuration
        self.clips = [StudioClipItem(startMs: 0, endMs: safeDuration)]
    }

    static func == (lhs: StudioClipDraft, rhs: StudioClipDraft) -> Bool {
        lhs.durationMs == rhs.durationMs
            && lhs.clips.count == rhs.clips.count
            && zip(lhs.clips, rhs.clips).allSatisfy { $0.hasSameContent(as: $1) }
    }

    static func load(from sessionDir: URL, durationMs: Int) throws -> StudioClipDraft {
        let url = path(in: sessionDir)
        var draft = StudioClipDraft(durationMs: durationMs)
        guard FileManager.default.fileExists(atPath: url.path) else { return draft }
        let data = try Data(contentsOf: url)
        let decoder = JSONDecoder()

        do {
            if let compatArray = try decoder.decode([StudioCompatArrayClip]?.self, from: data) {
                let hasExtendedFields = compatArray.contains { $0.speed != nil || $0.look != nil }
                let mapped = compatArray.map { raw -> StudioClipItem in
                    let grade: StudioClipColorGrade
                    if let lookRaw = raw.look, let preset = StudioColorPreset(rawValue: lookRaw) {
                        grade = preset.defaultGrade
                    } else {
                        grade = .identity
                    }
                    return StudioClipItem(
                        startMs: raw.startMs,
                        endMs: raw.endMs,
                        speed: raw.speed ?? 1.0,
                        colorGrade: grade
                    )
                }
                try draft.replaceClips(mapped, requireOrderedNonOverlapping: !hasExtendedFields)
            }
            return draft
        } catch DecodingError.typeMismatch {
            // Fall through to v2 object schema
        }

        let v2Saved = try decoder.decode(StudioClipDraftPayloadV2.self, from: data)
        guard v2Saved.version == currentFormatVersion else {
            throw CaptureBridgeError.processFailed("不支持的剪辑草稿版本 v\(v2Saved.version)。")
        }
        try draft.replaceClips(v2Saved.clips, requireOrderedNonOverlapping: false)
        return draft
    }

    static func loadAsync(from sessionDir: URL, durationMs: Int) async throws -> StudioClipDraft {
        try Task.checkCancellation()
        return try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try load(from: sessionDir, durationMs: durationMs)
        }.value
    }

    var isV1RangeCompatible: Bool {
        guard !clips.isEmpty else { return false }
        var previousEnd = 0
        for clip in clips {
            if !clip.isV1Plain || clip.startMs < previousEnd {
                return false
            }
            previousEnd = clip.endMs
        }
        return true
    }

    var hasEditroomV2Edits: Bool {
        !isV1RangeCompatible
    }

    var hasVideoCompositionEffects: Bool {
        if clips.contains(where: { !$0.colorGrade.isIdentity }) {
            return true
        }
        return (0..<max(0, clips.count - 1)).contains { effectiveTransitionMs(at: $0) > 0 }
    }

    var hasCrossDissolveTransitions: Bool {
        (0..<max(0, clips.count - 1)).contains {
            clips[$0].transitionOut.kind == .crossDissolve && effectiveTransitionMs(at: $0) > 0
        }
    }

    var customRanges: [StudioSourceRange]? {
        isModified ? ranges : nil
    }

    var keptDurationMs: Int {
        guard durationMs > 0 else { return 0 }
        return timelinePlacements().last?.outputEndMs ?? 0
    }

    var cutDurationMs: Int {
        guard durationMs > 0 else { return 0 }
        var intervals: [(start: Int, end: Int)] = []
        intervals.reserveCapacity(clips.count)
        for clip in clips {
            let s = max(0, min(durationMs, clip.startMs))
            let e = max(0, min(durationMs, clip.endMs))
            if e > s {
                intervals.append((start: s, end: e))
            }
        }
        let sorted = intervals.sorted { lhs, rhs in
            lhs.start < rhs.start || (lhs.start == rhs.start && lhs.end < rhs.end)
        }

        var covered = 0
        var activeStart = 0
        var activeEnd = 0
        for interval in sorted {
            if interval.start > activeEnd {
                covered += activeEnd - activeStart
                activeStart = interval.start
                activeEnd = interval.end
            } else {
                activeEnd = max(activeEnd, interval.end)
            }
        }
        covered += activeEnd - activeStart
        return max(0, durationMs - covered)
    }

    var isModified: Bool {
        self != StudioClipDraft(durationMs: durationMs)
    }

    func save(to sessionDir: URL) throws {
        let targetURL = Self.path(in: sessionDir)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]

        if !isModified {
            let nullRange: [StudioSourceRange]? = nil
            try encoder.encode(nullRange).write(to: targetURL, options: .atomic)
            return
        }

        if isV1RangeCompatible {
            let v1Ranges: [StudioSourceRange]? = ranges
            try encoder.encode(v1Ranges).write(to: targetURL, options: .atomic)
            return
        }

        let payload = StudioClipDraftPayloadV2(version: Self.currentFormatVersion, clips: clips)
        try encoder.encode(payload).write(to: targetURL, options: .atomic)
    }

    func saveAsync(to sessionDir: URL) async throws {
        try Task.checkCancellation()
        let snapshot = self
        try await Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            try snapshot.save(to: sessionDir)
        }.value
    }

    // MARK: - Timeline Placement & Time Mapping

    func maxTransitionDurationMs(at index: Int) -> Int {
        guard index >= 0, index + 1 < clips.count else { return 0 }
        let curOut = clips[index].outputDurationMs
        let nextOut = clips[index + 1].outputDurationMs
        let halfCap = min(Int(floor(Double(curOut) * 0.4)), Int(floor(Double(nextOut) * 0.4)))
        if halfCap < 40 {
            return 0
        }
        return min(StudioClipTransition.maxDurationMs, halfCap)
    }

    func effectiveTransitionMs(at index: Int) -> Int {
        guard index >= 0, index + 1 < clips.count else { return 0 }
        let trans = clips[index].transitionOut
        guard !trans.isNone else { return 0 }
        let maxAllowed = maxTransitionDurationMs(at: index)
        guard maxAllowed >= 40 else { return 0 }
        return min(trans.durationMs, maxAllowed)
    }

    func timelinePlacements() -> [StudioClipPlacement] {
        guard durationMs > 0, !clips.isEmpty else { return [] }
        var result: [StudioClipPlacement] = []
        result.reserveCapacity(clips.count)
        var cursorMs = 0

        for idx in clips.indices {
            let clip = clips[idx]
            let prevTrans = idx > 0 ? clips[idx - 1].transitionOut : .none
            let prevEffective = idx > 0 ? effectiveTransitionMs(at: idx - 1) : 0
            let nextEffective = idx + 1 < clips.count ? effectiveTransitionMs(at: idx) : 0

            let overlapIn = (prevEffective > 0 && prevTrans.kind == .crossDissolve) ? prevEffective : 0
            let overlapOut = (nextEffective > 0 && clip.transitionOut.kind == .crossDissolve) ? nextEffective : 0
            let fadeIn = (prevEffective > 0 && prevTrans.kind == .fadeToBlack) ? max(1, prevEffective / 2) : 0
            let fadeOut = (nextEffective > 0 && clip.transitionOut.kind == .fadeToBlack) ? max(1, nextEffective / 2) : 0

            let outStart = max(0, cursorMs - overlapIn)
            let outEnd = outStart + clip.outputDurationMs
            cursorMs = outEnd

            result.append(
                StudioClipPlacement(
                    clipIndex: idx,
                    clip: clip,
                    outputStartMs: outStart,
                    outputEndMs: outEnd,
                    overlapInMs: overlapIn,
                    overlapOutMs: overlapOut,
                    fadeInMs: fadeIn,
                    fadeOutMs: fadeOut
                )
            )
        }
        return result
    }

    func canSplit(at ms: Int) -> Bool {
        guard durationMs > 0, clips.count < Self.maxClipCount else { return false }
        let minSpan = min(durationMs, Self.minimumClipMs)
        return clips.contains { ms - $0.startMs >= minSpan && $0.endMs - ms >= minSpan }
    }

    func canSplitClip(at index: Int, sourceMs: Int) -> Bool {
        guard durationMs > 0, clips.count < Self.maxClipCount, clips.indices.contains(index) else { return false }
        let clip = clips[index]
        let minSpan = min(durationMs, Self.minimumClipMs)
        guard sourceMs - clip.startMs >= minSpan, clip.endMs - sourceMs >= minSpan else { return false }
        let leftOut = Int((Double(sourceMs - clip.startMs) / clip.clampedSpeed).rounded())
        let rightOut = Int((Double(clip.endMs - sourceMs) / clip.clampedSpeed).rounded())
        let minOut = min(durationMs, Self.minimumOutputClipMs)
        return leftOut >= minOut && rightOut >= minOut
    }

    func clipIndex(atSourceMs ms: Int) -> Int? {
        if let exact = clips.firstIndex(where: { $0.startMs <= ms && ms < $0.endMs }) {
            return exact
        }
        if let trailing = clips.lastIndex(where: { $0.startMs <= ms && ms <= $0.endMs }) {
            return trailing
        }
        return nil
    }

    func mapSourceToOutputMs(_ sourceMs: Int) -> Int {
        mapSourceToOutputMs(sourceMs, preferredClipIndex: nil)
    }

    func mapSourceToOutputMs(_ sourceMs: Int, preferredClipIndex: Int?) -> Int {
        let placements = timelinePlacements()
        guard durationMs > 0, !placements.isEmpty else { return 0 }
        let clamped = min(max(0, sourceMs), durationMs)

        if let preferredClipIndex,
           placements.indices.contains(preferredClipIndex) {
            let p = placements[preferredClipIndex]
            if clamped >= p.clip.startMs && clamped <= p.clip.endMs {
                return mapSource(clamped, within: p)
            }
        }

        if isV1RangeCompatible {
            for p in placements {
                if clamped <= p.clip.startMs {
                    return p.outputStartMs
                }
                if clamped < p.clip.endMs {
                    return mapSource(clamped, within: p)
                }
            }
            return placements.last?.outputEndMs ?? 0
        }

        if let containing = placements.first(where: { clamped >= $0.clip.startMs && clamped < $0.clip.endMs }) {
            return mapSource(clamped, within: containing)
        }
        if let trailing = placements.last(where: { clamped >= $0.clip.startMs && clamped <= $0.clip.endMs }) {
            return mapSource(clamped, within: trailing)
        }

        // Source ms is in a cut gap; snap to the earliest retained boundary >= sourceMs if any, else closest edge.
        if let nextBySource = placements
            .filter({ $0.clip.startMs >= clamped })
            .min(by: { $0.clip.startMs < $1.clip.startMs }) {
            return nextBySource.outputStartMs
        }
        return placements.last?.outputEndMs ?? 0
    }

    func mapOutputToSourceMs(_ outputMs: Int) -> Int {
        location(atOutputMs: outputMs).sourceMs
    }

    func location(atOutputMs outputMs: Int) -> (clipIndex: Int, sourceMs: Int) {
        let placements = timelinePlacements()
        let total = placements.last?.outputEndMs ?? 0
        guard durationMs > 0, !placements.isEmpty, total > 0 else {
            return (0, clips.first?.startMs ?? 0)
        }

        let clamped = min(max(0, outputMs), total)
        if clamped >= total {
            let lastIdx = placements.count - 1
            return (lastIdx, placements[lastIdx].clip.endMs)
        }

        for idx in placements.indices {
            let p = placements[idx]
            let switchOutMs: Int
            if idx + 1 < placements.count {
                let nextP = placements[idx + 1]
                if p.overlapOutMs > 0 {
                    switchOutMs = nextP.outputStartMs + p.overlapOutMs / 2
                } else {
                    switchOutMs = p.outputEndMs
                }
            } else {
                switchOutMs = p.outputEndMs
            }

            if clamped < switchOutMs && clamped >= p.outputStartMs {
                return (p.clipIndex, mapOutput(clamped, within: p))
            }
        }

        // Handle edge where clamped falls inside overlap before next clip's switch point
        for p in placements where clamped >= p.outputStartMs && clamped < p.outputEndMs {
            return (p.clipIndex, mapOutput(clamped, within: p))
        }

        let lastIdx = placements.count - 1
        return (lastIdx, placements[lastIdx].clip.endMs)
    }

    func mapSourceSpanToOutputSpans(startMs: Int, endMs: Int) -> [(startOutputMs: Int, endOutputMs: Int)] {
        guard endMs > startMs else { return [] }
        let placements = timelinePlacements()
        var spans: [(Int, Int)] = []
        for p in placements {
            let overlapStart = max(p.clip.startMs, startMs)
            let overlapEnd = min(p.clip.endMs, endMs)
            guard overlapEnd > overlapStart else { continue }
            let outStart = mapSource(overlapStart, within: p)
            let outEnd = mapSource(overlapEnd, within: p)
            if outEnd > outStart {
                spans.append((outStart, outEnd))
            }
        }
        return spans
    }

    func cutBoundariesMs() -> [Int] {
        var points = Set<Int>([0, max(0, durationMs)])
        for clip in clips {
            points.insert(clip.startMs)
            points.insert(clip.endMs)
        }
        return points.sorted()
    }

    func outputCutBoundariesMs() -> [Int] {
        var points = Set<Int>([0, max(0, keptDurationMs)])
        for p in timelinePlacements() {
            points.insert(p.outputStartMs)
            points.insert(p.outputEndMs)
        }
        return points.sorted()
    }

    func previousBoundaryMs(before ms: Int) -> Int? {
        cutBoundariesMs().last(where: { $0 < ms })
    }

    func nextBoundaryMs(after ms: Int) -> Int? {
        cutBoundariesMs().first(where: { $0 > ms })
    }

    func previousOutputBoundaryMs(before ms: Int) -> Int? {
        outputCutBoundariesMs().last(where: { $0 < ms })
    }

    func nextOutputBoundaryMs(after ms: Int) -> Int? {
        outputCutBoundariesMs().first(where: { $0 > ms })
    }

    // MARK: - Editroom Clip Mutations

    mutating func split(at ms: Int) throws {
        guard let idx = clips.firstIndex(where: { $0.startMs < ms && ms < $0.endMs }) else {
            throw CaptureBridgeError.processFailed("请把播放头移到保留片段内部再分割。")
        }
        try splitClip(at: idx, sourceMs: ms)
    }

    mutating func splitClip(at index: Int, sourceMs: Int) throws {
        guard clips.indices.contains(index) else {
            throw CaptureBridgeError.processFailed("请把播放头移到保留片段内部再分割。")
        }
        let clip = clips[index]
        guard clip.startMs < sourceMs && sourceMs < clip.endMs else {
            throw CaptureBridgeError.processFailed("请把播放头移到保留片段内部再分割。")
        }
        var modified = clips
        let left = StudioClipItem(
            startMs: clip.startMs,
            endMs: sourceMs,
            speed: clip.speed,
            colorGrade: clip.colorGrade,
            transitionOut: .none
        )
        let right = StudioClipItem(
            startMs: sourceMs,
            endMs: clip.endMs,
            speed: clip.speed,
            colorGrade: clip.colorGrade,
            transitionOut: clip.transitionOut
        )
        modified.replaceSubrange(index...index, with: [left, right])
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    @discardableResult
    mutating func duplicateClip(at index: Int) throws -> Int {
        guard clips.indices.contains(index) else {
            throw CaptureBridgeError.processFailed("请先选择一个有效片段。")
        }
        guard clips.count < Self.maxClipCount else {
            throw CaptureBridgeError.processFailed("最多支持 64 个片段，无法继续复制。")
        }
        var modified = clips
        let original = modified[index]
        let trailingTransition = original.transitionOut
        modified[index].transitionOut = .none
        let copy = StudioClipItem(
            startMs: original.startMs,
            endMs: original.endMs,
            speed: original.speed,
            colorGrade: original.colorGrade,
            transitionOut: trailingTransition
        )
        let insertedIndex = index + 1
        modified.insert(copy, at: insertedIndex)
        try replaceClips(modified, requireOrderedNonOverlapping: false)
        return insertedIndex
    }

    mutating func moveClip(from sourceIndex: Int, to destinationIndex: Int) throws {
        guard clips.indices.contains(sourceIndex),
              clips.indices.contains(destinationIndex) else {
            throw CaptureBridgeError.processFailed("片段移动目标索引无效。")
        }
        guard sourceIndex != destinationIndex else { return }
        var modified = clips
        let moved = modified.remove(at: sourceIndex)
        modified.insert(moved, at: destinationIndex)
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    mutating func setSpeed(_ speed: Double, forClipAt index: Int) throws {
        guard clips.indices.contains(index) else {
            throw CaptureBridgeError.processFailed("请先选择一个有效片段。")
        }
        guard speed.isFinite, speed >= StudioClipItem.minSpeed, speed <= StudioClipItem.maxSpeed else {
            throw CaptureBridgeError.processFailed("片段倍速必须在 0.25× 到 4.0× 之间。")
        }
        var modified = clips
        modified[index].speed = StudioClipItem.sanitizeSpeed(speed)
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    mutating func setColorGrade(_ grade: StudioClipColorGrade, forClipAt index: Int) throws {
        guard clips.indices.contains(index) else {
            throw CaptureBridgeError.processFailed("请先选择一个有效片段。")
        }
        var modified = clips
        modified[index].colorGrade = grade.clamped()
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    mutating func applyColorGradeToAll(_ grade: StudioClipColorGrade) throws {
        var modified = clips
        let clamped = grade.clamped()
        for idx in modified.indices {
            modified[idx].colorGrade = clamped
        }
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    mutating func setTransitionOut(_ transition: StudioClipTransition, forClipAt index: Int) throws {
        guard index >= 0 && index + 1 < clips.count else {
            throw CaptureBridgeError.processFailed("转场只能设置在相邻两个片段之间。")
        }
        var modified = clips
        modified[index].transitionOut = transition
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    mutating func trimClip(at index: Int, startMs: Int, endMs: Int) throws {
        guard clips.indices.contains(index) else {
            throw CaptureBridgeError.processFailed("请先选择一个有效片段。")
        }
        var modified = clips
        modified[index].startMs = startMs
        modified[index].endMs = endMs
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    mutating func remove(from start: Int, to end: Int) throws {
        guard start >= 0, start < end, end <= durationMs else {
            throw CaptureBridgeError.processFailed("请先标记有效的入点和出点区间。")
        }
        let modified = clips.flatMap { clip -> [StudioClipItem] in
            if clip.endMs <= start || clip.startMs >= end { return [clip] }
            var parts: [StudioClipItem] = []
            if clip.startMs < min(clip.endMs, start) {
                parts.append(
                    StudioClipItem(
                        startMs: clip.startMs,
                        endMs: min(clip.endMs, start),
                        speed: clip.speed,
                        colorGrade: clip.colorGrade,
                        transitionOut: clip.endMs <= end ? clip.transitionOut : .none
                    )
                )
            }
            if max(clip.startMs, end) < clip.endMs {
                parts.append(
                    StudioClipItem(
                        startMs: max(clip.startMs, end),
                        endMs: clip.endMs,
                        speed: clip.speed,
                        colorGrade: clip.colorGrade,
                        transitionOut: clip.transitionOut
                    )
                )
            }
            return parts
        }
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    mutating func removeClip(at index: Int) throws {
        guard clips.indices.contains(index) else {
            throw CaptureBridgeError.processFailed("请先选择一个有效片段。")
        }
        guard clips.count > 1 else {
            throw CaptureBridgeError.processFailed("至少需要保留 1 个有效片段，无法删除最后一段。")
        }
        var modified = clips
        modified.remove(at: index)
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    mutating func keepOnly(from start: Int, to end: Int) throws {
        guard start >= 0, start < end, end <= durationMs else {
            throw CaptureBridgeError.processFailed("请先标记有效的入点和出点区间。")
        }
        let modified = clips.compactMap { clip -> StudioClipItem? in
            let clippedStart = max(clip.startMs, start)
            let clippedEnd = min(clip.endMs, end)
            guard clippedStart < clippedEnd else { return nil }
            return StudioClipItem(
                startMs: clippedStart,
                endMs: clippedEnd,
                speed: clip.speed,
                colorGrade: clip.colorGrade,
                transitionOut: clip.transitionOut
            )
        }
        try replaceClips(modified, requireOrderedNonOverlapping: false)
    }

    // MARK: - Private Helpers

    private func mapSource(_ sourceMs: Int, within p: StudioClipPlacement) -> Int {
        let srcSpan = max(1, p.clip.sourceDurationMs)
        let outSpan = max(1, p.outputDurationMs)
        let clampedLocal = min(srcSpan, max(0, sourceMs - p.clip.startMs))
        let offsetOut = Int((Double(clampedLocal) / Double(srcSpan) * Double(outSpan)).rounded())
        return p.outputStartMs + min(outSpan, max(0, offsetOut))
    }

    private func mapOutput(_ outputMs: Int, within p: StudioClipPlacement) -> Int {
        let srcSpan = max(0, p.clip.sourceDurationMs)
        let outSpan = max(1, p.outputDurationMs)
        let clampedLocal = min(outSpan, max(0, outputMs - p.outputStartMs))
        let offsetSource = Int((Double(clampedLocal) / Double(outSpan) * Double(srcSpan)).rounded())
        return p.clip.startMs + min(srcSpan, max(0, offsetSource))
    }

    private mutating func replaceClips(
        _ modified: [StudioClipItem],
        requireOrderedNonOverlapping: Bool
    ) throws {
        guard !modified.isEmpty, modified.count <= Self.maxClipCount else {
            throw CaptureBridgeError.processFailed("请保留 1–64 个片段。")
        }
        guard durationMs > 0 else {
            throw CaptureBridgeError.processFailed("原片时长为 0，无法应用剪辑。")
        }

        let minSourceSpan = min(durationMs, Self.minimumClipMs)
        let minOutputSpan = min(durationMs, Self.minimumOutputClipMs)
        var sanitized = modified
        var previousEnd = 0

        for idx in sanitized.indices {
            var clip = sanitized[idx]
            if requireOrderedNonOverlapping && clip.startMs < previousEnd {
                throw CaptureBridgeError.processFailed("片段必须在原片范围内、互不重叠，并至少保留 50 毫秒。")
            }
            guard clip.startMs >= 0,
                  clip.endMs > clip.startMs,
                  clip.endMs <= durationMs,
                  clip.sourceDurationMs >= minSourceSpan else {
                throw CaptureBridgeError.processFailed("片段必须在原片范围内，并至少保留 50 毫秒。")
            }
            clip.speed = StudioClipItem.sanitizeSpeed(clip.speed)
            guard clip.outputDurationMs >= minOutputSpan else {
                throw CaptureBridgeError.processFailed("片段变速后不足 34 毫秒，请降低倍速或加长片段。")
            }
            clip.colorGrade = clip.colorGrade.clamped()
            if idx == sanitized.count - 1 {
                clip.transitionOut = .none
            }
            sanitized[idx] = clip
            previousEnd = clip.endMs
        }

        clips = sanitized
    }

    private static func path(in sessionDir: URL) -> URL {
        sessionDir.appendingPathComponent("edit-draft.json")
    }
}
