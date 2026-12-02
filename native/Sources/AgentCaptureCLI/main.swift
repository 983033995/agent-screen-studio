import ApplicationServices
import Foundation

private func printHelp() {
    let text = """
    agent-capture — macOS native desktop capture, AX inspector, and input driver for AI Agents

    Usage:
      agent-capture permissions
      agent-capture list-windows [--app <name>]
      agent-capture list-displays
      agent-capture list-microphones
      agent-capture list-cameras --json
      agent-capture inspect-ax --pid <pid> [--window-id <id>] [--query <text>] [--max-depth <n>] [--limit <n>]
      agent-capture act --action <move|click|right_click|type|scroll> [--x <num> --y <num>] [--text <str>] [--delta-y <num>] [--duration-ms <num>]
      agent-capture record --window-id <id> --out <session-dir> [--fps 60] [--hide-cursor true|false] [--duration <sec>] [--camera-device <id>] [--camera-preview-dir <private-temp-dir>]
      agent-capture record --display-id <id> --out <session-dir> [--region <x,y,w,h>] [--exclude-bundle-id <id>]... [--max-pixel-width 3840] [--fps 60] [--hide-cursor true|false] [--duration <sec>] [--camera-device <id>] [--camera-preview-dir <private-temp-dir>]
      agent-capture self-test

    Audio and camera are off by default. Add --system-audio and/or --microphone <device-id> to record audio; add --camera-device <id> for a separate camera track. --camera-preview-dir is only for an interactive desktop preview and requires --camera-device.
    """
    Swift.print(text)
}

private func argValue(_ flag: String, in args: [String]) -> String? {
    guard let idx = args.firstIndex(of: flag), idx + 1 < args.count else { return nil }
    return args[idx + 1]
}

enum RecordTargetMode: Sendable, Equatable {
    case window(UInt32)
    case display(displayId: UInt32, excludeBundleIds: [String], maxPixelWidth: Int, region: DisplayCaptureRegion? = nil)
}

struct RecordCliOptions: Sendable, Equatable {
    let target: RecordTargetMode
    let outPath: String
    let fps: Int
    let hideCursor: Bool
    let durationSec: Double
    var audio = CaptureAudioOptions()
    var cameraDeviceID: String? = nil
    var cameraPreviewDirectory: String? = nil
}

struct RecordCliParseError: Error, Equatable, Sendable {
    let message: String
}

func parseRecordCliArgs(_ args: [String]) -> Result<RecordCliOptions, RecordCliParseError> {
    var windowIdStr: String?
    var displayIdStr: String?
    var outPath: String?
    var excludeBundleIds: [String] = []
    var maxPixelWidthStr: String?
    var regionStr: String?
    var fps = 60
    var hideCursor = true
    var durationSec = 0.0
    var audio = CaptureAudioOptions()
    var cameraDeviceID: String?
    var cameraPreviewDirectory: String?

    var i = 0
    while i < args.count {
        let flag = args[i]
        func nextVal() -> String? {
            guard i + 1 < args.count else { return nil }
            i += 1
            return args[i]
        }

        switch flag {
        case "--window-id":
            guard let v = nextVal() else { return .failure(RecordCliParseError(message: "Missing value for --window-id")) }
            windowIdStr = v
        case "--display-id":
            guard let v = nextVal() else { return .failure(RecordCliParseError(message: "Missing value for --display-id")) }
            displayIdStr = v
        case "--out":
            guard let v = nextVal() else { return .failure(RecordCliParseError(message: "Missing value for --out")) }
            outPath = v
        case "--exclude-bundle-id":
            guard let v = nextVal(), !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(RecordCliParseError(message: "Missing or empty value for --exclude-bundle-id"))
            }
            excludeBundleIds.append(v.trimmingCharacters(in: .whitespacesAndNewlines))
        case "--max-pixel-width":
            guard let v = nextVal() else { return .failure(RecordCliParseError(message: "Missing value for --max-pixel-width")) }
            maxPixelWidthStr = v
        case "--region":
            guard let v = nextVal() else { return .failure(RecordCliParseError(message: "Missing value for --region")) }
            regionStr = v
        case "--fps":
            guard let v = nextVal(), let parsed = Int(v), parsed > 0 else {
                return .failure(RecordCliParseError(message: "Invalid --fps value"))
            }
            fps = parsed
        case "--hide-cursor":
            guard let v = nextVal() else { return .failure(RecordCliParseError(message: "Missing value for --hide-cursor")) }
            hideCursor = (v != "false")
        case "--duration":
            guard let v = nextVal(), let parsed = Double(v), parsed.isFinite, parsed >= 0 else {
                return .failure(RecordCliParseError(message: "Invalid --duration value"))
            }
            durationSec = parsed
        case "--system-audio":
            audio.system = true
        case "--microphone":
            guard audio.microphoneID == nil, let v = nextVal(), !v.hasPrefix("--"),
                  !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(RecordCliParseError(message: "--microphone requires one device ID from list-microphones"))
            }
            audio.microphoneID = v
        case "--camera-device":
            guard cameraDeviceID == nil, let v = nextVal(), !v.hasPrefix("--"),
                  !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(RecordCliParseError(message: "--camera-device requires one ID from list-cameras --json"))
            }
            cameraDeviceID = v
        case "--camera-preview-dir":
            guard cameraPreviewDirectory == nil, let v = nextVal(), !v.hasPrefix("--"),
                  !v.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return .failure(RecordCliParseError(message: "--camera-preview-dir requires one private temporary directory path"))
            }
            cameraPreviewDirectory = v
        default:
            return .failure(RecordCliParseError(message: "Unknown record option: \(flag)"))
        }
        i += 1
    }

    if windowIdStr != nil && displayIdStr != nil {
        return .failure(RecordCliParseError(message: "--window-id and --display-id are mutually exclusive"))
    }
    guard let outPath, !outPath.isEmpty else {
        return .failure(RecordCliParseError(message: "record requires --out and either --window-id or --display-id"))
    }
    if cameraPreviewDirectory != nil && cameraDeviceID == nil {
        return .failure(RecordCliParseError(message: "--camera-preview-dir requires --camera-device"))
    }

    if let widStr = windowIdStr {
        guard let wid = UInt32(widStr) else {
            return .failure(RecordCliParseError(message: "Invalid --window-id: \(widStr)"))
        }
        if !excludeBundleIds.isEmpty {
            return .failure(RecordCliParseError(message: "--exclude-bundle-id is only supported with --display-id"))
        }
        if regionStr != nil {
            return .failure(RecordCliParseError(message: "--region is only supported with --display-id"))
        }
        return .success(RecordCliOptions(
            target: .window(wid),
            outPath: outPath,
            fps: fps,
            hideCursor: hideCursor,
            durationSec: durationSec,
            audio: audio,
            cameraDeviceID: cameraDeviceID,
            cameraPreviewDirectory: cameraPreviewDirectory
        ))
    }

    if let didStr = displayIdStr {
        guard let did = UInt32(didStr) else {
            return .failure(RecordCliParseError(message: "Invalid --display-id: \(didStr)"))
        }
        var maxPixelWidth = 3840
        if let maxWidthRaw = maxPixelWidthStr {
            guard let parsed = Int(maxWidthRaw), parsed >= 2 else {
                return .failure(RecordCliParseError(message: "--max-pixel-width must be an integer >= 2"))
            }
            maxPixelWidth = parsed
        }
        var parsedRegion: DisplayCaptureRegion?
        if let rawRegion = regionStr {
            switch ScreenCaptureEngine.parseDisplayRegion(rawRegion) {
            case .success(let region):
                parsedRegion = region
            case .failure(let err):
                return .failure(RecordCliParseError(message: err.localizedDescription))
            }
        }
        return .success(RecordCliOptions(
            target: .display(displayId: did, excludeBundleIds: excludeBundleIds, maxPixelWidth: maxPixelWidth, region: parsedRegion),
            outPath: outPath,
            fps: fps,
            hideCursor: hideCursor,
            durationSec: durationSec,
            audio: audio,
            cameraDeviceID: cameraDeviceID,
            cameraPreviewDirectory: cameraPreviewDirectory
        ))
    }

    return .failure(RecordCliParseError(message: "record requires --window-id or --display-id, plus --out"))
}

