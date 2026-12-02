import AppKit
import CoreGraphics
import Foundation

struct StudioPermissionStatus: Codable, Equatable, Sendable {
    let screenRecording: Bool
    let accessibility: Bool
    let microphone: Bool

    private enum CodingKeys: String, CodingKey {
        case screenRecording
        case accessibility
        case microphone
    }

    init(screenRecording: Bool, accessibility: Bool, microphone: Bool = false) {
        self.screenRecording = screenRecording
        self.accessibility = accessibility
        self.microphone = microphone
    }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        screenRecording = try values.decode(Bool.self, forKey: .screenRecording)
        accessibility = try values.decode(Bool.self, forKey: .accessibility)
        microphone = try values.decodeIfPresent(Bool.self, forKey: .microphone) ?? false
    }
}

struct StudioRectBox: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

struct StudioPoint2D: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
}

enum StudioCaptureMode: String, Codable, CaseIterable, Identifiable, Sendable {
    case window
    case display

    var id: String { rawValue }

    var title: String {
        switch self {
        case .window: return "单应用窗口"
        case .display: return "全屏多应用切换"
        }
    }
}

struct StudioDisplayInfo: Codable, Equatable, Identifiable, Sendable {
    let displayId: UInt32
    let bounds: StudioRectBox
    let pixelWidth: Int
    let pixelHeight: Int
    let scaleFactor: Double
    let isMain: Bool
    let name: String?

    var id: UInt32 { displayId }

    var displayTitle: String {
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if trimmed.isEmpty {
            return isMain ? "主显示器 (ID \(displayId))" : "显示器 \(displayId)"
        }
        return isMain ? "\(trimmed) (主屏)" : trimmed
    }
}

struct StudioWindowInfo: Codable, Equatable, Identifiable, Sendable {
    let windowId: UInt32
    let pid: Int32
    let appName: String
    let bundleId: String?
    let title: String
    let bounds: StudioRectBox
    let isOnScreen: Bool
    let layer: Int

    var id: UInt32 { windowId }

    var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return "\(appName) (WID \(windowId))"
        }
        return trimmed
    }
}

struct StudioGeometryEpochInfo: Codable, Equatable, Sendable {
    let geometryEpoch: Int
    let startPtsUs: Int64
    let bounds: StudioRectBox
    let scaleFactor: Double
}

struct StudioRecordedCamera: Codable, Equatable, Sendable {
    let mediaPath: String
    let startOffsetMs: Int
}

struct StudioSessionManifest: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let sessionId: String
    let createdAt: String
    let durationMs: Int64
    let durationUs: Int64?
    let fps: Int
    let sourceWidth: Int
    let sourceHeight: Int
    let scaleFactor: Double
    let window: StudioWindowInfo
    let showsCursor: Bool
    let mediaPath: String
    let eventsPath: String
    let geometryEpochs: [StudioGeometryEpochInfo]?
    let captureMode: String?
    let display: StudioDisplayInfo?
    let excludedBundleIds: [String]?
    var audioTracks: [StudioAudioTrack]? = nil
    var cameraTrack: StudioRecordedCamera? = nil
}

struct StudioFocusEvent: Codable, Equatable, Sendable {
    let seq: Int
    let actionId: String
    let phase: String
    let ptsUs: Int64
    let geometryEpoch: Int
    let space: String
    let bbox: StudioRectBox?
    let cursor: StudioPoint2D?
    let click: Bool?
    let semanticLabel: String?
    let appBundleId: String?
    let appPid: Int32?
    let windowId: UInt32?
    let origin: String?
}

struct StudioZoomPoint: Codable, Equatable, Sendable {
    let tMs: Int
    let x: Double
    let y: Double
    let scale: Double
    let easing: String
    var interpolation: String? = nil
}

