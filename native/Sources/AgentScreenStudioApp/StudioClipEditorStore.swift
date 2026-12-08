import AVFoundation
import Foundation
import SwiftUI

@MainActor
final class StudioClipEditorStore: ObservableObject {
    let player = AVPlayer()
    @Published private(set) var privacyTrack: StudioPrivacyTrack?
    @Published private(set) var privacyProblem: String?
    @Published private(set) var privacyReadError: String?
    var permitsRawFrames: Bool { privacyTrack?.masks.isEmpty == true && privacyReadError == nil && privacyProblem == nil }

    func reloadPrivacy() {
        guard let session else { return }
        previewTask?.cancel()
        previewEpoch &+= 1
        teardownCurrentPlayerItem()
        privacyTrack = nil
        privacyProblem = nil
        privacyReadError = nil
        do {
            let events = try StudioPrivacyTrack.events(session)
            let track = try StudioPrivacyTrack.load(session, events: events)
            privacyTrack = track
            do { try track.validate(in: session, events: events) }
            catch { privacyProblem = error.localizedDescription }
        } catch { privacyReadError = "无法读取脱敏轨：\(error.localizedDescription)" }
        if loadedMedia != nil { rebuildActivePlayerItem(preservePosition: true) }
    }

    func savePrivacy(_ candidate: StudioPrivacyTrack, replacing original: StudioPrivacyTrack) throws {
        guard canEditDraft, let session else { throw CaptureBridgeError.processFailed("会话不可编辑。") }
        let events = try StudioPrivacyTrack.events(session)
        guard try StudioPrivacyTrack.load(session, events: events) == original else {
            reloadPrivacy()
            throw CaptureBridgeError.processFailed("脱敏轨已变化，请重新打开后编辑。")
        }
        try candidate.validate(in: session, events: events)
        let url = session.sessionDir.appendingPathComponent(StudioPrivacyTrack.filename)
        guard ![session.manifest.mediaPath, session.manifest.eventsPath].contains(where: {
            session.sessionDir.appendingPathComponent($0).resolvingSymlinksInPath().standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL
        }) else { throw CaptureBridgeError.processFailed("脱敏轨与录制源路径冲突。") }
        try JSONEncoder().encode(candidate).write(to: url, options: .atomic)
        lastExportedURL = nil
        reloadPrivacy()
    }

    @Published private(set) var session: StudioSessionSummary?
    @Published private(set) var draft: StudioClipDraft
    @Published private(set) var savedDraft: StudioClipDraft?

    @Published private(set) var isLoadingDraft: Bool = false
    @Published private(set) var draftError: String?
    @Published private(set) var isLoadingMedia: Bool = false
    @Published private(set) var isPreparingStitchedPreview: Bool = false
    @Published private(set) var mediaError: String?
    @Published private(set) var loadedMedia: StudioClipLoadedMedia?

    @Published var actionProblem: String?
    @Published var statusNote: String?
    @Published private(set) var isSaving: Bool = false
    @Published private(set) var isExportingMP4: Bool = false
    @Published private(set) var exportProgress: Double = 0
    @Published private(set) var lastExportedURL: URL?

    @Published private(set) var undoStack: [StudioClipDraft] = []
    @Published private(set) var redoStack: [StudioClipDraft] = []

    @Published private(set) var positionSourceMs: Double = 0
    @Published private(set) var positionOutputMs: Double = 0
    @Published private(set) var playheadClipIndex: Int = 0
    @Published var inPointMs: Int?
    @Published var outPointMs: Int?
    @Published var selectedClipIndex: Int?
    @Published private(set) var previewStitched: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var isScrubbing: Bool = false
    @Published var timelineZoom: Double = 1.0
    @Published var showUnsavedCloseAlert: Bool = false

    private let maxUndoDepth = 100
    private var replacesCorruptDraft = false
    private var scrubState = StudioClipScrubState()
    private var loadedSessionKey: String?
    private var sessionEpoch: UInt64 = 0
    private var previewEpoch: UInt64 = 0
    private var mutedAudioSources: Set<StudioAudioSource> = []

    private var lastCoalesceKey: String?
    private var lastCoalesceTimeNs: UInt64 = 0

    private var draftTask: Task<Void, Never>?
    private var mediaTask: Task<Void, Never>?
    private var previewTask: Task<Void, Never>?
    private var saveTask: Task<Void, Never>?
    private var exportTask: Task<Void, Never>?

    private var periodicTimeObserver: Any?
    private var timeControlObservation: NSKeyValueObservation?
    private var itemStatusObservation: NSKeyValueObservation?
    private var itemEndObserver: NSObjectProtocol?

    init() {
        draft = StudioClipDraft(durationMs: 0)
        installPlayerObservers()
    }

    var hasUnsavedChanges: Bool {
        replacesCorruptDraft || (savedDraft.map { $0 != draft } ?? draft.isModified)
    }

    var canEditDraft: Bool {
        !isLoadingDraft && draftError == nil && !isSaving && !isExportingMP4 && draft.durationMs > 0
    }

    var canUndo: Bool { !undoStack.isEmpty }
    var canRedo: Bool { !redoStack.isEmpty }

    var selectionRange: Range<Int>? {
        guard let start = inPointMs, let end = outPointMs, start < end else { return nil }
        return start..<end
    }

    var effectiveFps: Double {
        if let media = loadedMedia {
            return media.nominalFps
        }
        return Double(max(1, session?.manifest.fps ?? 30))
    }

    var frameDurationMs: Double {
        1000.0 / max(1.0, effectiveFps)
    }

    var currentFrameIndex: Int {
        Int((positionSourceMs / frameDurationMs).rounded())
    }

    var currentOutputMs: Int {
        if previewStitched {
            return min(max(0, draft.keptDurationMs), max(0, Int(positionOutputMs.rounded())))
        }
        return draft.mapSourceToOutputMs(Int(positionSourceMs.rounded()), preferredClipIndex: selectedClipIndex)
    }

