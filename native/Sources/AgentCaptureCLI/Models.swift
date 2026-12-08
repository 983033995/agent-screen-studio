import CoreMedia
import Darwin.Mach
import Foundation

struct PermissionStatus: Codable, Sendable {
    let screenRecording: Bool
    let accessibility: Bool
    let microphone: Bool
}

struct RectBox: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
    let w: Double
    let h: Double
}

/// Optional post-recording sidecar; capture does not write or modify this file.
struct PrivacyTrackV1: Codable, Sendable {
    struct Mask: Codable, Sendable {
        let id: String
        let startMs: Int
        let endMs: Int
        let bbox: RectBox
    }

    let schemaVersion: Int
    let sessionId: String
    let capturedMaskSeqs: [Int]
    let masks: [Mask]
}

struct Point2D: Codable, Equatable, Sendable {
    let x: Double
    let y: Double
}

enum CaptureMode: String, Codable, Equatable, Sendable {
    case window
    case display
}

struct DisplayInfo: Codable, Equatable, Sendable {
    let displayId: UInt32
    let bounds: RectBox
    let pixelWidth: Int
    let pixelHeight: Int
    let scaleFactor: Double
    let isMain: Bool
    let name: String?
}

struct WindowInfo: Codable, Equatable, Sendable {
    let windowId: UInt32
    let pid: Int32
    let appName: String
    let bundleId: String?
    let title: String
    let bounds: RectBox
    let isOnScreen: Bool
    let layer: Int
}

struct AXNodeInfo: Codable, Equatable, Sendable {
    let role: String
    let subrole: String?
    let title: String?
    let description: String?
    let identifier: String?
    let bounds: RectBox
    let normalizedBounds: RectBox?
}

struct GeometryEpochInfo: Codable, Equatable, Sendable {
    let geometryEpoch: Int
    let startPtsUs: Int64
    let bounds: RectBox
    let scaleFactor: Double
}

enum RecordingAudioSource: String, Codable, Sendable {
    case system
    case microphone
}

struct RecordingAudioTrack: Codable, Sendable {
    let source: RecordingAudioSource
    let index: Int
}

struct RecordingCameraTrack: Codable, Sendable {
    let mediaPath: String
    let startOffsetMs: Int
}

struct RecordCameraWarningMessage: Encodable, Sendable {
    let type = "camera_warning"
    let message: String
    let interrupted: Bool
}

struct RecordCameraPreviewWarningMessage: Encodable, Sendable {
    let type = "camera_preview_warning"
    let message: String
}

enum RecordAudioStatus: String, Codable, Sendable {
    case interrupted
    case resumed
}

struct RecordAudioWarningMessage: Encodable, Sendable {
    let type = "audio_warning"
    let source: RecordingAudioSource
    let status: RecordAudioStatus
}

struct SessionManifest: Codable, Sendable {
    let schemaVersion: Int
    let sessionId: String
    let createdAt: String
    let anchorHostTimeNs: UInt64
    let anchorHostTimeNsStr: String?
    let durationMs: Int64
    let durationUs: Int64?
    let fps: Int
    let sourceWidth: Int
    let sourceHeight: Int
    let scaleFactor: Double
    let window: WindowInfo
    let showsCursor: Bool
    let mediaPath: String
    let audioTracks: [RecordingAudioTrack]?
    let cameraTrack: RecordingCameraTrack?
    let eventsPath: String
    let geometryEpochs: [GeometryEpochInfo]?
    let captureMode: CaptureMode?
    let display: DisplayInfo?
    let excludedBundleIds: [String]?

    init(
        schemaVersion: Int,
        sessionId: String,
        createdAt: String,
        anchorHostTimeNs: UInt64,
        anchorHostTimeNsStr: String?,
        durationMs: Int64,
        durationUs: Int64?,
        fps: Int,
        sourceWidth: Int,
        sourceHeight: Int,
        scaleFactor: Double,
        window: WindowInfo,
        showsCursor: Bool,
        mediaPath: String,
        eventsPath: String,
        geometryEpochs: [GeometryEpochInfo]?,
        captureMode: CaptureMode? = nil,
        display: DisplayInfo? = nil,
        excludedBundleIds: [String]? = nil,
        audioTracks: [RecordingAudioTrack]? = nil,
        cameraTrack: RecordingCameraTrack? = nil
    ) {
        self.schemaVersion = schemaVersion
        self.sessionId = sessionId
        self.createdAt = createdAt
        self.anchorHostTimeNs = anchorHostTimeNs
        self.anchorHostTimeNsStr = anchorHostTimeNsStr
        self.durationMs = durationMs
        self.durationUs = durationUs
        self.fps = fps
        self.sourceWidth = sourceWidth
        self.sourceHeight = sourceHeight
        self.scaleFactor = scaleFactor
        self.window = window
        self.showsCursor = showsCursor
        self.mediaPath = mediaPath
        self.audioTracks = audioTracks
        self.cameraTrack = cameraTrack
        self.eventsPath = eventsPath
        self.geometryEpochs = geometryEpochs
        self.captureMode = captureMode
        self.display = display
        self.excludedBundleIds = excludedBundleIds
    }
}