struct StudioZoomSegment: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let startMs: Int
    let endMs: Int
    let reason: String?
    let points: [StudioZoomPoint]

    var keyframes: [StudioZoomPoint] { points }

    var peakScale: Double {
        points.map(\.scale).max() ?? 1.0
    }

    enum CodingKeys: String, CodingKey {
        case id
        case startMs
        case endMs
        case reason
        case points
        case keyframes
    }

    init(
        id: String,
        startMs: Int,
        endMs: Int,
        reason: String?,
        points: [StudioZoomPoint]
    ) {
        self.id = id
        self.startMs = startMs
        self.endMs = endMs
        self.reason = reason
        self.points = points
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.startMs = try container.decode(Int.self, forKey: .startMs)
        self.endMs = try container.decode(Int.self, forKey: .endMs)
        self.reason = try container.decodeIfPresent(String.self, forKey: .reason)
        if let pts = try container.decodeIfPresent([StudioZoomPoint].self, forKey: .points) {
            self.points = pts
        } else if let legacy = try container.decodeIfPresent([StudioZoomPoint].self, forKey: .keyframes) {
            self.points = legacy
        } else {
            throw DecodingError.keyNotFound(
                CodingKeys.points,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Expected 'points' or legacy 'keyframes' array in StudioZoomSegment"
                )
            )
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(startMs, forKey: .startMs)
        try container.encode(endMs, forKey: .endMs)
        try container.encodeIfPresent(reason, forKey: .reason)
        try container.encode(points, forKey: .points)
    }
}

struct StudioCameraPlan: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let sessionId: String
    let durationMs: Int
    let zoomSegments: [StudioZoomSegment]
}

struct StudioTimelineClip: Equatable, Identifiable, Sendable {
    let id: String
    let sourceStartMs: Int
    let sourceEndMs: Int
    let speed: Double
    let reason: String?

    var outputDurationMs: Int {
        let span = max(0, sourceEndMs - sourceStartMs)
        return max(0, Int((Double(span) / max(0.1, speed)).rounded()))
    }
}

struct StudioTimelineProject: Codable, Equatable, Sendable {
    let schemaVersion: Int
    let sessionId: String
    let sourceDurationMs: Int
    let outputDurationMs: Int
    let clips: [StudioTimelineClip]

    enum CodingKeys: String, CodingKey {
        case schemaVersion
        case sessionId
        case source
        case sourceDurationMs
        case sourceDurationUs
        case outputDurationMs
        case editedDurationMs
        case outputDurationUs
        case clips
    }

    private struct SourceSummary: Decodable {
        let durationMs: Double?
        let durationUs: Double?
    }

    private struct RawClip: Decodable {
        let id: String?
        let sourceStartMs: Double?
        let sourceEndMs: Double?
        let sourceStartUs: Double?
        let sourceEndUs: Double?
        let speed: Double?
        let reason: String?
        let kind: String?
    }

    private static func roundedNonNegativeInt(_ value: Double?) -> Int? {
        guard let value, value.isFinite else { return nil }
        return max(0, Int(value.rounded()))
    }