    var activeTargetClipIndex: Int? {
        if let sel = selectedClipIndex, draft.clips.indices.contains(sel) {
            return sel
        }
        if draft.clips.indices.contains(playheadClipIndex) {
            return playheadClipIndex
        }
        return draft.clips.indices.first
    }

    var activeTargetClip: StudioClipItem? {
        guard let idx = activeTargetClipIndex else { return nil }
        return draft.clips[idx]
    }

    var canSplitAtPlayhead: Bool {
        guard canEditDraft else { return false }
        if previewStitched {
            let loc = draft.location(atOutputMs: Int(positionOutputMs.rounded()))
            return draft.canSplitClip(at: loc.clipIndex, sourceMs: loc.sourceMs)
        }
        let sourceMs = Int(positionSourceMs.rounded())
        if let sel = selectedClipIndex, draft.clips.indices.contains(sel),
           draft.canSplitClip(at: sel, sourceMs: sourceMs) {
            return true
        }
        return draft.canSplit(at: sourceMs)
    }

    var canDuplicateActiveClip: Bool {
        canEditDraft
            && draft.clips.count < StudioClipDraft.maxClipCount
            && activeTargetClipIndex != nil
    }

    var canMoveActiveClipLeft: Bool {
        guard canEditDraft, let idx = activeTargetClipIndex else { return false }
        return idx > 0
    }

    var canMoveActiveClipRight: Bool {
        guard canEditDraft, let idx = activeTargetClipIndex else { return false }
        return idx + 1 < draft.clips.count
    }

    var hasPreviousBoundary: Bool {
        if previewStitched {
            return draft.previousOutputBoundaryMs(before: Int(positionOutputMs.rounded())) != nil
        }
        return draft.previousBoundaryMs(before: Int(positionSourceMs.rounded())) != nil
    }

    var hasNextBoundary: Bool {
        if previewStitched {
            return draft.nextOutputBoundaryMs(after: Int(positionOutputMs.rounded())) != nil
        }
        return draft.nextBoundaryMs(after: Int(positionSourceMs.rounded())) != nil
    }

    func loadSession(_ newSession: StudioSessionSummary, force: Bool = false,
                     mutedAudioSources: Set<StudioAudioSource> = []) {
        let key = "\(newSession.sessionId)|\(newSession.rawVideoURL.path)|\(newSession.manifest.durationMs)"
        if !force, loadedSessionKey == key {
            return
        }
        loadedSessionKey = key
        session = newSession
        self.mutedAudioSources = mutedAudioSources

        cancelAllTasks()
        sessionEpoch &+= 1
        previewEpoch &+= 1
        let activeEpoch = sessionEpoch

        teardownCurrentPlayerItem()
        scrubState.reset()
        isScrubbing = false
        isPlaying = false

        let manifestDuration = max(0, Int(clamping: newSession.manifest.durationMs))
        draft = StudioClipDraft(durationMs: manifestDuration)
        savedDraft = nil
        undoStack = []
        redoStack = []
        lastCoalesceKey = nil
        positionSourceMs = 0
        positionOutputMs = 0
        playheadClipIndex = 0
        inPointMs = nil
        outPointMs = nil
        selectedClipIndex = nil
        previewStitched = false
        actionProblem = nil
        statusNote = nil
        draftError = nil
        mediaError = nil
        loadedMedia = nil
        isPreparingStitchedPreview = false
        isSaving = false
        isExportingMP4 = false
        exportProgress = 0
        lastExportedURL = nil
        replacesCorruptDraft = false

        installPlayerObservers()
        reloadPrivacy()
        startDraftLoad(sessionDir: newSession.sessionDir, durationMs: manifestDuration, epoch: activeEpoch)
        startMediaLoad(url: newSession.rawVideoURL, fallbackFps: newSession.manifest.fps, epoch: activeEpoch)
    }

    func retryDraftLoad() {
        guard let session else { return }
        draftTask?.cancel()
        let activeEpoch = sessionEpoch
        let durationMs = max(draft.durationMs, max(0, Int(clamping: session.manifest.durationMs)))
        startDraftLoad(sessionDir: session.sessionDir, durationMs: durationMs, epoch: activeEpoch)
    }

    func resetCorruptDraft() {
        let fallbackDuration = max(draft.durationMs, loadedMedia?.mediaDurationMs ?? 0)
        let fresh = StudioClipDraft(durationMs: fallbackDuration)
        draft = fresh
        savedDraft = fresh
        replacesCorruptDraft = true
        draftError = nil
        actionProblem = nil
        lastCoalesceKey = nil
        statusNote = "已重置为空白剪辑草稿，可继续编辑并保存覆盖损坏文件。"
        syncPlayheadAfterDraftMutation()
        if previewStitched {
            rebuildActivePlayerItem(preservePosition: true)
        }
    }

    func retryMediaLoad() {
        guard let session else { return }
        mediaTask?.cancel()
        previewTask?.cancel()
        previewEpoch &+= 1
        teardownCurrentPlayerItem()
        scrubState.reset()
        isScrubbing = false
        mediaError = nil
        loadedMedia = nil
        startMediaLoad(url: session.rawVideoURL, fallbackFps: session.manifest.fps, epoch: sessionEpoch)
    }

    func teardown() {
        cancelAllTasks()
        sessionEpoch &+= 1
        previewEpoch &+= 1
        loadedSessionKey = nil
        teardownCurrentPlayerItem()
        if let periodicTimeObserver {
            player.removeTimeObserver(periodicTimeObserver)
            self.periodicTimeObserver = nil
        }
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        scrubState.reset()
        isScrubbing = false
        isPlaying = false
        isExportingMP4 = false
    }

    func setPreviewStitched(_ stitched: Bool) {
        guard previewStitched != stitched else { return }
        if stitched {
            let outMs = draft.mapSourceToOutputMs(Int(positionSourceMs.rounded()), preferredClipIndex: selectedClipIndex)
            positionOutputMs = Double(outMs)
            let loc = draft.location(atOutputMs: outMs)
            playheadClipIndex = loc.clipIndex
            positionSourceMs = Double(loc.sourceMs)
        } else {
            let loc = draft.location(atOutputMs: Int(positionOutputMs.rounded()))
            positionSourceMs = Double(loc.sourceMs)
            playheadClipIndex = loc.clipIndex
        }
        previewStitched = stitched
        actionProblem = nil
        mediaError = nil
        if loadedMedia != nil {
            rebuildActivePlayerItem(preservePosition: true)
        }
    }