enum StdinLineEvent: Sendable, Equatable {
    case line(String)
    case tooLarge
    case eof
}

enum ParsedStdinEvent: Sendable {
    case eof
    case ignoreEmpty
    case error(requestId: String?, code: String, message: String)
    case command(RecordCommand)
}

struct StreamingJsonlLineScanner: Sendable {
    let maxLineBytes: Int
    private var buffer = Data()
    private var discardingOversizedLine = false

    init(maxLineBytes: Int = 1_048_576) {
        self.maxLineBytes = maxLineBytes
    }

    private static func decodeLine(_ data: Data) -> String {
        String(data: data, encoding: .utf8) ?? "\u{FFFD}"
    }

    mutating func pushChunk(_ chunk: Data) -> [StdinLineEvent] {
        guard !chunk.isEmpty else { return [] }
        var events: [StdinLineEvent] = []
        var cursor = chunk.startIndex

        while cursor < chunk.endIndex {
            if discardingOversizedLine {
                if let nlIndex = chunk[cursor...].firstIndex(of: 0x0A) {
                    // Consume the rest of the oversized line up through its terminating LF before resuming.
                    cursor = chunk.index(after: nlIndex)
                    discardingOversizedLine = false
                } else {
                    cursor = chunk.endIndex
                }
                continue
            }

            if let nlIndex = chunk[cursor...].firstIndex(of: 0x0A) {
                let partCount = chunk.distance(from: cursor, to: nlIndex)
                if buffer.count + partCount > maxLineBytes {
                    buffer.removeAll(keepingCapacity: false)
                    events.append(.tooLarge)
                } else {
                    buffer.append(chunk[cursor..<nlIndex])
                    events.append(.line(Self.decodeLine(buffer)))
                    buffer.removeAll(keepingCapacity: false)
                }
                cursor = chunk.index(after: nlIndex)
            } else {
                let remainingCount = chunk.distance(from: cursor, to: chunk.endIndex)
                if buffer.count + remainingCount > maxLineBytes {
                    buffer.removeAll(keepingCapacity: false)
                    discardingOversizedLine = true
                    events.append(.tooLarge)
                } else {
                    buffer.append(chunk[cursor...])
                }
                cursor = chunk.endIndex
            }
        }

        return events
    }

    mutating func finish() -> [StdinLineEvent] {
        var events: [StdinLineEvent] = []
        if discardingOversizedLine {
            buffer.removeAll(keepingCapacity: false)
            discardingOversizedLine = false
        } else if !buffer.isEmpty {
            if buffer.count > maxLineBytes {
                events.append(.tooLarge)
            } else {
                events.append(.line(Self.decodeLine(buffer)))
            }
            buffer.removeAll(keepingCapacity: false)
        }
        events.append(.eof)
        return events
    }
}

func parseStdinLineEvent(_ event: StdinLineEvent, decoder: JSONDecoder = JSONDecoder()) -> ParsedStdinEvent {
    switch event {
    case .eof:
        return .eof
    case .tooLarge:
        return .error(
            requestId: nil,
            code: "PAYLOAD_TOO_LARGE",
            message: "JSONL command exceeds maximum allowed size"
        )
    case .line(let rawLine):
        let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            return .ignoreEmpty
        }
        guard let data = trimmed.data(using: .utf8) else {
            return .error(
                requestId: nil,
                code: "INVALID_COMMAND",
                message: "Command line is not valid UTF-8"
            )
        }
        guard let cmd = try? decoder.decode(RecordCommand.self, from: data) else {
            return .error(
                requestId: extractRequestIdIfAny(from: data),
                code: "INVALID_COMMAND",
                message: "Malformed JSONL command"
            )
        }
        return .command(cmd)
    }
}

private func startStdinReader() -> AsyncStream<StdinLineEvent> {
    return AsyncStream { continuation in
        let queue = DispatchQueue(label: "agent.screen.studio.stdin.reader")
        queue.async {
            let handle = FileHandle.standardInput
            var scanner = StreamingJsonlLineScanner()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty {
                    for event in scanner.finish() {
                        continuation.yield(event)
                    }
                    continuation.finish()
                    return
                }
                for event in scanner.pushChunk(chunk) {
                    continuation.yield(event)
                }
            }
        }
    }
}

private func extractRequestIdIfAny(from data: Data) -> String? {
    guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
        return nil
    }
    return obj["requestId"] as? String
}

func performActOnQueue<T: Sendable>(
    queue: DispatchQueue,
    _ work: @escaping @Sendable () -> T
) async -> T {
    await withCheckedContinuation { cont in
        queue.async {
            cont.resume(returning: work())
        }
    }
}

private func emitCaptureError(
    requestId: String?,
    error: CaptureEngineError,
    actionEffect: ActionEffect? = nil
) {
    JSONOut.emitResultError(
        requestId: requestId,
        code: error.errorCode,
        message: error.localizedDescription,
        actionEffect: actionEffect
    )
}

func handleEventCommandError(
    _ error: Error,
    requestId: String?,
    engine: ScreenCaptureEngine,
    emitResultError: (String?, String, String, ActionEffect?) -> Void = {
        JSONOut.emitResultError(requestId: $0, code: $1, message: $2, actionEffect: $3)
    }
) {
    let capErr: CaptureEngineError
    if let existing = error as? CaptureEngineError {
        capErr = existing
    } else {
        let wrapped = CaptureEngineError.eventWriteFailed(error.localizedDescription)
        engine.recordEventWriteFailure(wrapped)
        capErr = wrapped
    }
    if let requestId {
        emitResultError(requestId, capErr.errorCode, capErr.localizedDescription, ActionEffect.none)
    }
    engine.triggerFatalIfNeeded()
}

func finalizeRecordStopFailure(
    _ error: Error,
    stopRequestId: String?,
    engine: ScreenCaptureEngine?,
    emitResultError: (String?, String, String, ActionEffect?) -> Void = {
        JSONOut.emitResultError(requestId: $0, code: $1, message: $2, actionEffect: $3)
    },
    emitFatal: (String, String) -> Void = {
        JSONOut.emitFatal(code: $0, message: $1)
    }
) -> String {
    let capErr = error as? CaptureEngineError
    let code = capErr?.errorCode ?? "CAPTURE_FAILED"
    let message = capErr?.localizedDescription ?? error.localizedDescription
    if let stopRequestId {
        emitResultError(stopRequestId, code, message, ActionEffect.none)
    }
    if engine?.claimFatalEmission() ?? true {
        emitFatal(code, message)
    }
    return message
}