    init(
        schemaVersion: Int,
        sessionId: String,
        sourceDurationMs: Int,
        outputDurationMs: Int,
        clips: [StudioTimelineClip]
    ) {
        self.schemaVersion = schemaVersion
        self.sessionId = sessionId
        self.sourceDurationMs = sourceDurationMs
        self.outputDurationMs = outputDurationMs
        self.clips = clips
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.sessionId = try container.decode(String.self, forKey: .sessionId)

        let sourceMeta = try container.decodeIfPresent(SourceSummary.self, forKey: .source)
        let directSourceMs = try container.decodeIfPresent(Double.self, forKey: .sourceDurationMs)
        let directSourceUs = try container.decodeIfPresent(Double.self, forKey: .sourceDurationUs)
        if let ms = Self.roundedNonNegativeInt(sourceMeta?.durationMs ?? directSourceMs) {
            self.sourceDurationMs = ms
        } else if let us = sourceMeta?.durationUs ?? directSourceUs, us.isFinite {
            self.sourceDurationMs = max(0, Int((us / 1000.0).rounded()))
        } else {
            self.sourceDurationMs = 0
        }

        let rawClips = try container.decodeIfPresent([RawClip].self, forKey: .clips) ?? []
        var parsedClips: [StudioTimelineClip] = []
        parsedClips.reserveCapacity(rawClips.count)
        for (idx, raw) in rawClips.enumerated() {
            let startMs: Int
            if let sMs = Self.roundedNonNegativeInt(raw.sourceStartMs) {
                startMs = sMs
            } else if let sUs = raw.sourceStartUs, sUs.isFinite {
                startMs = max(0, Int((sUs / 1000.0).rounded()))
            } else {
                startMs = 0
            }

            let endMs: Int
            if let eMs = Self.roundedNonNegativeInt(raw.sourceEndMs) {
                endMs = eMs
            } else if let eUs = raw.sourceEndUs, eUs.isFinite {
                endMs = max(0, Int((eUs / 1000.0).rounded()))
            } else {
                endMs = startMs
            }

            parsedClips.append(StudioTimelineClip(
                id: raw.id ?? "c\(idx + 1)",
                sourceStartMs: max(0, startMs),
                sourceEndMs: max(startMs, endMs),
                speed: raw.speed ?? 1.0,
                reason: raw.reason ?? raw.kind
            ))
        }
        self.clips = parsedClips

        let directOutMs = try container.decodeIfPresent(Double.self, forKey: .outputDurationMs)
        let directEditedMs = try container.decodeIfPresent(Double.self, forKey: .editedDurationMs)
        if let outMs = Self.roundedNonNegativeInt(directOutMs ?? directEditedMs) {
            self.outputDurationMs = outMs
        } else if let outUs = try container.decodeIfPresent(Double.self, forKey: .outputDurationUs), outUs.isFinite {
            self.outputDurationMs = max(0, Int((outUs / 1000.0).rounded()))
        } else {
            self.outputDurationMs = parsedClips.reduce(0) { $0 + $1.outputDurationMs }
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(schemaVersion, forKey: .schemaVersion)
        try container.encode(sessionId, forKey: .sessionId)
        try container.encode(sourceDurationMs, forKey: .sourceDurationMs)
        try container.encode(outputDurationMs, forKey: .outputDurationMs)
        // Encode minimal clip representations
        struct EncClip: Encodable {
            let id: String
            let sourceStartMs: Int
            let sourceEndMs: Int
            let speed: Double
            let reason: String?
        }
        try container.encode(
            clips.map { EncClip(id: $0.id, sourceStartMs: $0.sourceStartMs, sourceEndMs: $0.sourceEndMs, speed: $0.speed, reason: $0.reason) },
            forKey: .clips
        )
    }
}

struct StudioExportResponse: Codable, Equatable, Sendable {
    let ok: Bool
    let sessionId: String?
    let sessionDir: String?
    let manifestPath: String?
    let cameraPlanPath: String?
    let ffmpegRecipePath: String?
    let hyperframesScenePath: String?
    let timelineProjectPath: String?
    var encodedVideoPath: String?
    let encoder: String?
    let planningMs: Int?
    var encodingMs: Int?
    let durationMs: Int64?
    let sourceDurationMs: Int64?
    var editedDurationMs: Int64?
    let eventCount: Int?
    let zoomSegmentCount: Int?
    let maskCount: Int?
    let code: String?
    let message: String?

    enum CodingKeys: String, CodingKey {
        case ok
        case sessionId
        case sessionDir
        case manifestPath
        case cameraPlanPath
        case ffmpegRecipePath
        case hyperframesScenePath
        case timelineProjectPath
        case encodedVideoPath
        case encoder
        case planningMs
        case encodingMs
        case durationMs
        case sourceDurationMs
        case editedDurationMs
        case eventCount
        case zoomSegmentCount
        case maskCount
        case code
        case message
    }