enum FocusPhase: String, Codable, Sendable {
    case preFocus = "pre_focus"
    case actionCommit = "action_commit"
    case postSettled = "post_settled"
    case mark = "mark"
    case overview = "overview"
    case mask = "mask"
}

enum FocusOrigin: String, Codable, Equatable, Sendable {
    case agent
    case autoAppSwitch = "auto_app_switch"
}

enum CameraStylePreset: String, Codable, CaseIterable, Equatable, Sendable {
    case cinematic
    case snappy
    case arc
    case cut
    case steady
    case drift
    case pulse
}

enum ClickEffectStyle: String, Codable, CaseIterable, Equatable, Sendable {
    case ring
    case ripple
    case spotlight
    case crosshair
    case press
    case refract
    case focus
    case shutter
    case spark
}

struct FocusEvent: Codable, Sendable {
    let seq: Int
    let actionId: String
    let phase: FocusPhase
    let hostTimeNs: UInt64
    let hostTimeNsStr: String?
    let ptsUs: Int64
    let geometryEpoch: Int
    let space: String
    let bbox: RectBox?
    let cursor: Point2D?
    let click: Bool?
    let semanticLabel: String?
    let appBundleId: String?
    let appPid: Int32?
    let windowId: UInt32?
    let origin: FocusOrigin?

    init(
        seq: Int,
        actionId: String,
        phase: FocusPhase,
        hostTimeNs: UInt64,
        hostTimeNsStr: String?,
        ptsUs: Int64,
        geometryEpoch: Int,
        space: String,
        bbox: RectBox?,
        cursor: Point2D?,
        click: Bool?,
        semanticLabel: String?,
        appBundleId: String? = nil,
        appPid: Int32? = nil,
        windowId: UInt32? = nil,
        origin: FocusOrigin? = nil
    ) {
        self.seq = seq
        self.actionId = actionId
        self.phase = phase
        self.hostTimeNs = hostTimeNs
        self.hostTimeNsStr = hostTimeNsStr
        self.ptsUs = ptsUs
        self.geometryEpoch = geometryEpoch
        self.space = space
        self.bbox = bbox
        self.cursor = cursor
        self.click = click
        self.semanticLabel = semanticLabel
        self.appBundleId = appBundleId
        self.appPid = appPid
        self.windowId = windowId
        self.origin = origin
    }
}

enum ActionEffect: String, Codable, Sendable {
    case none
    case partial
    case applied
    case unknown
}

struct ActionResult: Codable, Sendable {
    let ok: Bool
    let action: String
    let hostTimeNs: UInt64
    let hostTimeNsStr: String?
    let point: Point2D?
    let detail: String?
    let actionEffect: ActionEffect?
}

struct RecordCommand: Codable, Sendable {
    let requestId: String?
    let op: String
    let query: String?
    let maxDepth: Int?
    let limit: Int?
    let expectedGeometryEpoch: Int?
    let action: String?
    let space: String?
    let x: Double?
    let y: Double?
    let text: String?
    let deltaY: Int32?
    let durationMs: Int?
    let actionId: String?
    let phase: String?
    let bbox: RectBox?
    let cursor: Point2D?
    let click: Bool?
    let semanticLabel: String?
    let geometryEpoch: Int?
    let appBundleId: String?
    let appPid: Int32?
    let windowId: UInt32?
    let origin: String?