func executeEventCommand(
    _ cmd: RecordCommand,
    engine: ScreenCaptureEngine,
    lookupLiveWindow: () -> WindowInfo?,
    lookupLiveDisplay: (() -> DisplayInfo?)? = nil,
    emitResultOk: (String?, RecordEventData) -> Void = {
        JSONOut.emitResultOk(requestId: $0, data: $1)
    },
    emitResultError: (String?, String, String, ActionEffect?) -> Void = {
        JSONOut.emitResultError(requestId: $0, code: $1, message: $2, actionEffect: $3)
    }
) {
    let reqId = cmd.requestId
    let rawPhase = cmd.phase ?? "mark"
    guard let phase = FocusPhase(rawValue: rawPhase) else {
        emitResultError(reqId, "INVALID_ARGUMENT", "Unknown focus phase", ActionEffect.none)
        return
    }
    if let bboxErr = validateEventBbox(phase: phase, bbox: cmd.bbox) {
        emitResultError(reqId, "INVALID_ARGUMENT", bboxErr, ActionEffect.none)
        return
    }
    if let cursor = cmd.cursor, (!cursor.x.isFinite || !cursor.y.isFinite) {
        emitResultError(reqId, "INVALID_ARGUMENT", "cursor must contain finite numbers", ActionEffect.none)
        return
    }
    var resolvedOrigin: FocusOrigin?
    if let originStr = cmd.origin {
        guard let parsedOrigin = FocusOrigin(rawValue: originStr) else {
            emitResultError(reqId, "INVALID_ARGUMENT", "Unknown focus origin", ActionEffect.none)
            return
        }
        resolvedOrigin = parsedOrigin
    }

    let expectedSpace = engine.captureMode == .display ? "display_norm" : "window_norm"
    if let requestedSpace = cmd.space, requestedSpace != expectedSpace {
        emitResultError(
            reqId,
            "INVALID_ARGUMENT",
            "Event space '\(requestedSpace)' does not match capture mode space '\(expectedSpace)'",
            ActionEffect.none
        )
        return
    }

    do {
        if engine.captureMode == .display {
            let liveDisplay = lookupLiveDisplay?() ?? engine.initialDisplayInfo.flatMap {
                WindowInspector.findDisplay(displayId: $0.displayId, includeScreenInfo: false)
            }
            _ = try engine.observeLiveDisplayGeometry(liveDisplay, notifyOnUnresolved: false)
            let expectedEpoch = cmd.expectedGeometryEpoch ?? cmd.geometryEpoch
            let (epoch, ev) = try engine.appendEvent(
                actionId: cmd.actionId,
                phase: phase,
                expectedGeometryEpoch: expectedEpoch,
                bbox: cmd.bbox,
                cursor: cmd.cursor,
                click: cmd.click,
                semanticLabel: cmd.semanticLabel,
                spaceOverride: "display_norm",
                appBundleId: cmd.appBundleId,
                appPid: cmd.appPid,
                windowId: cmd.windowId,
                origin: resolvedOrigin ?? .agent
            )
            if reqId != nil {
                emitResultOk(reqId, RecordEventData(geometryEpoch: epoch, event: ev))
            }
        } else {
            let liveWin = lookupLiveWindow()
            _ = try engine.observeLiveGeometry(liveWin, notifyOnUnresolved: false)
            let expectedEpoch = cmd.expectedGeometryEpoch ?? cmd.geometryEpoch
            let (epoch, ev) = try engine.appendEvent(
                actionId: cmd.actionId,
                phase: phase,
                expectedGeometryEpoch: expectedEpoch,
                bbox: cmd.bbox,
                cursor: cmd.cursor,
                click: cmd.click,
                semanticLabel: cmd.semanticLabel,
                spaceOverride: "window_norm",
                appBundleId: cmd.appBundleId,
                appPid: cmd.appPid,
                windowId: cmd.windowId,
                origin: resolvedOrigin
            )
            if reqId != nil {
                emitResultOk(reqId, RecordEventData(geometryEpoch: epoch, event: ev))
            }
        }
    } catch {
        handleEventCommandError(error, requestId: reqId, engine: engine, emitResultError: emitResultError)
    }
}

func executeVerifiedTypeAction(
    engine: ScreenCaptureEngine,
    boundWindowId: UInt32,
    boundPid: Int32,
    initialGeom: (epoch: Int, bounds: RectBox, scaleFactor: Double),
    initialTitle: String?,
    text: String,
    lookupLiveWindow: @escaping () -> WindowInfo?,
    verifyKeyboardFocus: @escaping (UInt32, Int32, RectBox, String?) -> String? = { wid, pid, bounds, title in
        WindowInspector.verifyWindowKeyboardFocus(
            targetWindowId: wid,
            ownerPid: pid,
            expectedBounds: bounds,
            expectedTitle: title
        )
    },
    beforeProtectedChunkPost: ((_ chunkIndex: Int) -> Void)? = nil,
    afterChunk: ((_ chunkIndex: Int) -> Void)? = nil,
    chunkPoster: ((_ chunkIndex: Int, _ chunk: [UniChar]) -> Bool)? = nil
) -> PointerActOutcome {
    var lastObservedEpoch = initialGeom.epoch
    var unresolvedFatalNeeded = false

    let typeOutcome = InputDriver.typeTextChecked(
        text,
        beforeChunk: { _ in
            let liveWin = lookupLiveWindow()
            let currentGeom: (epoch: Int, bounds: RectBox, scaleFactor: Double)
            do {
                currentGeom = try engine.observeLiveGeometry(liveWin, notifyOnUnresolved: false)
            } catch let capErr as CaptureEngineError {
                if capErr.isFatalSessionError {
                    unresolvedFatalNeeded = true
                }
                return (capErr.errorCode, capErr.localizedDescription)
            } catch {
                return ("CAPTURE_FAILED", error.localizedDescription)
            }
            if engine.isStoppingOrClosed() {
                return ("INVALID_STATE", "Recording is stopping or already stopped")
            }
            lastObservedEpoch = currentGeom.epoch
            if currentGeom.epoch != initialGeom.epoch {
                return ("STALE_GEOMETRY", "Window geometry changed during typing (now epoch \(currentGeom.epoch))")
            }
            let expectedTitle = liveWin?.title ?? initialTitle
            if let focusErr = verifyKeyboardFocus(boundWindowId, boundPid, currentGeom.bounds, expectedTitle) {
                return ("WINDOW_NOT_FOCUSED", focusErr)
            }
            return nil
        },
        stepGate: { chunkIdx, postChunk in
            beforeProtectedChunkPost?(chunkIdx)
            return engine.performProtectedActionStep(expectedEpoch: initialGeom.epoch, postChunk)
        },
        afterChunk: afterChunk,
        chunkPoster: chunkPoster
    )

    if typeOutcome.result.ok {
        return PointerActOutcome(
            ok: true,
            geometryEpoch: lastObservedEpoch,
            actionResult: typeOutcome.result,
            normalizedPoint: nil,
            errorCode: nil,
            errorMessage: nil,
            errorActionEffect: nil,
            shouldTriggerFatalIfUnresolved: false
        )
    }

    return PointerActOutcome(
        ok: false,
        geometryEpoch: lastObservedEpoch,
        actionResult: nil,
        normalizedPoint: nil,
        errorCode: typeOutcome.failureCode ?? "INPUT_FAILED",
        errorMessage: typeOutcome.result.detail ?? "type failed",
        errorActionEffect: typeOutcome.result.actionEffect ?? ActionEffect.unknown,
        shouldTriggerFatalIfUnresolved: unresolvedFatalNeeded || typeOutcome.shouldTriggerFatalIfUnresolved
    )
}