    private static func roundedInt64(_ value: Double?) -> Int64? {
        guard let value, value.isFinite else { return nil }
        return Int64(value.rounded())
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.ok = try container.decode(Bool.self, forKey: .ok)
        self.sessionId = try container.decodeIfPresent(String.self, forKey: .sessionId)
        self.sessionDir = try container.decodeIfPresent(String.self, forKey: .sessionDir)
        self.manifestPath = try container.decodeIfPresent(String.self, forKey: .manifestPath)
        self.cameraPlanPath = try container.decodeIfPresent(String.self, forKey: .cameraPlanPath)
        self.ffmpegRecipePath = try container.decodeIfPresent(String.self, forKey: .ffmpegRecipePath)
        self.hyperframesScenePath = try container.decodeIfPresent(String.self, forKey: .hyperframesScenePath)
        self.timelineProjectPath = try container.decodeIfPresent(String.self, forKey: .timelineProjectPath)
        self.encodedVideoPath = try container.decodeIfPresent(String.self, forKey: .encodedVideoPath)
        self.encoder = try container.decodeIfPresent(String.self, forKey: .encoder)
        self.planningMs = try container.decodeIfPresent(Int.self, forKey: .planningMs)
        self.encodingMs = try container.decodeIfPresent(Int.self, forKey: .encodingMs)
        self.durationMs = Self.roundedInt64(try container.decodeIfPresent(Double.self, forKey: .durationMs))
        self.sourceDurationMs = Self.roundedInt64(try container.decodeIfPresent(Double.self, forKey: .sourceDurationMs))
        self.editedDurationMs = Self.roundedInt64(try container.decodeIfPresent(Double.self, forKey: .editedDurationMs))
        self.eventCount = try container.decodeIfPresent(Int.self, forKey: .eventCount)
        self.zoomSegmentCount = try container.decodeIfPresent(Int.self, forKey: .zoomSegmentCount)
        self.maskCount = try container.decodeIfPresent(Int.self, forKey: .maskCount)
        self.code = try container.decodeIfPresent(String.self, forKey: .code)
        self.message = try container.decodeIfPresent(String.self, forKey: .message)
    }
}

struct StudioRecordErrorPayload: Codable, Equatable, Sendable {
    let code: String
    let message: String
}

struct StudioRecordLineEnvelope: Codable, Sendable {
    let type: String?
    let requestId: String?
    let status: String?
    let sessionId: String?
    let windowId: UInt32?
    let captureMode: String?
    let displayId: UInt32?
    let outDir: String?
    let geometryEpoch: Int?
    let manifestPath: String?
    let ok: Bool?
    let error: StudioRecordErrorPayload?
    let source: StudioAudioSource?
    let message: String?
    let interrupted: Bool?
}

struct StudioSessionSummary: Identifiable, Equatable, Sendable {
    let sessionId: String
    let sessionDir: URL
    let manifest: StudioSessionManifest
    let rawVideoURL: URL
    let editedVideoURL: URL?
    let cameraPlan: StudioCameraPlan?
    let timelineProject: StudioTimelineProject?
    let eventCount: Int
    let zoomSegmentCount: Int

    var id: String { sessionDir.path }

    var isDisplayCapture: Bool {
        manifest.captureMode == "display"
    }

    var hasRecordedPrivacyOrUnreadableEvents = true
    var missingRequestedCameraTrack = false
    var blocksUnverifiedPlayback: Bool {
        let path = sessionDir.appendingPathComponent(StudioPrivacyTrack.filename).path
        return hasRecordedPrivacyOrUnreadableEvents || FileManager.default.fileExists(atPath: path)
            || (try? FileManager.default.destinationOfSymbolicLink(atPath: path)) != nil
    }

    // A playback fallback is never a finished movie. Old exports have no privacy-track provenance.
    var editedCopyURL: URL? {
        guard !blocksUnverifiedPlayback, let editedVideoURL,
              FileManager.default.fileExists(atPath: editedVideoURL.path),
              editedVideoURL.resolvingSymlinksInPath().standardizedFileURL != rawVideoURL.resolvingSymlinksInPath().standardizedFileURL,
              (try? editedVideoURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])).map({
                  $0.isRegularFile == true && $0.isSymbolicLink == false
              }) == true else { return nil }
        return editedVideoURL
    }

    var preferredPlaybackURL: URL? {
        guard !blocksUnverifiedPlayback else { return nil }
        if let edited = editedVideoURL, FileManager.default.fileExists(atPath: edited.path) {
            return edited
        }
        if FileManager.default.fileExists(atPath: rawVideoURL.path) {
            return rawVideoURL
        }
        return nil
    }
}