    func setMutedAudioSources(_ muted: Set<StudioAudioSource>) {
        guard mutedAudioSources != muted else { return }
        mutedAudioSources = muted
        rebuildActivePlayerItem(preservePosition: true)
    }

    func retryStitchedPreview() {
        previewStitched = true
        actionProblem = nil
        mediaError = nil
        if loadedMedia != nil {
            rebuildActivePlayerItem(preservePosition: true)
        } else if !isLoadingMedia {
            retryMediaLoad()
        }
    }

    func togglePlayback() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard previewTask == nil else { return }
        guard let item = player.currentItem, item.status != .failed else {
            if loadedMedia == nil && !isLoadingMedia {
                retryMediaLoad()
            }
            return
        }
        if previewStitched {
            let totalOut = max(0, draft.keptDurationMs)
            if totalOut > 0 && currentOutputMs >= max(0, totalOut - 12) {
                let loc = draft.location(atOutputMs: 0)
                positionOutputMs = 0
                positionSourceMs = Double(loc.sourceMs)
                playheadClipIndex = loc.clipIndex
                dispatchSeek(scrubState.issueExactSeek(playerMs: 0, nowNs: clockNowNs()))
            }
        } else {
            let total = max(0, draft.durationMs)
            if total > 0 && Int(positionSourceMs.rounded()) >= max(0, total - 12) {
                positionSourceMs = 0
                positionOutputMs = Double(draft.mapSourceToOutputMs(0, preferredClipIndex: selectedClipIndex))
                dispatchSeek(scrubState.issueExactSeek(playerMs: 0, nowNs: clockNowNs()))
            }
        }
        player.play()
    }

    func pause() {
        player.pause()
    }

    func beginScrub() {
        guard !isScrubbing else { return }
        pause()
        isScrubbing = true
        scrubState.beginScrub()
    }

    func scrub(toSourceMs rawMs: Double) {
        let clamped = clampSourceMs(rawMs)
        positionSourceMs = clamped
        let outMs = draft.mapSourceToOutputMs(Int(clamped.rounded()), preferredClipIndex: selectedClipIndex)
        positionOutputMs = Double(outMs)
        if let idx = draft.clipIndex(atSourceMs: Int(clamped.rounded())) {
            playheadClipIndex = idx
        }
        let playerMs = previewStitched ? outMs : Int(clamped.rounded())
        let action = scrubState.updateScrub(playerMs: playerMs, nowNs: clockNowNs())
        dispatchSeek(action)
    }

    func endScrub(atSourceMs rawMs: Double? = nil) {
        let clamped = clampSourceMs(rawMs ?? positionSourceMs)
        positionSourceMs = clamped
        let outMs = draft.mapSourceToOutputMs(Int(clamped.rounded()), preferredClipIndex: selectedClipIndex)
        positionOutputMs = Double(outMs)
        if let idx = draft.clipIndex(atSourceMs: Int(clamped.rounded())) {
            playheadClipIndex = idx
        }
        isScrubbing = false
        let playerMs = previewStitched ? outMs : Int(clamped.rounded())
        let action = scrubState.endScrub(playerMs: playerMs, nowNs: clockNowNs())
        dispatchSeek(action)
    }

    func scrub(toOutputMs rawOutMs: Double) {
        let clamped = clampOutputMs(rawOutMs)
        positionOutputMs = clamped
        let loc = draft.location(atOutputMs: Int(clamped.rounded()))
        playheadClipIndex = loc.clipIndex
        positionSourceMs = Double(loc.sourceMs)
        let playerMs = previewStitched ? Int(clamped.rounded()) : loc.sourceMs
        let action = scrubState.updateScrub(playerMs: playerMs, nowNs: clockNowNs())
        dispatchSeek(action)
    }

    func endScrub(atOutputMs rawOutMs: Double? = nil) {
        let clamped = clampOutputMs(rawOutMs ?? positionOutputMs)
        positionOutputMs = clamped
        let loc = draft.location(atOutputMs: Int(clamped.rounded()))
        playheadClipIndex = loc.clipIndex
        positionSourceMs = Double(loc.sourceMs)
        isScrubbing = false
        let playerMs = previewStitched ? Int(clamped.rounded()) : loc.sourceMs
        let action = scrubState.endScrub(playerMs: playerMs, nowNs: clockNowNs())
        dispatchSeek(action)
    }

    func seekExact(toSourceMs rawMs: Double) {
        pause()
        let clamped = clampSourceMs(rawMs)
        positionSourceMs = clamped
        let outMs = draft.mapSourceToOutputMs(Int(clamped.rounded()), preferredClipIndex: selectedClipIndex)
        positionOutputMs = Double(outMs)
        if let idx = draft.clipIndex(atSourceMs: Int(clamped.rounded())) {
            playheadClipIndex = idx
        }
        isScrubbing = false
        let playerMs = previewStitched ? outMs : Int(clamped.rounded())
        let action = scrubState.issueExactSeek(playerMs: playerMs, nowNs: clockNowNs())
        dispatchSeek(action)
    }

    func seekExact(toOutputMs rawOutMs: Double) {
        pause()
        let clamped = clampOutputMs(rawOutMs)
        positionOutputMs = clamped
        let loc = draft.location(atOutputMs: Int(clamped.rounded()))
        playheadClipIndex = loc.clipIndex
        positionSourceMs = Double(loc.sourceMs)
        isScrubbing = false
        let playerMs = previewStitched ? Int(clamped.rounded()) : loc.sourceMs
        let action = scrubState.issueExactSeek(playerMs: playerMs, nowNs: clockNowNs())
        dispatchSeek(action)
    }

    func stepFrames(_ delta: Int) {
        guard delta != 0, draft.durationMs > 0 else { return }
        pause()
        let stepMs = frameDurationMs
        if previewStitched {
            let outNow = positionOutputMs
            let frameIndex = (outNow / stepMs).rounded()
            let nextOut = clampOutputMs((frameIndex + Double(delta)) * stepMs)
            positionOutputMs = nextOut
            let loc = draft.location(atOutputMs: Int(nextOut.rounded()))
            playheadClipIndex = loc.clipIndex
            positionSourceMs = Double(loc.sourceMs)
            dispatchSeek(scrubState.issueExactSeek(playerMs: Int(nextOut.rounded()), nowNs: clockNowNs()))
        } else {
            let frameIndex = (positionSourceMs / stepMs).rounded()
            let nextSource = clampSourceMs((frameIndex + Double(delta)) * stepMs)
            positionSourceMs = nextSource
            positionOutputMs = Double(draft.mapSourceToOutputMs(Int(nextSource.rounded()), preferredClipIndex: selectedClipIndex))
            if let idx = draft.clipIndex(atSourceMs: Int(nextSource.rounded())) {
                playheadClipIndex = idx
            }
            dispatchSeek(scrubState.issueExactSeek(playerMs: Int(nextSource.rounded()), nowNs: clockNowNs()))
        }
    }

    func stepSeconds(_ deltaSeconds: Double) {
        guard deltaSeconds != 0, draft.durationMs > 0 else { return }
        if previewStitched {
            seekExact(toOutputMs: positionOutputMs + deltaSeconds * 1000.0)
        } else {
            seekExact(toSourceMs: positionSourceMs + deltaSeconds * 1000.0)
        }
    }

    func jumpToPreviousBoundary() {
        if previewStitched {
            let current = Int(positionOutputMs.rounded())
            if let target = draft.previousOutputBoundaryMs(before: current) {
                seekExact(toOutputMs: Double(target))
            }
        } else {
            let current = Int(positionSourceMs.rounded())
            if let target = draft.previousBoundaryMs(before: current) {
                seekExact(toSourceMs: Double(target))
            }
        }
    }

    func jumpToNextBoundary() {
        if previewStitched {
            let current = Int(positionOutputMs.rounded())
            if let target = draft.nextOutputBoundaryMs(after: current) {
                seekExact(toOutputMs: Double(target))
            }
        } else {
            let current = Int(positionSourceMs.rounded())
            if let target = draft.nextBoundaryMs(after: current) {
                seekExact(toSourceMs: Double(target))
            }
        }
    }

    func setInPointAtPlayhead() {
        setInPoint(Int(positionSourceMs.rounded()))
    }

    func setOutPointAtPlayhead() {
        setOutPoint(Int(positionSourceMs.rounded()))
    }

    func setInPoint(_ ms: Int) {
        let clamped = min(max(0, ms), draft.durationMs)
        inPointMs = clamped
        if let out = outPointMs, out <= clamped {
            outPointMs = nil
        }
        actionProblem = nil
    }

    func setOutPoint(_ ms: Int) {
        let clamped = min(max(0, ms), draft.durationMs)
        outPointMs = clamped
        if let inPt = inPointMs, inPt >= clamped {
            inPointMs = nil
        }
        actionProblem = nil
    }

    func clearSelection() {
        inPointMs = nil
        outPointMs = nil
        actionProblem = nil
    }

    func selectClip(at index: Int?, seekToStart: Bool = false) {
        if let index, draft.clips.indices.contains(index) {
            selectedClipIndex = index
            playheadClipIndex = index
            if seekToStart {
                let placements = draft.timelinePlacements()
                if placements.indices.contains(index) {
                    if previewStitched {
                        seekExact(toOutputMs: Double(placements[index].outputStartMs))
                    } else {
                        seekExact(toSourceMs: Double(draft.clips[index].startMs))
                    }
                }
            }
        } else {
            selectedClipIndex = nil
        }
    }

    func splitAtPlayhead() {
        if previewStitched {
            let loc = draft.location(atOutputMs: Int(positionOutputMs.rounded()))
            let didSplit = applyDraftEdit(note: "已在序列第 \(loc.clipIndex + 1) 段分割片段") {
                try $0.splitClip(at: loc.clipIndex, sourceMs: loc.sourceMs)
            }
            if didSplit {
                let nextIdx = min(draft.clips.count - 1, loc.clipIndex + 1)
                selectedClipIndex = nextIdx
                playheadClipIndex = nextIdx
            }
        } else {
            let splitMs = Int(positionSourceMs.rounded())
            let preferred = selectedClipIndex
            let didSplit = applyDraftEdit(note: "已在 \(StudioClipTimeFormatter.timecode(ms: splitMs)) 分割片段") {
                if let preferred, $0.canSplitClip(at: preferred, sourceMs: splitMs) {
                    try $0.splitClip(at: preferred, sourceMs: splitMs)
                } else {
                    try $0.split(at: splitMs)
                }
            }
            if didSplit, let idx = draft.clipIndex(atSourceMs: splitMs) {
                selectedClipIndex = idx
                playheadClipIndex = idx
            }
        }
    }

    func duplicateSelectedClip() {
        guard let idx = activeTargetClipIndex else {
            actionProblem = "请先选择一个要复制的片段。"
            return
        }
        var insertedIdx = idx
        let didDup = applyDraftEdit(note: "已复制片段 #\(idx + 1)", ensureStitchedPreview: true) {
            insertedIdx = try $0.duplicateClip(at: idx)
        }
        if didDup {
            selectedClipIndex = insertedIdx
            playheadClipIndex = insertedIdx
        }
    }

    func moveClip(from sourceIndex: Int, to destinationIndex: Int) {
        guard sourceIndex != destinationIndex else { return }
        let didMove = applyDraftEdit(
            note: "已调整片段 #\(sourceIndex + 1) 至位置 #\(destinationIndex + 1)",
            ensureStitchedPreview: true
        ) {
            try $0.moveClip(from: sourceIndex, to: destinationIndex)
        }
        if didMove {
            selectedClipIndex = destinationIndex
            playheadClipIndex = destinationIndex
            let placements = draft.timelinePlacements()
            if placements.indices.contains(destinationIndex) {
                positionOutputMs = Double(placements[destinationIndex].outputStartMs)
                positionSourceMs = Double(placements[destinationIndex].clip.startMs)
                if previewStitched && previewTask == nil {
                    dispatchSeek(scrubState.issueExactSeek(playerMs: placements[destinationIndex].outputStartMs, nowNs: clockNowNs()))
                }
            }
        }
    }

    func moveActiveClip(by delta: Int) {
        guard let idx = activeTargetClipIndex else { return }
        let target = idx + delta
        guard draft.clips.indices.contains(target) else { return }
        moveClip(from: idx, to: target)
    }

    func setClipSpeed(_ speed: Double, forClipAt index: Int? = nil, coalesce: Bool = false) {
        guard let idx = index ?? activeTargetClipIndex, draft.clips.indices.contains(idx) else {
            actionProblem = "请先选择一个有效片段。"
            return
        }
        let label = StudioClipTimeFormatter.speedLabel(speed)
        let key = coalesce ? "speed_\(idx)" : nil
        let ok = applyDraftEdit(
            note: "片段 #\(idx + 1) 变速为 \(label)",
            coalesceKey: key,
            ensureStitchedPreview: true
        ) {
            try $0.setSpeed(speed, forClipAt: idx)
        }
        if ok {
            selectedClipIndex = idx
        }
    }

    func setClipColorGrade(_ grade: StudioClipColorGrade, forClipAt index: Int? = nil, coalesce: Bool = false) {
        guard let idx = index ?? activeTargetClipIndex, draft.clips.indices.contains(idx) else {
            actionProblem = "请先选择一个有效片段。"
            return
        }
        let note: String
        if grade.isIdentity {
            note = "已重置片段 #\(idx + 1) 调色"
        } else if let preset = grade.matchedPreset {
            note = "片段 #\(idx + 1) 已应用「\(preset.title)」调色"
        } else {
            note = "已更新片段 #\(idx + 1) 调色参数"
        }
        let key = coalesce ? "color_\(idx)" : nil
        let ok = applyDraftEdit(
            note: note,
            coalesceKey: key,
            ensureStitchedPreview: true,
            debounceMs: coalesce ? 140 : 70
        ) {
            try $0.setColorGrade(grade, forClipAt: idx)
        }
        if ok {
            selectedClipIndex = idx
        }
    }

    func applyColorGradeToAll(_ grade: StudioClipColorGrade) {
        let note = grade.isIdentity ? "已重置全部片段调色" : "已将当前调色应用到全部 \(draft.clips.count) 个片段"
        _ = applyDraftEdit(note: note, ensureStitchedPreview: true) {
            try $0.applyColorGradeToAll(grade)
        }
    }

    func setTransition(_ transition: StudioClipTransition, afterClipAt index: Int, coalesce: Bool = false) {
        guard index >= 0 && index + 1 < draft.clips.count else {
            actionProblem = "转场只能设置在相邻片段之间。"
            return
        }
        let note: String
        if transition.isNone {
            note = "已取消片段 #\(index + 1) 与 #\(index + 2) 间的转场"
        } else {
            note = "已设置 \(transition.kind.title)（\(transition.durationMs)ms）"
        }
        let key = coalesce ? "trans_\(index)" : nil
        _ = applyDraftEdit(
            note: note,
            coalesceKey: key,
            ensureStitchedPreview: true,
            debounceMs: coalesce ? 140 : 70
        ) {
            try $0.setTransitionOut(transition, forClipAt: index)
        }
    }

    func removeInOutSelection() {
        guard let selectionRange else {
            actionProblem = "请先标记有效的入点与出点区间。"
            return
        }
        guard applyDraftEdit(note: "已删除选中区间 \(StudioClipTimeFormatter.compactSeconds(ms: selectionRange.count))", {
            try $0.remove(from: selectionRange.lowerBound, to: selectionRange.upperBound)
        }) else { return }
        inPointMs = nil
        outPointMs = nil
        if let selectedClipIndex, !draft.clips.indices.contains(selectedClipIndex) {
            self.selectedClipIndex = nil
        }
    }

    func removeSelectedClip() {
        guard let idx = activeTargetClipIndex, draft.clips.indices.contains(idx) else {
            actionProblem = "请先在时间轴点击选择要删除的片段。"
            return
        }
        guard applyDraftEdit(note: "已删除片段 #\(idx + 1)", {
            try $0.removeClip(at: idx)
        }) else { return }
        if draft.clips.indices.contains(idx) {
            selectedClipIndex = idx
        } else {
            selectedClipIndex = draft.clips.indices.last
        }
    }

    func keepOnlyInOutSelection() {
        guard let selectionRange else {
            actionProblem = "请先标记有效的入点与出点区间。"
            return
        }
        guard applyDraftEdit(note: "已裁去选区外内容", {
            try $0.keepOnly(from: selectionRange.lowerBound, to: selectionRange.upperBound)
        }) else { return }
        inPointMs = nil
        outPointMs = nil
        selectedClipIndex = nil
    }

    func resetToFullSource() {
        applyDraftEdit(note: "已还原全部原始时长") {
            $0 = StudioClipDraft(durationMs: $0.durationMs)
        }
        inPointMs = nil
        outPointMs = nil
        selectedClipIndex = nil
        playheadClipIndex = 0
    }

    func undo() {
        guard canEditDraft, let previous = undoStack.popLast() else { return }
        lastCoalesceKey = nil
        redoStack.append(draft)
        if redoStack.count > maxUndoDepth {
            redoStack.removeFirst(redoStack.count - maxUndoDepth)
        }
        draft = previous
        syncPlayheadAfterDraftMutation()
        actionProblem = nil
        statusNote = "已撤销上一步剪辑"
        if previewStitched {
            rebuildActivePlayerItem(preservePosition: true, debounceMs: 70)
        }
    }

    func redo() {
        guard canEditDraft, let next = redoStack.popLast() else { return }
        lastCoalesceKey = nil
        undoStack.append(draft)
        if undoStack.count > maxUndoDepth {
            undoStack.removeFirst(undoStack.count - maxUndoDepth)
        }
        draft = next
        syncPlayheadAfterDraftMutation()
        actionProblem = nil
        statusNote = "已重做剪辑"
        if previewStitched {
            rebuildActivePlayerItem(preservePosition: true, debounceMs: 70)
        }
    }

    func adjustZoom(by factor: Double) {
        let next = min(8.0, max(1.0, timelineZoom * factor))
        timelineZoom = (next * 100).rounded() / 100
    }

    func resetZoom() {
        timelineZoom = 1.0
    }

    func saveDraft(onSave: @escaping () -> Void) {
        guard canEditDraft, hasUnsavedChanges, let session else { return }
        saveTask?.cancel()
        let activeEpoch = sessionEpoch
        let snapshot = draft
        let sessionDir = session.sessionDir
        isSaving = true
        actionProblem = nil

        saveTask = Task { [weak self] in
            do {
                try await snapshot.saveAsync(to: sessionDir)
                guard !Task.isCancelled, let self, self.sessionEpoch == activeEpoch else { return }
                self.savedDraft = snapshot
                self.replacesCorruptDraft = false
                self.isSaving = false
                self.statusNote = "已保存剪辑草稿（\(snapshot.clips.count) 段 · 成片 \(StudioClipTimeFormatter.compactSeconds(ms: snapshot.keptDurationMs))）"
                onSave()
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.sessionEpoch == activeEpoch else { return }
                self.isSaving = false
                self.actionProblem = "保存剪辑草稿失败：\(error.localizedDescription)"
            }
        }
    }

    func exportEditedMP4(to customURL: URL? = nil, render: @escaping (StudioClipDraft) async throws -> URL, onSaveDraft: (() -> Void)? = nil, onRendered: ((StudioMovieProof) -> Void)? = nil) {
        guard canEditDraft, !isExportingMP4, let session else { return }
        if let problem = privacyReadError ?? privacyProblem { actionProblem = problem; return }
        exportTask?.cancel()
        pause()

        let activeEpoch = sessionEpoch
        let snapshot = draft
        let sessionDir = session.sessionDir
        let needsSave = hasUnsavedChanges

        isExportingMP4 = true
        exportProgress = 0
        lastExportedURL = nil
        actionProblem = nil
        statusNote = "正在导出剪辑成片 MP4…"

        exportTask = Task { [weak self] in
            do {
                if needsSave {
                    try await snapshot.saveAsync(to: sessionDir)
                    guard !Task.isCancelled, let self, self.sessionEpoch == activeEpoch else { return }
                    self.savedDraft = snapshot
                    self.replacesCorruptDraft = false
                    onSaveDraft?()
                }

                let movieURL = try await render(snapshot)
                var finalURL = movieURL
                if let customURL, customURL.standardizedFileURL != movieURL.standardizedFileURL {
                    try await StudioMovieExport.copyMovie(movieURL, to: customURL, sessionDir: sessionDir)
                    finalURL = customURL
                }
                let proof: StudioMovieProof?
                if onRendered != nil {
                    do { proof = try await StudioMovieProof.snapshot(of: finalURL) }
                    catch { throw CaptureBridgeError.processFailed("MP4 已导出，但创建审片副本失败：\(error.localizedDescription)") }
                } else { proof = nil }
                try Task.checkCancellation()
                guard let self, self.sessionEpoch == activeEpoch else { return }
                self.isExportingMP4 = false
                self.exportProgress = 1
                self.lastExportedURL = finalURL
                self.statusNote = "成片已导出：\(finalURL.lastPathComponent)"
                if let proof { onRendered?(proof) }
            } catch is CancellationError {
                guard let self, self.sessionEpoch == activeEpoch else { return }
                self.isExportingMP4 = false
                self.exportProgress = 0
                self.statusNote = nil
            } catch {
                guard let self, self.sessionEpoch == activeEpoch else { return }
                self.isExportingMP4 = false
                self.exportProgress = 0
                self.statusNote = nil
                self.actionProblem = error.localizedDescription
            }
        }
    }

    // MARK: - Private Async Loading & Player Coordination

    private func startDraftLoad(sessionDir: URL, durationMs: Int, epoch: UInt64) {
        isLoadingDraft = true
        draftError = nil
        draftTask = Task { [weak self] in
            do {
                let loaded = try await StudioClipDraft.loadAsync(from: sessionDir, durationMs: durationMs)
                guard !Task.isCancelled, let self, self.sessionEpoch == epoch else { return }
                self.draft = loaded
                self.savedDraft = loaded
                self.isLoadingDraft = false
                self.draftError = nil
                self.syncPlayheadAfterDraftMutation()
                if self.previewStitched, self.loadedMedia != nil {
                    self.rebuildActivePlayerItem(preservePosition: true)
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.sessionEpoch == epoch else { return }
                self.isLoadingDraft = false
                self.draftError = "无法读取剪辑草稿：\(error.localizedDescription)"
            }
        }
    }

    private func startMediaLoad(url: URL, fallbackFps: Int, epoch: UInt64) {
        isLoadingMedia = true
        mediaError = nil
        mediaTask = Task { [weak self] in
            do {
                let metadata = try await StudioClipMediaLoader.loadMediaMetadata(url: url, fallbackFps: fallbackFps)
                guard !Task.isCancelled, let self, self.sessionEpoch == epoch else { return }
                self.loadedMedia = metadata
                if self.draft.durationMs <= 0 && metadata.mediaDurationMs > 0 {
                    let recovered = StudioClipDraft(durationMs: metadata.mediaDurationMs)
                    self.draft = recovered
                    if self.savedDraft == nil {
                        self.savedDraft = recovered
                    }
                }
                self.isLoadingMedia = false
                self.rebuildActivePlayerItem(preservePosition: true)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.sessionEpoch == epoch else { return }
                self.isLoadingMedia = false
                self.mediaError = error.localizedDescription
            }
        }
    }

    private func rebuildActivePlayerItem(preservePosition: Bool, debounceMs: Int = 0) {
        guard let media = loadedMedia else { return }
        previewTask?.cancel()
        previewEpoch &+= 1

        let activeSessionEpoch = sessionEpoch
        let activePreviewEpoch = previewEpoch
        let stitched = previewStitched
        let snapshotDraft = draft
        let targetFps = effectiveFps
        guard permitsRawFrames else {
            teardownCurrentPlayerItem()
            isPreparingStitchedPreview = false
            mediaError = privacyReadError ?? privacyProblem ?? "脱敏轨已启用。原片和拼接实时预览暂不可用，请导出成片核对遮罩、剪接和转场。"
            return
        }
        let audioTracks = session?.manifest.audioTracks
        let muted = mutedAudioSources
        pause()
        mediaError = nil
        isPreparingStitchedPreview = stitched

        previewTask = Task { [weak self] in
            do {
                if debounceMs > 0 {
                    try await Task.sleep(for: .milliseconds(debounceMs))
                }
                try Task.checkCancellation()

                let preparedItem: AVPlayerItem
                if stitched {
                    let composed = try await StudioClipMediaLoader.buildEditedComposition(
                        url: media.url,
                        draft: snapshotDraft,
                        fps: targetFps,
                        audioTracks: audioTracks,
                        mutedAudioSources: muted
                    )
                    try Task.checkCancellation()
                    let item = AVPlayerItem(asset: composed.composition)
                    if let videoComposition = composed.videoComposition {
                        item.videoComposition = videoComposition
                    }
                    if let audioMix = composed.audioMix {
                        item.audioMix = audioMix
                    }
                    item.audioTimePitchAlgorithm = .timeDomain
                    preparedItem = item
                } else {
                    let asset = try await StudioClipMediaLoader.prepareSourceAsset(url: media.url)
                    try Task.checkCancellation()
                    preparedItem = AVPlayerItem(
                        asset: asset,
                        automaticallyLoadedAssetKeys: ["playable", "duration", "tracks"]
                    )
                    if let audioTracks {
                        let ids = try await StudioPlaybackAudio.trackIDs(asset: asset, descriptors: audioTracks)
                        if !ids.isEmpty { preparedItem.audioMix = StudioPlaybackAudio.mix(ids, muted: muted) }
                    }
                }

                guard !Task.isCancelled,
                      let self,
                      self.sessionEpoch == activeSessionEpoch,
                      self.previewEpoch == activePreviewEpoch else {
                    return
                }

                let initialPlayerMs: Int
                if stitched {
                    initialPlayerMs = preservePosition
                        ? min(snapshotDraft.keptDurationMs, max(0, Int(self.positionOutputMs.rounded())))
                        : 0
                } else {
                    let clampedSource = self.clampSourceMs(preservePosition ? self.positionSourceMs : 0)
                    initialPlayerMs = Int(clampedSource.rounded())
                }

                self.previewTask = nil
                self.installPlayerItem(preparedItem, seekToPlayerMs: initialPlayerMs)
                self.isPreparingStitchedPreview = false
            } catch is CancellationError {
                return
            } catch {
                guard let self,
                      self.sessionEpoch == activeSessionEpoch,
                      self.previewEpoch == activePreviewEpoch else {
                    return
                }
                self.previewTask = nil
                self.isPreparingStitchedPreview = false
                self.teardownCurrentPlayerItem()
                self.mediaError = stitched
                    ? "构建连续拼接预览失败：\(error.localizedDescription)"
                    : "加载视频播放器失败：\(error.localizedDescription)"
            }
        }
    }

    private func installPlayerObservers() {
        if periodicTimeObserver == nil {
            periodicTimeObserver = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 30),
                queue: .main
            ) { [weak self] time in
                Task { @MainActor [weak self] in
                    self?.handlePeriodicTime(time)
                }
            }
        }
        if timeControlObservation == nil {
            timeControlObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] player, _ in
                let playing = player.timeControlStatus == .playing
                Task { @MainActor [weak self] in
                    self?.isPlaying = playing
                }
            }
        }
    }

    private func installPlayerItem(_ item: AVPlayerItem, seekToPlayerMs: Int) {
        teardownCurrentPlayerItem()
        scrubState.reset()

        let activeSessionEpoch = sessionEpoch
        let activePreviewEpoch = previewEpoch
        itemStatusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            guard observedItem.status == .failed else { return }
            let message = observedItem.error?.localizedDescription ?? "媒体解码失败"
            Task { @MainActor [weak self] in
                guard let self,
                      self.sessionEpoch == activeSessionEpoch,
                      self.previewEpoch == activePreviewEpoch else {
                    return
                }
                self.mediaError = "播放失败：\(message)"
                self.isPlaying = false
            }
        }

        itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.sessionEpoch == activeSessionEpoch,
                      self.previewEpoch == activePreviewEpoch else {
                    return
                }
                self.isPlaying = false
                if self.previewStitched {
                    let endOut = self.draft.keptDurationMs
                    self.positionOutputMs = Double(endOut)
                    self.positionSourceMs = Double(self.draft.clips.last?.endMs ?? self.draft.durationMs)
                    self.playheadClipIndex = max(0, self.draft.clips.count - 1)
                } else {
                    self.positionSourceMs = Double(self.draft.durationMs)
                    self.positionOutputMs = Double(self.draft.keptDurationMs)
                }
            }
        }

        player.replaceCurrentItem(with: item)
        dispatchSeek(scrubState.issueExactSeek(playerMs: seekToPlayerMs, nowNs: clockNowNs()))
    }

    private func teardownCurrentPlayerItem() {
        itemStatusObservation?.invalidate()
        itemStatusObservation = nil
        if let itemEndObserver {
            NotificationCenter.default.removeObserver(itemEndObserver)
            self.itemEndObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func cancelAllTasks() {
        draftTask?.cancel()
        draftTask = nil
        mediaTask?.cancel()
        mediaTask = nil
        previewTask?.cancel()
        previewTask = nil
        saveTask?.cancel()
        saveTask = nil
        exportTask?.cancel()
        exportTask = nil
    }

    private func handlePeriodicTime(_ time: CMTime) {
        guard !isScrubbing, !scrubState.isSeekInFlight, time.seconds.isFinite else { return }
        guard player.rate != 0 else { return }
        let playerMs = max(0, Int((time.seconds * 1000.0).rounded()))
        if previewStitched {
            let clampedOut = min(max(0, draft.keptDurationMs), playerMs)
            positionOutputMs = Double(clampedOut)
            let loc = draft.location(atOutputMs: clampedOut)
            playheadClipIndex = loc.clipIndex
            positionSourceMs = Double(loc.sourceMs)
        } else {
            let clamped = clampSourceMs(Double(playerMs))
            positionSourceMs = clamped
            positionOutputMs = Double(draft.mapSourceToOutputMs(Int(clamped.rounded()), preferredClipIndex: selectedClipIndex))
            if let idx = draft.clipIndex(atSourceMs: Int(clamped.rounded())) {
                playheadClipIndex = idx
            }
        }
    }

    private func dispatchSeek(_ action: StudioClipScrubAction) {
        switch action {
        case .none:
            return
        case .seekCoarse(let targetMs, let requestId):
            executePlayerSeek(
                toPlayerMs: targetMs,
                tolerance: .positiveInfinity,
                requestId: requestId
            )
        case .seekExact(let targetMs, let requestId):
            executePlayerSeek(
                toPlayerMs: targetMs,
                tolerance: .zero,
                requestId: requestId
            )
        }
    }

    private func executePlayerSeek(toPlayerMs targetMs: Int, tolerance: CMTime, requestId: UInt64) {
        guard previewTask == nil, let item = player.currentItem, item.status != .failed else {
            _ = scrubState.completeSeek(requestId: requestId, nowNs: clockNowNs())
            return
        }
        let targetTime = CMTime(value: Int64(max(0, targetMs)), timescale: 1000)
        let activeSessionEpoch = sessionEpoch
        let activePreviewEpoch = previewEpoch
        player.seek(to: targetTime, toleranceBefore: tolerance, toleranceAfter: tolerance) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self,
                      self.sessionEpoch == activeSessionEpoch,
                      self.previewEpoch == activePreviewEpoch else {
                    return
                }
                let followUp = self.scrubState.completeSeek(requestId: requestId, nowNs: self.clockNowNs())
                self.dispatchSeek(followUp)
            }
        }
    }

    @discardableResult
    private func applyDraftEdit(
        note: String,
        coalesceKey: String? = nil,
        ensureStitchedPreview: Bool = false,
        debounceMs: Int = 70,
        _ mutation: (inout StudioClipDraft) throws -> Void
    ) -> Bool {
        guard canEditDraft else { return false }
        do {
            var candidate = draft
            try mutation(&candidate)
            guard candidate != draft else {
                actionProblem = nil
                return false
            }

            let now = clockNowNs()
            let canCoalesce: Bool
            if let coalesceKey,
               coalesceKey == lastCoalesceKey,
               now >= lastCoalesceTimeNs,
               now - lastCoalesceTimeNs < 700_000_000,
               !undoStack.isEmpty {
                canCoalesce = true
            } else {
                canCoalesce = false
            }

            if !canCoalesce {
                undoStack.append(draft)
                if undoStack.count > maxUndoDepth {
                    undoStack.removeFirst(undoStack.count - maxUndoDepth)
                }
            }
            lastCoalesceKey = coalesceKey
            lastCoalesceTimeNs = now

            redoStack.removeAll()
            draft = candidate
            syncPlayheadAfterDraftMutation()
            actionProblem = nil
            statusNote = note

            if ensureStitchedPreview && !previewStitched && loadedMedia != nil {
                previewStitched = true
                rebuildActivePlayerItem(preservePosition: true, debounceMs: debounceMs)
            } else if previewStitched {
                rebuildActivePlayerItem(preservePosition: true, debounceMs: debounceMs)
            }
            return true
        } catch {
            actionProblem = error.localizedDescription
            return false
        }
    }

    private func syncPlayheadAfterDraftMutation() {
        let maxSource = max(0, draft.durationMs)
        let maxOut = max(0, draft.keptDurationMs)
        positionSourceMs = clampSourceMs(positionSourceMs)
        positionOutputMs = min(Double(maxOut), max(0, positionOutputMs))

        if previewStitched {
            let loc = draft.location(atOutputMs: Int(positionOutputMs.rounded()))
            playheadClipIndex = loc.clipIndex
            positionSourceMs = Double(loc.sourceMs)
        } else {
            positionOutputMs = Double(draft.mapSourceToOutputMs(Int(positionSourceMs.rounded()), preferredClipIndex: selectedClipIndex))
            if let idx = draft.clipIndex(atSourceMs: Int(positionSourceMs.rounded())) {
                playheadClipIndex = idx
            } else {
                playheadClipIndex = 0
            }
        }

        if let inPt = inPointMs, inPt > maxSource {
            inPointMs = maxSource
        }
        if let outPt = outPointMs, outPt > maxSource {
            outPointMs = maxSource
        }
        if let inPt = inPointMs, let outPt = outPointMs, inPt >= outPt {
            outPointMs = nil
        }
        if let idx = selectedClipIndex, !draft.clips.indices.contains(idx) {
            selectedClipIndex = draft.clips.indices.last
        }
    }

    private func clampSourceMs(_ rawMs: Double) -> Double {
        min(Double(max(0, draft.durationMs)), max(0, rawMs))
    }

    private func clampOutputMs(_ rawMs: Double) -> Double {
        min(Double(max(0, draft.keptDurationMs)), max(0, rawMs))
    }

    private func targetPlayerMs(forSourceMs sourceMs: Double) -> Int {
        let clampedInt = Int(clampSourceMs(sourceMs).rounded())
        return previewStitched
            ? draft.mapSourceToOutputMs(clampedInt, preferredClipIndex: selectedClipIndex)
            : clampedInt
    }

    private func clockNowNs() -> UInt64 {
        DispatchTime.now().uptimeNanoseconds
    }
}