func executeVerifiedMoveAction(
    engine: ScreenCaptureEngine,
    boundWindowId: UInt32,
    boundPid: Int32,
    initialGeom: (epoch: Int, bounds: RectBox, scaleFactor: Double),
    initialTitle: String?,
    screenPt: Point2D,
    normPt: Point2D?,
    durationMs: Int,
    verifyTarget: @Sendable (Point2D, UInt32, Int32, RectBox, String?) -> String? = { pt, wid, pid, bounds, title in
        WindowInspector.verifyPointerTarget(
            at: pt,
            targetWindowId: wid,
            ownerPid: pid,
            expectedBounds: bounds,
            expectedTitle: title
        )
    },
    moveExecutor: @Sendable (Point2D, Int) async -> CheckedActionOutcome
) async -> PointerActOutcome {
    if let hitErr = verifyTarget(screenPt, boundWindowId, boundPid, initialGeom.bounds, initialTitle) {
        return PointerActOutcome(
            ok: false,
            geometryEpoch: initialGeom.epoch,
            actionResult: nil,
            normalizedPoint: normPt,
            errorCode: "TARGET_OCCLUDED",
            errorMessage: hitErr,
            errorActionEffect: ActionEffect.none,
            shouldTriggerFatalIfUnresolved: false
        )
    }
    if let abortErr = engine.activeActionAbortError() {
        return PointerActOutcome(
            ok: false,
            geometryEpoch: initialGeom.epoch,
            actionResult: nil,
            normalizedPoint: normPt,
            errorCode: abortErr.errorCode,
            errorMessage: abortErr.localizedDescription,
            errorActionEffect: ActionEffect.none,
            shouldTriggerFatalIfUnresolved: abortErr.isFatalSessionError
        )
    }
    let moveOutcome = await moveExecutor(screenPt, durationMs)
    if !moveOutcome.result.ok {
        return PointerActOutcome(
            ok: false,
            geometryEpoch: initialGeom.epoch,
            actionResult: nil,
            normalizedPoint: normPt,
            errorCode: moveOutcome.failureCode ?? "INPUT_FAILED",
            errorMessage: moveOutcome.result.detail ?? "move failed",
            errorActionEffect: moveOutcome.result.actionEffect ?? ActionEffect.unknown,
            shouldTriggerFatalIfUnresolved: moveOutcome.shouldTriggerFatalIfUnresolved
        )
    }
    return PointerActOutcome(
        ok: true,
        geometryEpoch: initialGeom.epoch,
        actionResult: moveOutcome.result,
        normalizedPoint: normPt,
        errorCode: nil,
        errorMessage: nil,
        errorActionEffect: nil,
        shouldTriggerFatalIfUnresolved: false
    )
}

struct PointerActOutcome: Sendable {
    let ok: Bool
    let geometryEpoch: Int
    let actionResult: ActionResult?
    let normalizedPoint: Point2D?
    let errorCode: String?
    let errorMessage: String?
    let errorActionEffect: ActionEffect?
    let shouldTriggerFatalIfUnresolved: Bool
}

private func rectContainsPoint(_ bounds: RectBox, _ pt: Point2D) -> Bool {
    return bounds.w > 0 &&
        bounds.h > 0 &&
        pt.x >= bounds.x &&
        pt.x <= bounds.x + bounds.w &&
        pt.y >= bounds.y &&
        pt.y <= bounds.y + bounds.h
}