enum StudioSection: String, CaseIterable, Identifiable, Sendable {
    case recorder
    case sessions
    case environment

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recorder: return "录制工作台"
        case .sessions: return "成片与会话"
        case .environment: return "环境与 MCP"
        }
    }

    var systemImage: String {
        switch self {
        case .recorder: return "record.circle"
        case .sessions: return "film.stack"
        case .environment: return "slider.horizontal.3"
        }
    }
}

enum StudioRecordingState: Equatable, Sendable {
    case idle
    case starting
    case recording(sessionId: String, windowTitle: String)
    case stopping
    case exporting

    var isBusy: Bool {
        if case .idle = self { return false }
        return true
    }

    var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }

    var label: String {
        switch self {
        case .idle:
            return "就绪"
        case .starting:
            return "正在启动录制..."
        case .recording(_, let title):
            return "录制中 · \(title)"
        case .stopping:
            return "正在封装原片..."
        case .exporting:
            return "正在规划运镜并合成 MP4..."
        }
    }
}

enum ExportResolutionPreset: String, CaseIterable, Identifiable, Sendable {
    case fhd1080p = "1080p"
    case uhd4k = "4k"
    case hd720p = "720p"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .fhd1080p: return "1920 × 1080 (FHD)"
        case .uhd4k: return "3840 × 2160 (4K)"
        case .hd720p: return "1280 × 720 (HD)"
        }
    }

    var dimensions: (width: Int, height: Int) {
        switch self {
        case .fhd1080p: return (1920, 1080)
        case .uhd4k: return (3840, 2160)
        case .hd720p: return (1280, 720)
        }
    }
}

enum ExportCameraStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case cinematic
    case snappy
    case arc
    case cut
    case steady
    case drift
    case pulse

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cinematic: return "电影平滑 (cinematic)"
        case .snappy: return "利落快推 (snappy)"
        case .arc: return "抛物线巡航 (arc)"
        case .cut: return "硬切 (cut)"
        case .steady: return "沉稳推移 (steady)"
        case .drift: return "呼吸缓推 (drift)"
        case .pulse: return "两段定焦 (pulse)"
        }
    }
}

enum ExportWallpaperPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case none
    case midnight
    case aurora
    case sunset
    case ocean
    case graphite
    case dawn

    var id: String { rawValue }

    var label: String {
        switch self {
        case .none: return "纯色背景 (none)"
        case .midnight: return "午夜渐变 (midnight)"
        case .aurora: return "极光渐变 (aurora)"
        case .sunset: return "日落渐变 (sunset)"
        case .ocean: return "深海渐变 (ocean)"
        case .graphite: return "石墨灰 (graphite)"
        case .dawn: return "朝霞暖紫 (dawn)"
        }
    }
}

struct StudioExportOptions: Equatable, Sendable {
    var resolution: ExportResolutionPreset = .fhd1080p
    var fps: Int = 60
    var paddingRatio: Double = 0.04
    var backgroundHex: String = "#111318"
    var maxZoom: Double = 2.2
    var cameraStyle: ExportCameraStyle = .cinematic
    var wallpaper: ExportWallpaperPreset = .none
    var cornerRadiusPx: Double = 0
    var motionBlurStrength: Double = 0
    var autoTrimIdle: Bool = false
    var idleSpeedup: Double = 1.0
    var trimStartMs: Int? = nil
    var trimEndMs: Int? = nil
    var showClickEffects: Bool = false
    var clickEffectStyle: StudioClickEffectStyle = .ring
    var sourceRanges: [StudioSourceRange]? = nil
    var fastEncode: Bool = false
    var mutedAudioSources: Set<StudioAudioSource> = []
}