    init(
        requestId: String?,
        op: String,
        query: String?,
        maxDepth: Int?,
        limit: Int?,
        expectedGeometryEpoch: Int?,
        action: String?,
        space: String?,
        x: Double?,
        y: Double?,
        text: String?,
        deltaY: Int32?,
        durationMs: Int?,
        actionId: String?,
        phase: String?,
        bbox: RectBox?,
        cursor: Point2D?,
        click: Bool?,
        semanticLabel: String?,
        geometryEpoch: Int?,
        appBundleId: String? = nil,
        appPid: Int32? = nil,
        windowId: UInt32? = nil,
        origin: String? = nil
    ) {
        self.requestId = requestId
        self.op = op
        self.query = query
        self.maxDepth = maxDepth
        self.limit = limit
        self.expectedGeometryEpoch = expectedGeometryEpoch
        self.action = action
        self.space = space
        self.x = x
        self.y = y
        self.text = text
        self.deltaY = deltaY
        self.durationMs = durationMs
        self.actionId = actionId
        self.phase = phase
        self.bbox = bbox
        self.cursor = cursor
        self.click = click
        self.semanticLabel = semanticLabel
        self.geometryEpoch = geometryEpoch
        self.appBundleId = appBundleId
        self.appPid = appPid
        self.windowId = windowId
        self.origin = origin
    }
}

struct RecordErrorPayload: Codable, Sendable {
    let code: String
    let message: String
    let actionEffect: ActionEffect?

    init(code: String, message: String, actionEffect: ActionEffect? = nil) {
        self.code = code
        self.message = message
        self.actionEffect = actionEffect
    }
}

struct RecordReadyMessage: Codable, Sendable {
    let type: String
    let status: String
    let protocolVersion: Int
    let sessionId: String
    let windowId: UInt32
    let outDir: String
    let geometryEpoch: Int
    let scaleFactor: Double
    let captureMode: String?
    let displayId: UInt32?

    init(
        type: String,
        status: String,
        protocolVersion: Int,
        sessionId: String,
        windowId: UInt32,
        outDir: String,
        geometryEpoch: Int,
        scaleFactor: Double,
        captureMode: String? = nil,
        displayId: UInt32? = nil
    ) {
        self.type = type
        self.status = status
        self.protocolVersion = protocolVersion
        self.sessionId = sessionId
        self.windowId = windowId
        self.outDir = outDir
        self.geometryEpoch = geometryEpoch
        self.scaleFactor = scaleFactor
        self.captureMode = captureMode
        self.displayId = displayId
    }
}

struct RecordFatalMessage: Codable, Sendable {
    let type: String
    let error: RecordErrorPayload
}

struct RecordResultMessage<T: Encodable & Sendable>: Encodable, Sendable {
    let type: String
    let requestId: String?
    let ok: Bool
    let data: T?
    let error: RecordErrorPayload?
}

struct EmptyData: Codable, Sendable {}

struct RecordInspectData: Codable, Sendable {
    let geometryEpoch: Int
    let windowBounds: RectBox
    let nodes: [AXNodeInfo]
}

struct RecordActData: Codable, Sendable {
    let geometryEpoch: Int
    let actionResult: ActionResult
    let normalizedPoint: Point2D?
}

struct RecordEventData: Codable, Sendable {
    let geometryEpoch: Int
    let event: FocusEvent
}

struct RecordStopData: Codable, Sendable {
    let sessionId: String
    let manifestPath: String
    let durationMs: Int64
    let durationUs: Int64?
}

struct RecordStoppedMessage: Codable, Sendable {
    let type: String
    let sessionId: String
    let manifestPath: String
    let manifest: SessionManifest
}

enum MonotonicClock {
    private static let timebaseInfo: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func nowNs() -> UInt64 {
        let ticks = mach_continuous_time()
        let numer = UInt64(timebaseInfo.numer)
        let denom = UInt64(max(1, timebaseInfo.denom))
        if numer == denom {
            return ticks
        }
        return (ticks / denom) * numer + ((ticks % denom) * numer) / denom
    }