func executeVerifiedPointerAction(
    engine: ScreenCaptureEngine,
    boundWindowId: UInt32,
    boundPid: Int32,
    initialGeom: (epoch: Int, bounds: RectBox, scaleFactor: Double),
    initialTitle: String?,
    screenPt: Point2D,
    normPt: Point2D?,
    needsMove: Bool,
    moveDurationMs: Int,
    dispatchQueue: DispatchQueue? = nil,
    lookupLiveWindow: @escaping @Sendable () -> WindowInfo?,
    verifyTarget: @escaping @Sendable (Point2D, UInt32, Int32, RectBox, String?) -> String? = { pt, wid, pid, bounds, title in
        WindowInspector.verifyPointerTarget(
            at: pt,
            targetWindowId: wid,
            ownerPid: pid,
            expectedBounds: bounds,
            expectedTitle: title
        )
    },
    moveExecutor: @Sendable (Point2D, Int) async -> CheckedActionOutcome,
    beforeProtectedDispatch: (@Sendable () -> Void)? = nil,
    finalDispatcher: @escaping @Sendable (Point2D) -> ActionResult
) async -> PointerActOutcome {
    // 1. Pre-move target & occlusion check
    if let hitErr = verifyTarget(screenPt, boundWindowId, boundPid, initialGeom.bounds, initialTitle) {
        return PointerActOutcome(
            ok: false,
            geometryEpoch: initialGeom.epoch,
            actionResult: nil,
            normalizedPoint: normPt,
            errorCode: "TARGET_OCCLUDED",
            errorMessage: hitErr,
            errorActionEffect: ActionEffect.none,
            shouldTriggerFatalIfUnresolved: false
        )
    }

    if let abortErr = engine.activeActionAbortError() {
        return PointerActOutcome(
            ok: false,
            geometryEpoch: initialGeom.epoch,
            actionResult: nil,
            normalizedPoint: normPt,
            errorCode: abortErr.errorCode,
            errorMessage: abortErr.localizedDescription,
            errorActionEffect: ActionEffect.none,
            shouldTriggerFatalIfUnresolved: abortErr.isFatalSessionError
        )
    }

    // 2. Move cursor if needed (e.g. click/right_click or scroll with explicit/centered target)
    if needsMove {
        let moveOutcome = await moveExecutor(screenPt, moveDurationMs)
        if !moveOutcome.result.ok {
            return PointerActOutcome(
                ok: false,
                geometryEpoch: initialGeom.epoch,
                actionResult: nil,
                normalizedPoint: normPt,
                errorCode: moveOutcome.failureCode ?? "INPUT_FAILED",
                errorMessage: moveOutcome.result.detail ?? "move before pointer action failed",
                errorActionEffect: moveOutcome.result.actionEffect ?? ActionEffect.unknown,
                shouldTriggerFatalIfUnresolved: moveOutcome.shouldTriggerFatalIfUnresolved
            )
        }
    }

    // 3 & 4. Run post-move re-verification and atomic protected dispatch sequentially on the target actionQueue.
    let postErrorEffect: ActionEffect = needsMove ? ActionEffect.partial : ActionEffect.none
    let postMoveAndDispatch: @Sendable () -> PointerActOutcome = {
        let latestWin = lookupLiveWindow()
        let postMoveGeom: (epoch: Int, bounds: RectBox, scaleFactor: Double)
        do {
            postMoveGeom = try engine.observeLiveGeometry(latestWin, notifyOnUnresolved: false)
        } catch let capErr as CaptureEngineError {
            return PointerActOutcome(
                ok: false,
                geometryEpoch: initialGeom.epoch,
                actionResult: nil,
                normalizedPoint: normPt,
                errorCode: capErr.errorCode,
                errorMessage: capErr.localizedDescription,
                errorActionEffect: postErrorEffect,
                shouldTriggerFatalIfUnresolved: capErr.isFatalSessionError
            )
        } catch {
            return PointerActOutcome(
                ok: false,
                geometryEpoch: initialGeom.epoch,
                actionResult: nil,
                normalizedPoint: normPt,
                errorCode: "CAPTURE_FAILED",
                errorMessage: error.localizedDescription,
                errorActionEffect: postErrorEffect,
                shouldTriggerFatalIfUnresolved: false
            )
        }

        if postMoveGeom.epoch != initialGeom.epoch {
            return PointerActOutcome(
                ok: false,
                geometryEpoch: postMoveGeom.epoch,
                actionResult: nil,
                normalizedPoint: normPt,
                errorCode: "STALE_GEOMETRY",
                errorMessage: "Window geometry changed during pointer travel (now epoch \(postMoveGeom.epoch))",
                errorActionEffect: postErrorEffect,
                shouldTriggerFatalIfUnresolved: false
            )
        }

        if !rectContainsPoint(postMoveGeom.bounds, screenPt) {
            return PointerActOutcome(
                ok: false,
                geometryEpoch: postMoveGeom.epoch,
                actionResult: nil,
                normalizedPoint: normPt,
                errorCode: "TARGET_OUT_OF_WINDOW",
                errorMessage: "Target point moved outside bound window during pointer travel",
                errorActionEffect: postErrorEffect,
                shouldTriggerFatalIfUnresolved: false
            )
        }

        if let hitErr = verifyTarget(screenPt, boundWindowId, boundPid, postMoveGeom.bounds, latestWin?.title) {
            return PointerActOutcome(
                ok: false,
                geometryEpoch: postMoveGeom.epoch,
                actionResult: nil,
                normalizedPoint: normPt,
                errorCode: "TARGET_OCCLUDED",
                errorMessage: hitErr,
                errorActionEffect: postErrorEffect,
                shouldTriggerFatalIfUnresolved: false
            )
        }

        beforeProtectedDispatch?()

        // Atomically verify health/pending/epoch inside stateLock right before posting the final click/scroll event
        let protectedStep = engine.performProtectedActionStep(expectedEpoch: initialGeom.epoch) {
            finalDispatcher(screenPt)
        }
        switch protectedStep {
        case .failure(let capErr):
            return PointerActOutcome(
                ok: false,
                geometryEpoch: postMoveGeom.epoch,
                actionResult: nil,
                normalizedPoint: normPt,
                errorCode: capErr.errorCode,
                errorMessage: capErr.localizedDescription,
                errorActionEffect: postErrorEffect,
                shouldTriggerFatalIfUnresolved: capErr.isFatalSessionError
            )
        case .success(let dispatchRes):
            if !dispatchRes.ok {
                let effect: ActionEffect = (dispatchRes.actionEffect == ActionEffect.none && needsMove)
                    ? ActionEffect.partial
                    : (dispatchRes.actionEffect ?? ActionEffect.unknown)
                return PointerActOutcome(
                    ok: false,
                    geometryEpoch: postMoveGeom.epoch,
                    actionResult: nil,
                    normalizedPoint: normPt,
                    errorCode: "INPUT_FAILED",
                    errorMessage: dispatchRes.detail ?? "pointer action failed",
                    errorActionEffect: effect,
                    shouldTriggerFatalIfUnresolved: false
                )
            }
            return PointerActOutcome(
                ok: true,
                geometryEpoch: postMoveGeom.epoch,
                actionResult: dispatchRes,
                normalizedPoint: normPt,
                errorCode: nil,
                errorMessage: nil,
                errorActionEffect: nil,
                shouldTriggerFatalIfUnresolved: false
            )
        }
    }

    if let dispatchQueue {
        return await performActOnQueue(queue: dispatchQueue, postMoveAndDispatch)
    }
    return postMoveAndDispatch()
}

private func makeProtectedMoveExecutor(
    engine: ScreenCaptureEngine,
    expectedEpoch: Int,
    actionQueue: DispatchQueue
) -> @Sendable (Point2D, Int) async -> CheckedActionOutcome {
    return { pt, ms in
        await performActOnQueue(queue: actionQueue) {
            InputDriver.moveCursorChecked(
                to: pt,
                durationMs: ms,
                stepGate: { _, _, postStep in
                    engine.performProtectedActionStep(expectedEpoch: expectedEpoch, postStep)
                }
            )
        }
    }
}

func emitPointerActOutcome(
    _ outcome: PointerActOutcome,
    requestId: String?,
    engine: ScreenCaptureEngine,
    fallbackErrorMessage: String,
    emitResultOk: (String?, RecordActData) -> Void = {
        JSONOut.emitResultOk(requestId: $0, data: $1)
    },
    emitResultError: (String?, String, String, ActionEffect?) -> Void = {
        JSONOut.emitResultError(requestId: $0, code: $1, message: $2, actionEffect: $3)
    }
) {
    if outcome.ok, let actionResult = outcome.actionResult {
        emitResultOk(
            requestId,
            RecordActData(
                geometryEpoch: outcome.geometryEpoch,
                actionResult: actionResult,
                normalizedPoint: outcome.normalizedPoint
            )
        )
    } else {
        emitResultError(
            requestId,
            outcome.errorCode ?? "INPUT_FAILED",
            outcome.errorMessage ?? fallbackErrorMessage,
            outcome.errorActionEffect ?? ActionEffect.unknown
        )
        if outcome.shouldTriggerFatalIfUnresolved {
            engine.triggerFatalIfNeeded()
        }
    }
}

func runWithActiveAction(
    engine: ScreenCaptureEngine,
    requestId: String?,
    emitResultError: (String?, String, String, ActionEffect?) -> Void = {
        JSONOut.emitResultError(requestId: $0, code: $1, message: $2, actionEffect: $3)
    },
    _ body: () async -> Void
) async {
    do {
        try engine.beginActiveAction()
    } catch let capErr as CaptureEngineError {
        emitResultError(requestId, capErr.errorCode, capErr.localizedDescription, ActionEffect.none)
        engine.triggerFatalIfNeeded()
        return
    } catch {
        emitResultError(requestId, "CAPTURE_FAILED", error.localizedDescription, ActionEffect.none)
        engine.triggerFatalIfNeeded()
        return
    }
    await body()
    engine.endActiveAction()
}