enum ClickFocusMapper {
    /// Converts a top-left Quartz screen point and window bounds into normalized window coordinates and a focus box.
    /// Returns nil when the click is outside the target window bounds.
    static func mapClickToFocus(
        quartzPoint: CGPoint,
        windowBounds: StudioRectBox,
        elementBounds: StudioRectBox? = nil
    ) -> (cursor: StudioPoint2D, bbox: StudioRectBox)? {
        guard windowBounds.w > 0, windowBounds.h > 0,
              quartzPoint.x.isFinite, quartzPoint.y.isFinite else {
            return nil
        }

        let localX = (quartzPoint.x - windowBounds.x) / windowBounds.w
        let localY = (quartzPoint.y - windowBounds.y) / windowBounds.h
        guard localX >= 0, localX <= 1, localY >= 0, localY <= 1 else {
            return nil
        }

        let cursor = StudioPoint2D(
            x: round4(clamp01(localX)),
            y: round4(clamp01(localY))
        )

        // Default region around cursor: ~260x180pt, bounded to [0.16, 0.42] normalized span
        var normW = clamp(260.0 / windowBounds.w, minVal: 0.16, maxVal: 0.42)
        var normH = clamp(180.0 / windowBounds.h, minVal: 0.16, maxVal: 0.42)
        var normX = cursor.x - normW / 2.0
        var normY = cursor.y - normH / 2.0

        // Use AX element bounds when reasonably sized inside the target window
        if let el = elementBounds,
           el.w >= 24, el.h >= 24,
           el.w <= windowBounds.w * 0.80, el.h <= windowBounds.h * 0.80 {
            let ex = clamp01((el.x - windowBounds.x) / windowBounds.w)
            let ey = clamp01((el.y - windowBounds.y) / windowBounds.h)
            let ew = clamp(el.w / windowBounds.w, minVal: 0.12, maxVal: 0.72)
            let eh = clamp(el.h / windowBounds.h, minVal: 0.12, maxVal: 0.72)
            normW = ew
            normH = eh
            normX = clamp(ex, minVal: 0, maxVal: 1.0 - normW)
            normY = clamp(ey, minVal: 0, maxVal: 1.0 - normH)
        } else {
            normX = clamp(normX, minVal: 0, maxVal: 1.0 - normW)
            normY = clamp(normY, minVal: 0, maxVal: 1.0 - normH)
        }

        let bbox = StudioRectBox(
            x: round4(normX),
            y: round4(normY),
            w: round4(normW),
            h: round4(normH)
        )
        return (cursor, bbox)
    }

    private static func clamp01(_ value: Double) -> Double {
        clamp(value, minVal: 0.0, maxVal: 1.0)
    }

    private static func clamp(_ value: Double, minVal: Double, maxVal: Double) -> Double {
        Swift.max(minVal, Swift.min(maxVal, value))
    }

    private static func round4(_ value: Double) -> Double {
        (value * 10_000.0).rounded() / 10_000.0
    }
}

struct ResolvedRuntimePaths: Equatable, Sendable {
    let agentCaptureURL: URL?
    let exportScriptURL: URL?
    let nodeURL: URL?
    let ffmpegURL: URL?
    let sessionsRootURL: URL
    let mcpEntryURL: URL?
}

enum RuntimePathResolver {
    static let sessionsDirDefaultsKey = "AgentScreenStudio.sessionsRootPath"
    static let nodeBinDefaultsKey = "AgentScreenStudio.nodeBinPath"
    static let ffmpegBinDefaultsKey = "AgentScreenStudio.ffmpegBinPath"