    /// Maps the first captured frame's media timestamp (in the host clock domain)
    /// into `mach_continuous_time()` nanoseconds so callback/encode latency does not shift `anchorHostTimeNs`.
    /// Maps a small presentation lead as a signed offset; larger leads or stale frames indicate a clock mismatch.
    static func resolveFirstFrameAnchorNs(
        framePTS: CMTime,
        hostClockNow: CMTime = CMClockGetTime(CMClockGetHostTimeClock()),
        continuousNowNs: UInt64 = nowNs()
    ) throws -> UInt64 {
        guard framePTS.isValid, framePTS.isNumeric, !framePTS.isIndefinite else {
            throw CaptureEngineError.captureFailed("First frame PTS is invalid or non-numeric")
        }
        guard hostClockNow.isValid, hostClockNow.isNumeric, !hostClockNow.isIndefinite else {
            throw CaptureEngineError.captureFailed("Host clock timestamp is invalid or non-numeric")
        }
        let delta = CMTimeSubtract(hostClockNow, framePTS)
        let deltaSec = CMTimeGetSeconds(delta)
        guard deltaSec.isFinite else {
            throw CaptureEngineError.captureFailed("Clock delta between host clock and first frame PTS is not finite")
        }
        guard deltaSec < 5.0 else {
            throw CaptureEngineError.captureFailed("First frame callback delay (\(deltaSec)s) exceeded 5s safety threshold")
        }
        if deltaSec < 0 {
            // ScreenCaptureKit can deliver a frame shortly before its presentation time.
            // Keep that time as the origin for both media and events, rather than pinning it to the callback.
            guard deltaSec >= -0.005 else {
                throw CaptureEngineError.captureFailed("First frame PTS leads host clock by \(-deltaSec)s; clock mismatch")
            }
            let leadNs = UInt64((-deltaSec * 1_000_000_000).rounded())
            let (anchor, overflow) = continuousNowNs.addingReportingOverflow(leadNs)
            guard !overflow else {
                throw CaptureEngineError.captureFailed("Monotonic clock overflow when resolving first frame anchor")
            }
            return anchor
        }
        let delayNs = UInt64((deltaSec * 1_000_000_000).rounded())
        guard continuousNowNs >= delayNs else {
            throw CaptureEngineError.captureFailed("Monotonic clock underflow when resolving first frame anchor")
        }
        return continuousNowNs - delayNs
    }

    /// Converts a monotonic host timestamp delta into integer microseconds via truncation (`floor((event - anchor) / 1000)`).
    static func ptsUs(eventContinuousNs: UInt64, anchorContinuousNs: UInt64) -> Int64 {
        guard eventContinuousNs >= anchorContinuousNs else { return 0 }
        let diffUs = (eventContinuousNs - anchorContinuousNs) / 1000
        return diffUs <= UInt64(Int64.max) ? Int64(diffUs) : Int64.max
    }

    /// Converts a `CMTime` frame offset from the first frame PTS to rounded microseconds.
    static func framePtsUs(framePTS: CMTime, firstPTS: CMTime) -> Int64 {
        let diff = CMTimeSubtract(framePTS, firstPTS)
        let secs = CMTimeGetSeconds(diff)
        guard secs.isFinite, secs > 0 else { return 0 }
        return Int64((secs * 1_000_000.0).rounded())
    }
}

enum JSONOut {
    private static let stdoutLock = NSLock()
    private static let stderrLock = NSLock()

    static func printPretty<T: Encodable>(_ value: T) {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(value), let str = String(data: data, encoding: .utf8) {
            stdoutLock.lock()
            Swift.print(str)
            fflush(stdout)
            stdoutLock.unlock()
        }
    }

    static func encodeLine<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func emitLine<T: Encodable>(_ value: T) {
        guard let line = encodeLine(value) else { return }
        stdoutLock.lock()
        Swift.print(line)
        fflush(stdout)
        stdoutLock.unlock()
    }

    static func emitResultOk<T: Encodable & Sendable>(requestId: String?, data: T) {
        emitLine(RecordResultMessage<T>(
            type: "result",
            requestId: requestId,
            ok: true,
            data: data,
            error: nil
        ))
    }

    static func emitResultError(
        requestId: String?,
        code: String,
        message: String,
        actionEffect: ActionEffect? = nil
    ) {
        emitLine(RecordResultMessage<EmptyData>(
            type: "result",
            requestId: requestId,
            ok: false,
            data: nil,
            error: RecordErrorPayload(code: code, message: message, actionEffect: actionEffect)
        ))
    }

    static func emitFatal(code: String, message: String) {
        emitLine(RecordFatalMessage(
            type: "fatal",
            error: RecordErrorPayload(code: code, message: message)
        ))
    }

    static func logStderr(_ message: String) {
        if let data = (message + "\n").data(using: .utf8) {
            stderrLock.lock()
            FileHandle.standardError.write(data)
            stderrLock.unlock()
        }
    }
}