func handleRecordCommand(
    _ cmd: RecordCommand,
    engine: ScreenCaptureEngine,
    boundWindowId: UInt32,
    boundPid: Int32,
    actionQueue: DispatchQueue,
    lookupLiveDisplay: (() -> DisplayInfo?)? = nil,
    emitInspectOk: (String?, RecordInspectData) -> Void = {
        JSONOut.emitResultOk(requestId: $0, data: $1)
    },
    emitEventOk: (String?, RecordEventData) -> Void = {
        JSONOut.emitResultOk(requestId: $0, data: $1)
    },
    emitResultError: (String?, String, String, ActionEffect?) -> Void = {
        JSONOut.emitResultError(requestId: $0, code: $1, message: $2, actionEffect: $3)
    }
) async -> Bool {
    let reqId = cmd.requestId

    switch cmd.op {
    case "inspect":
        if engine.captureMode == .display {
            emitResultError(
                reqId,
                "UNSUPPORTED_CAPTURE_MODE",
                "inspect is not supported in display capture mode",
                ActionEffect.none
            )
            return true
        }
        let liveWin = WindowInspector.findWindowSingle(windowId: boundWindowId)
        let geom: (epoch: Int, bounds: RectBox, scaleFactor: Double)
        do {
            geom = try engine.observeLiveGeometry(liveWin, notifyOnUnresolved: false)
        } catch let capErr as CaptureEngineError {
            emitResultError(reqId, capErr.errorCode, capErr.localizedDescription, ActionEffect.none)
            engine.triggerFatalIfNeeded()
            return true
        } catch {
            emitResultError(reqId, "CAPTURE_FAILED", error.localizedDescription, ActionEffect.none)
            return true
        }

        if let expected = cmd.expectedGeometryEpoch, expected != geom.epoch {
            emitResultError(
                reqId,
                "STALE_GEOMETRY",
                "Expected geometryEpoch \(expected), current is \(geom.epoch)",
                ActionEffect.none
            )
            return true
        }

        let maxDepth = max(1, min(20, cmd.maxDepth ?? 6))
        let limit = max(1, min(500, cmd.limit ?? 150))
        switch WindowInspector.inspectAccessibilityStrict(
            pid: boundPid,
            windowBounds: geom.bounds,
            windowTitle: liveWin?.title,
            query: cmd.query,
            maxDepth: maxDepth,
            limit: limit
        ) {
        case .success(let nodes):
            emitInspectOk(
                reqId,
                RecordInspectData(
                    geometryEpoch: geom.epoch,
                    windowBounds: geom.bounds,
                    nodes: nodes
                )
            )
        case .failure(.permissionDenied):
            emitResultError(
                reqId,
                "PERMISSION_DENIED",
                "Accessibility permission is required to inspect elements",
                ActionEffect.none
            )
        case .failure(.ambiguousWindow(let reason)):
            emitResultError(
                reqId,
                "AMBIGUOUS_AX_WINDOW",
                reason,
                ActionEffect.none
            )
        }
        return true

    case "act":
        if engine.captureMode == .display {
            emitResultError(
                reqId,
                "UNSUPPORTED_CAPTURE_MODE",
                "act is not supported in display capture mode",
                ActionEffect.none
            )
            return true
        }
        await runWithActiveAction(engine: engine, requestId: reqId) {
            guard AXIsProcessTrusted() else {
                JSONOut.emitResultError(
                    requestId: reqId,
                    code: "PERMISSION_DENIED",
                    message: "Accessibility permission is required for input actions",
                    actionEffect: ActionEffect.none
                )
                return
            }
            let liveWin = WindowInspector.findWindowSingle(windowId: boundWindowId)
            let geom: (epoch: Int, bounds: RectBox, scaleFactor: Double)
            do {
                geom = try engine.observeLiveGeometry(liveWin, notifyOnUnresolved: false)
            } catch let capErr as CaptureEngineError {
                emitCaptureError(requestId: reqId, error: capErr, actionEffect: ActionEffect.none)
                engine.triggerFatalIfNeeded()
                return
            } catch {
                JSONOut.emitResultError(requestId: reqId, code: "CAPTURE_FAILED", message: error.localizedDescription, actionEffect: ActionEffect.none)
                return
            }

            if let expected = cmd.expectedGeometryEpoch, expected != geom.epoch {
                JSONOut.emitResultError(
                    requestId: reqId,
                    code: "STALE_GEOMETRY",
                    message: "Expected geometryEpoch \(expected), current is \(geom.epoch)",
                    actionEffect: ActionEffect.none
                )
                return
            }
            guard let action = cmd.action,
                  ["move", "click", "right_click", "type", "scroll"].contains(action) else {
                JSONOut.emitResultError(
                    requestId: reqId,
                    code: "INVALID_ARGUMENT",
                    message: "Unsupported or missing action",
                    actionEffect: ActionEffect.none
                )
                return
            }

            let space = cmd.space ?? "window_norm"
            guard space == "window_norm" || space == "screen" else {
                JSONOut.emitResultError(
                    requestId: reqId,
                    code: "INVALID_ARGUMENT",
                    message: "space must be window_norm or screen",
                    actionEffect: ActionEffect.none
                )
                return
            }

            var targetScreenPt: Point2D?
            var targetNormPt: Point2D?

            if let x = cmd.x, let y = cmd.y {
                guard x.isFinite, y.isFinite else {
                    JSONOut.emitResultError(
                        requestId: reqId,
                        code: "INVALID_ARGUMENT",
                        message: "Coordinates must be finite numbers",
                        actionEffect: ActionEffect.none
                    )
                    return
                }
                if space == "window_norm" {
                    guard x >= 0.0, x <= 1.0, y >= 0.0, y <= 1.0 else {
                        JSONOut.emitResultError(
                            requestId: reqId,
                            code: "TARGET_OUT_OF_WINDOW",
                            message: "Normalized coordinates must be within [0, 1]",
                            actionEffect: ActionEffect.none
                        )
                        return
                    }
                    targetNormPt = Point2D(x: x, y: y)
                    targetScreenPt = Point2D(
                        x: geom.bounds.x + x * geom.bounds.w,
                        y: geom.bounds.y + y * geom.bounds.h
                    )
                } else {
                    guard geom.bounds.w > 0, geom.bounds.h > 0,
                          x >= geom.bounds.x, x <= geom.bounds.x + geom.bounds.w,
                          y >= geom.bounds.y, y <= geom.bounds.y + geom.bounds.h else {
                        JSONOut.emitResultError(
                            requestId: reqId,
                            code: "TARGET_OUT_OF_WINDOW",
                            message: "Screen coordinates lie outside bound window bounds",
                            actionEffect: ActionEffect.none
                        )
                        return
                    }
                    targetScreenPt = Point2D(x: x, y: y)
                    targetNormPt = Point2D(
                        x: (x - geom.bounds.x) / geom.bounds.w,
                        y: (y - geom.bounds.y) / geom.bounds.h
                    )
                }
            } else if cmd.x != nil || cmd.y != nil {
                JSONOut.emitResultError(
                    requestId: reqId,
                    code: "INVALID_ARGUMENT",
                    message: "Both x and y must be provided together",
                    actionEffect: ActionEffect.none
                )
                return
            }

            let durationMs = max(0, min(5000, cmd.durationMs ?? 240))
            let winTitle = liveWin?.title

            switch action {
            case "move":
                guard let screenPt = targetScreenPt else {
                    JSONOut.emitResultError(
                        requestId: reqId,
                        code: "INVALID_ARGUMENT",
                        message: "move requires x and y",
                        actionEffect: ActionEffect.none
                    )
                    return
                }
                let outcome = await executeVerifiedMoveAction(
                    engine: engine,
                    boundWindowId: boundWindowId,
                    boundPid: boundPid,
                    initialGeom: geom,
                    initialTitle: winTitle,
                    screenPt: screenPt,
                    normPt: targetNormPt,
                    durationMs: durationMs,
                    moveExecutor: makeProtectedMoveExecutor(
                        engine: engine,
                        expectedEpoch: geom.epoch,
                        actionQueue: actionQueue
                    )
                )
                emitPointerActOutcome(outcome, requestId: reqId, engine: engine, fallbackErrorMessage: "move failed")

            case "click", "right_click":
                guard let screenPt = targetScreenPt else {
                    JSONOut.emitResultError(
                        requestId: reqId,
                        code: "INVALID_ARGUMENT",
                        message: "\(action) requires x and y",
                        actionEffect: ActionEffect.none
                    )
                    return
                }
                let isRight = (action == "right_click")
                let outcome = await executeVerifiedPointerAction(
                    engine: engine,
                    boundWindowId: boundWindowId,
                    boundPid: boundPid,
                    initialGeom: geom,
                    initialTitle: winTitle,
                    screenPt: screenPt,
                    normPt: targetNormPt,
                    needsMove: true,
                    moveDurationMs: durationMs,
                    dispatchQueue: actionQueue,
                    lookupLiveWindow: { WindowInspector.findWindowSingle(windowId: boundWindowId) },
                    moveExecutor: makeProtectedMoveExecutor(
                        engine: engine,
                        expectedEpoch: geom.epoch,
                        actionQueue: actionQueue
                    ),
                    finalDispatcher: { pt in
                        InputDriver.click(at: pt, rightButton: isRight)
                    }
                )
                emitPointerActOutcome(outcome, requestId: reqId, engine: engine, fallbackErrorMessage: "click failed")

            case "type":
                guard let text = cmd.text, !text.isEmpty else {
                    JSONOut.emitResultError(
                        requestId: reqId,
                        code: "INVALID_ARGUMENT",
                        message: "type requires non-empty text",
                        actionEffect: ActionEffect.none
                    )
                    return
                }
                let outcome = await performActOnQueue(queue: actionQueue) {
                    executeVerifiedTypeAction(
                        engine: engine,
                        boundWindowId: boundWindowId,
                        boundPid: boundPid,
                        initialGeom: geom,
                        initialTitle: winTitle,
                        text: text,
                        lookupLiveWindow: { WindowInspector.findWindowSingle(windowId: boundWindowId) }
                    )
                }
                emitPointerActOutcome(outcome, requestId: reqId, engine: engine, fallbackErrorMessage: "type failed")

            case "scroll":
                let deltaY = cmd.deltaY ?? -120
                let effectivePt: Point2D
                let needsMove: Bool
                let reportedTargetForWheel: Point2D?
                let resolvedNormPt: Point2D?
                if let explicitPt = targetScreenPt {
                    effectivePt = explicitPt
                    needsMove = true
                    reportedTargetForWheel = explicitPt
                    resolvedNormPt = targetNormPt
                } else {
                    let cur = InputDriver.currentCursorLocation()
                    let curPt = Point2D(x: cur.x, y: cur.y)
                    if rectContainsPoint(geom.bounds, curPt) {
                        effectivePt = curPt
                        needsMove = false
                        reportedTargetForWheel = nil
                        resolvedNormPt = targetNormPt
                    } else {
                        let centerPt = Point2D(
                            x: geom.bounds.x + geom.bounds.w * 0.5,
                            y: geom.bounds.y + geom.bounds.h * 0.5
                        )
                        effectivePt = centerPt
                        needsMove = true
                        reportedTargetForWheel = centerPt
                        resolvedNormPt = Point2D(x: 0.5, y: 0.5)
                    }
                }

                let scrollMoveDuration = min(durationMs, 160)
                let outcome = await executeVerifiedPointerAction(
                    engine: engine,
                    boundWindowId: boundWindowId,
                    boundPid: boundPid,
                    initialGeom: geom,
                    initialTitle: winTitle,
                    screenPt: effectivePt,
                    normPt: resolvedNormPt,
                    needsMove: needsMove,
                    moveDurationMs: scrollMoveDuration,
                    dispatchQueue: actionQueue,
                    lookupLiveWindow: { WindowInspector.findWindowSingle(windowId: boundWindowId) },
                    moveExecutor: makeProtectedMoveExecutor(
                        engine: engine,
                        expectedEpoch: geom.epoch,
                        actionQueue: actionQueue
                    ),
                    finalDispatcher: { _ in
                        InputDriver.scrollWheelOnly(deltaY: deltaY, reportedPoint: reportedTargetForWheel)
                    }
                )
                emitPointerActOutcome(outcome, requestId: reqId, engine: engine, fallbackErrorMessage: "scroll failed")

            default:
                JSONOut.emitResultError(requestId: reqId, code: "INVALID_ARGUMENT", message: "Unsupported action", actionEffect: ActionEffect.none)
            }
        }
        return true

    case "event":
        executeEventCommand(
            cmd,
            engine: engine,
            lookupLiveWindow: {
                WindowInspector.findWindowSingle(windowId: boundWindowId)
            },
            lookupLiveDisplay: lookupLiveDisplay,
            emitResultOk: emitEventOk,
            emitResultError: emitResultError
        )
        return true

    case "stop":
        return false

    default:
        emitResultError(
            reqId,
            "UNKNOWN_OP",
            "Unsupported operation",
            ActionEffect.none
        )
        return true
    }
}