    static func resolve(
        bundle: Bundle = .main,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        defaults: UserDefaults = .standard,
        fileManager: FileManager = .default
    ) -> ResolvedRuntimePaths {
        // Packaged apps always resolve their scripts from the installed bundle, even when moved.
        // The repository fallback applies only to an executable run directly from a Swift build.
        let isPackaged = bundle.bundleURL.pathExtension.lowercased() == "app"
        let repoRoot = isPackaged ? nil : developmentRoot(from: bundle.executableURL, fileManager: fileManager)

        let agentCaptureURL = firstExecutableURL(candidates: [
            environment["AGENT_CAPTURE_BIN"],
            bundle.bundleURL.appendingPathComponent("Contents/Helpers/agent-capture").path,
            repoRoot.flatMap { _ in bundle.executableURL?.deletingLastPathComponent().appendingPathComponent("agent-capture").path },
        ], fileManager: fileManager)

        let exportScriptURL = firstExistingFileURL(candidates: [
            environment["EXPORT_SESSION_SCRIPT"],
            bundle.resourceURL?.appendingPathComponent("pipeline/export-session.js").path,
            repoRoot?.appendingPathComponent("packages/mcp-server/dist/export-session.js").path,
        ], fileManager: fileManager)

        let home = fileManager.homeDirectoryForCurrentUser
        func runtimeTool(_ name: String, override: String?, preference: String?) -> URL? {
            if isPackaged {
                return firstExecutableURL(candidates: [
                    override, bundle.bundleURL.appendingPathComponent("Contents/Helpers/\(name)").path
                ], fileManager: fileManager)
            }
            return resolveExecutable(name, override: override, preference: preference,
                environment: environment, home: home, fileManager: fileManager)
        }
        let nodeURL = runtimeTool("node", override: environment["NODE_BIN"], preference: defaults.string(forKey: nodeBinDefaultsKey))
        let ffmpegURL = runtimeTool("ffmpeg", override: environment["FFMPEG_BIN"], preference: defaults.string(forKey: ffmpegBinDefaultsKey))

        let chosenSessionsPath = [environment["SESSIONS_DIR"], defaults.string(forKey: sessionsDirDefaultsKey)]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
            ?? home.appendingPathComponent("Movies/AgentScreenStudio/Sessions").path

        let mcpEntryURL = firstExistingFileURL(candidates: [
            environment["MCP_ENTRY_JS"],
            bundle.resourceURL?.appendingPathComponent("pipeline/mcp/index.js").path,
            repoRoot?.appendingPathComponent("packages/mcp-server/dist/index.js").path,
        ], fileManager: fileManager)

        return ResolvedRuntimePaths(
            agentCaptureURL: agentCaptureURL,
            exportScriptURL: exportScriptURL,
            nodeURL: nodeURL,
            ffmpegURL: ffmpegURL,
            sessionsRootURL: URL(fileURLWithPath: chosenSessionsPath, isDirectory: true),
            mcpEntryURL: mcpEntryURL
        )
    }

    private static func developmentRoot(from executable: URL?, fileManager: FileManager) -> URL? {
        var directory = executable?.deletingLastPathComponent()
        while let current = directory, current.path != "/" {
            if fileManager.fileExists(atPath: current.appendingPathComponent("native/Package.swift").path),
               fileManager.fileExists(atPath: current.appendingPathComponent("pnpm-workspace.yaml").path) {
                return current
            }
            directory = current.deletingLastPathComponent()
        }
        return nil
    }

    private static func resolveExecutable(
        _ name: String, override: String?, preference: String?, environment: [String: String], home: URL,
        fileManager: FileManager
    ) -> URL? {
        let paths = (environment["PATH"] ?? "").split(separator: ":").filter { $0.hasPrefix("/") }
            .map { URL(fileURLWithPath: String($0)).appendingPathComponent(name).path }
        let defaults = [home.appendingPathComponent(".local/bin/\(name)").path,
                        "/opt/homebrew/bin/\(name)", "/usr/local/bin/\(name)",
                        "/opt/local/bin/\(name)", "/usr/bin/\(name)"]
        return firstExecutableURL(candidates: [override, preference] + paths.map(Optional.some) + defaults.map(Optional.some),
                                  fileManager: fileManager)
    }

    private static func firstExecutableURL(
        candidates: [String?],
        fileManager: FileManager
    ) -> URL? {
        for raw in candidates {
            guard let candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !candidate.isEmpty else {
                continue
            }
            var isDirectory = ObjCBool(false)
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue,
               fileManager.isExecutableFile(atPath: candidate) {
                return URL(fileURLWithPath: candidate).standardizedFileURL
            }
        }
        return nil
    }

    private static func firstExistingFileURL(
        candidates: [String?],
        fileManager: FileManager
    ) -> URL? {
        for raw in candidates {
            guard let candidate = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !candidate.isEmpty else {
                continue
            }
            var isDirectory = ObjCBool(false)
            if fileManager.fileExists(atPath: candidate, isDirectory: &isDirectory), !isDirectory.boolValue {
                return URL(fileURLWithPath: candidate).standardizedFileURL
            }
        }
        return nil
    }
}