@main
struct AgentCaptureMain {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let subcmd = args.first, subcmd != "--help", subcmd != "-h", subcmd != "help" else {
            printHelp()
            return
        }

        switch subcmd {
        case "permissions":
            JSONOut.printPretty(WindowInspector.checkPermissions())

        case "self-test":
            let report = await SelfTester.runAll()
            JSONOut.printPretty(report)
            if !report.ok {
                exit(1)
            }

        case "list-windows":
            let appFilter = argValue("--app", in: args)
            let windows = WindowInspector.listWindows(appFilter: appFilter)
            JSONOut.printPretty(windows)

        case "list-microphones":
            JSONOut.emitLine(CaptureMicrophones.devices().map { CaptureMicrophoneInfo(id: $0.uniqueID, name: $0.localizedName) })
        case "list-cameras":
            JSONOut.printPretty(CaptureCameras.info())
        case "list-displays":
            let displays = WindowInspector.listDisplays()
            JSONOut.printPretty(displays)

        case "inspect-ax":
            guard let pidStr = argValue("--pid", in: args), let pid = Int32(pidStr) else {
                JSONOut.logStderr("Missing or invalid --pid")
                exit(2)
            }
            let winBounds: RectBox?
            let winTitle: String?
            if let widStr = argValue("--window-id", in: args) {
                guard let wid = UInt32(widStr) else {
                    JSONOut.logStderr("Invalid --window-id")
                    exit(2)
                }
                guard let win = WindowInspector.findWindow(windowId: wid) else {
                    JSONOut.logStderr("Window \(wid) not found")
                    exit(1)
                }
                guard win.pid == pid else {
                    JSONOut.logStderr("Window \(wid) belongs to pid \(win.pid), expected \(pid)")
                    exit(1)
                }
                winBounds = win.bounds
                winTitle = win.title
            } else {
                let matchingWindows = WindowInspector.listWindows(appFilter: nil).filter { $0.pid == pid }
                winBounds = matchingWindows.count == 1 ? matchingWindows[0].bounds : nil
                winTitle = matchingWindows.count == 1 ? matchingWindows[0].title : nil
            }
            let query = argValue("--query", in: args)
            let maxDepth = max(1, min(20, Int(argValue("--max-depth", in: args) ?? "6") ?? 6))
            let limit = max(1, min(500, Int(argValue("--limit", in: args) ?? "150") ?? 150))
            let nodes = WindowInspector.inspectAccessibility(
                pid: pid,
                windowBounds: winBounds,
                windowTitle: winTitle,
                query: query,
                maxDepth: maxDepth,
                limit: limit
            )
            JSONOut.printPretty(nodes)

        case "act":
            guard let action = argValue("--action", in: args) else {
                JSONOut.logStderr("Missing --action")
                exit(2)
            }
            let x = Double(argValue("--x", in: args) ?? "")
            let y = Double(argValue("--y", in: args) ?? "")
            let durationMs = Int(argValue("--duration-ms", in: args) ?? "280") ?? 280

            switch action {
            case "move":
                guard let x, let y, x.isFinite, y.isFinite else {
                    JSONOut.logStderr("move requires finite --x and --y")
                    exit(2)
                }
                JSONOut.printPretty(InputDriver.moveCursor(to: Point2D(x: x, y: y), durationMs: durationMs))
            case "click", "right_click":
                guard let x, let y, x.isFinite, y.isFinite else {
                    JSONOut.logStderr("\(action) requires finite --x and --y")
                    exit(2)
                }
                _ = InputDriver.moveCursor(to: Point2D(x: x, y: y), durationMs: durationMs)
                JSONOut.printPretty(InputDriver.click(at: Point2D(x: x, y: y), rightButton: action == "right_click"))
            case "type":
                guard let text = argValue("--text", in: args), !text.isEmpty else {
                    JSONOut.logStderr("type requires non-empty --text")
                    exit(2)
                }
                JSONOut.printPretty(InputDriver.typeText(text))
            case "scroll":
                let target = (x != nil && y != nil && x!.isFinite && y!.isFinite) ? Point2D(x: x!, y: y!) : nil
                let deltaY = Int32(argValue("--delta-y", in: args) ?? "-120") ?? -120
                JSONOut.printPretty(InputDriver.scroll(at: target, deltaY: deltaY))
            default:
                JSONOut.logStderr("Unknown --action: \(action)")
                exit(2)
            }

        case "record":
            let parsedOptions: RecordCliOptions
            switch parseRecordCliArgs(Array(args.dropFirst())) {
            case .success(let opts):
                parsedOptions = opts
            case .failure(let err):
                JSONOut.emitFatal(code: "INVALID_ARGUMENTS", message: err.message)
                JSONOut.logStderr(err.message)
                exit(2)
            }

            let outURL = URL(fileURLWithPath: parsedOptions.outPath, isDirectory: true)
            var activeEngine: ScreenCaptureEngine?
            var cameraPreviewPublisher: CameraPreviewPublisher?
            var stopRequestId: String?

            do {
                if let path = parsedOptions.cameraPreviewDirectory {
                    cameraPreviewPublisher = try CameraPreviewPublisher(directoryPath: path) {
                        JSONOut.emitLine($0)
                    }
                }
                let engine: ScreenCaptureEngine
                let boundWid: UInt32
                let boundPid: Int32

                switch parsedOptions.target {
                case .window(let wid):
                    guard let win = WindowInspector.findWindow(windowId: wid) else {
                        JSONOut.emitFatal(code: "WINDOW_NOT_FOUND", message: "Window \(wid) not found")
                        JSONOut.logStderr("Window \(wid) not found")
                        exit(1)
                    }
                    engine = try ScreenCaptureEngine(
                        windowInfo: win,
                        outDir: outURL,
                        fps: parsedOptions.fps,
                        showsCursor: !parsedOptions.hideCursor
                    )
                    boundWid = wid
                    boundPid = win.pid

                case .display(let displayId, let excludeBundleIds, let maxPixelWidth, let region):
                    guard let displayInfo = WindowInspector.findDisplay(displayId: displayId, includeScreenInfo: true) else {
                        JSONOut.emitFatal(code: "WINDOW_NOT_FOUND", message: "Display \(displayId) not found")
                        JSONOut.logStderr("Display \(displayId) not found")
                        exit(1)
                    }
                    engine = try ScreenCaptureEngine(
                        displayInfo: displayInfo,
                        outDir: outURL,
                        fps: parsedOptions.fps,
                        showsCursor: !parsedOptions.hideCursor,
                        excludedBundleIds: excludeBundleIds,
                        maxPixelWidth: maxPixelWidth,
                        region: region
                    )
                    boundWid = 0
                    boundPid = 0
                }

                activeEngine = engine
                engine.setOnFatal { code, message in
                    JSONOut.emitFatal(code: code, message: message)
                    exit(1)
                }

                let readyMsg = try await engine.start(
                    audio: parsedOptions.audio,
                    cameraDeviceID: parsedOptions.cameraDeviceID,
                    cameraPreviewPublisher: cameraPreviewPublisher
                )
                JSONOut.emitLine(readyMsg)
                engine.startAudioMonitoring()

                if parsedOptions.durationSec > 0 {
                    try await Task.sleep(nanoseconds: UInt64(parsedOptions.durationSec * 1_000_000_000))
                    let stopped = try await engine.stop()
                    JSONOut.emitLine(RecordStoppedMessage(
                        type: "stopped",
                        sessionId: stopped.manifest.sessionId,
                        manifestPath: stopped.manifestPath,
                        manifest: stopped.manifest
                    ))
                    cameraPreviewPublisher?.stop()
                    exit(0)
                }

                let actionQueue = DispatchQueue(label: "agent.screen.studio.action.exec")
                let decoder = JSONDecoder()
                var shouldExitLoop = false

                for await event in startStdinReader() {
                    switch parseStdinLineEvent(event, decoder: decoder) {
                    case .eof:
                        shouldExitLoop = true
                    case .ignoreEmpty:
                        continue
                    case .error(let errReqId, let code, let message):
                        JSONOut.emitResultError(
                            requestId: errReqId,
                            code: code,
                            message: message,
                            actionEffect: ActionEffect.none
                        )
                    case .command(let cmd):
                        let shouldContinue = await handleRecordCommand(
                            cmd,
                            engine: engine,
                            boundWindowId: boundWid,
                            boundPid: boundPid,
                            actionQueue: actionQueue
                        )
                        if !shouldContinue {
                            stopRequestId = cmd.requestId
                            shouldExitLoop = true
                        }
                    }
                    if shouldExitLoop {
                        break
                    }
                }

                let stopped = try await engine.stop()
                if let stopRequestId {
                    JSONOut.emitResultOk(
                        requestId: stopRequestId,
                        data: RecordStopData(
                            sessionId: stopped.manifest.sessionId,
                            manifestPath: stopped.manifestPath,
                            durationMs: stopped.manifest.durationMs,
                            durationUs: stopped.manifest.durationUs
                        )
                    )
                }
                JSONOut.emitLine(RecordStoppedMessage(
                    type: "stopped",
                    sessionId: stopped.manifest.sessionId,
                    manifestPath: stopped.manifestPath,
                    manifest: stopped.manifest
                ))
                cameraPreviewPublisher?.stop()
                exit(0)
            } catch {
                cameraPreviewPublisher?.stop()
                let msg = finalizeRecordStopFailure(error, stopRequestId: stopRequestId, engine: activeEngine)
                JSONOut.logStderr("Recording failed: \(msg)")
                exit(1)
            }

        default:
            JSONOut.logStderr("Unknown subcommand: \(subcmd)")
            printHelp()
            exit(2)
        }
    }
}