enum StudioSessionLoader {
    static func loadSessions(in rootURL: URL, fileManager: FileManager = .default) -> [StudioSessionSummary] {
        guard fileManager.fileExists(atPath: rootURL.path) else {
            return []
        }
        guard let children = try? fileManager.contentsOfDirectory(
            at: rootURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var items: [StudioSessionSummary] = []
        for dir in children {
            var isDir: ObjCBool = false
            guard fileManager.fileExists(atPath: dir.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            if let summary = loadSingleSession(at: dir, fileManager: fileManager) {
                items.append(summary)
            }
        }
        return items.sorted { lhs, rhs in
            lhs.manifest.createdAt > rhs.manifest.createdAt
        }
    }

    static func loadSingleSession(at sessionDir: URL, fileManager: FileManager = .default) -> StudioSessionSummary? {
        let manifestURL = sessionDir.appendingPathComponent("manifest.json")
        guard let manifestData = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(StudioSessionManifest.self, from: manifestData) else {
            return nil
        }

        let baseDir = sessionDir.standardizedFileURL
        let rawMediaURL = baseDir.appendingPathComponent(manifest.mediaPath).standardizedFileURL
        guard rawMediaURL.path.hasPrefix(baseDir.path) else {
            return nil
        }

        let editedCandidate = baseDir.appendingPathComponent("screen-edited.mp4")
        let editedURL = fileManager.fileExists(atPath: editedCandidate.path) ? editedCandidate : nil

        let planURL = baseDir.appendingPathComponent("camera_plan.json")
        let plan: StudioCameraPlan?
        if let planData = try? Data(contentsOf: planURL) {
            plan = try? JSONDecoder().decode(StudioCameraPlan.self, from: planData)
        } else {
            plan = nil
        }

        let timelineURL = baseDir.appendingPathComponent("timeline-project.json")
        let timelineProject: StudioTimelineProject?
        if let timelineData = try? Data(contentsOf: timelineURL) {
            timelineProject = try? JSONDecoder().decode(StudioTimelineProject.self, from: timelineData)
        } else {
            timelineProject = nil
        }

        let eventsURL = baseDir.appendingPathComponent(manifest.eventsPath).standardizedFileURL
        let eventCount: Int
        let protected: Bool
        if eventsURL.resolvingSymlinksInPath().path.hasPrefix(baseDir.resolvingSymlinksInPath().path + "/"),
           let eventsText = try? String(contentsOf: eventsURL, encoding: .utf8) {
            let lines = eventsText.split(whereSeparator: \.isNewline)
            eventCount = lines.count
            protected = lines.contains { line in
                guard let event = try? JSONDecoder().decode(StudioPrivacyTrack.Event.self, from: Data(line.utf8)) else { return true }
                return event.phase == "mask"
            }
        } else {
            eventCount = 0
            protected = true
        }

        // The recorder saves a layout only when a camera is requested. This
        // also lets older sessions surface an otherwise silent missing track.
        let requestedCamera = manifest.cameraTrack != nil
            || fileManager.fileExists(atPath: baseDir.appendingPathComponent("camera-layout.json").path)
        let hasCamera = manifest.cameraTrack?.mediaPath == "media/camera.mov"
            && fileManager.fileExists(atPath: baseDir.appendingPathComponent("media/camera.mov").path)
        return StudioSessionSummary(
            sessionId: manifest.sessionId,
            sessionDir: baseDir,
            manifest: manifest,
            rawVideoURL: rawMediaURL,
            editedVideoURL: editedURL,
            cameraPlan: plan,
            timelineProject: timelineProject,
            eventCount: eventCount,
            zoomSegmentCount: plan?.zoomSegments.count ?? 0,
            hasRecordedPrivacyOrUnreadableEvents: protected,
            missingRequestedCameraTrack: requestedCamera && !hasCamera
        )
    }
}
