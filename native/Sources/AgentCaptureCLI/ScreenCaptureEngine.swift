import AppKit
import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Foundation
import ScreenCaptureKit

enum CaptureEngineError: Error, LocalizedError {
    case permissionDenied(String)
    case windowNotFound(String)
    case sessionAlreadyExists(String)
    case staleGeometry(String)
    case geometryPendingFrame(String)
    case geometryMappingUnresolved(String)
    case eventWriteFailed(String)
    case eventLogCorrupted(String)
    case invalidArgument(String)
    case invalidState(String)
    case captureFailed(String)
    case alreadyStopping

    var errorCode: String {
        switch self {
        case .permissionDenied:
            return "PERMISSION_DENIED"
        case .windowNotFound:
            return "WINDOW_NOT_FOUND"
        case .sessionAlreadyExists:
            return "SESSION_EXISTS"
        case .staleGeometry:
            return "STALE_GEOMETRY"
        case .geometryPendingFrame:
            return "GEOMETRY_PENDING_FRAME"
        case .geometryMappingUnresolved:
            return "GEOMETRY_MAPPING_UNRESOLVED"
        case .eventWriteFailed:
            return "EVENT_WRITE_FAILED"
        case .eventLogCorrupted:
            return "EVENT_LOG_CORRUPTED"
        case .invalidArgument:
            return "INVALID_ARGUMENT"
        case .invalidState:
            return "INVALID_STATE"
        case .captureFailed:
            return "CAPTURE_FAILED"
        case .alreadyStopping:
            return "ALREADY_STOPPING"
        }
    }

    var isFatalSessionError: Bool {
        switch self {
        case .geometryMappingUnresolved, .eventWriteFailed, .eventLogCorrupted, .captureFailed:
            return true
        default:
            return false
        }
    }

    var errorDescription: String? {
        switch self {
        case .permissionDenied(let msg),
             .windowNotFound(let msg),
             .sessionAlreadyExists(let msg),
             .staleGeometry(let msg),
             .geometryPendingFrame(let msg),
             .geometryMappingUnresolved(let msg),
             .eventWriteFailed(let msg),
             .eventLogCorrupted(let msg),
             .invalidArgument(let msg),
             .invalidState(let msg),
             .captureFailed(let msg):
            return msg
        case .alreadyStopping:
            return "Recording is already stopping"
        }
    }
}

func validateEventBbox(phase: FocusPhase, bbox: RectBox?) -> String? {
    if let bbox {
        guard bbox.x.isFinite && bbox.y.isFinite && bbox.w.isFinite && bbox.h.isFinite else {
            return "bbox must contain finite numbers"
        }
    }
    guard phase == .mask else {
        return nil
    }
    guard let bbox else {
        return "mask event requires bbox"
    }
    guard bbox.w > 0 && bbox.h > 0 else {
        return "mask bbox must have positive width and height"
    }
    let clippedW = min(1.0, bbox.x + bbox.w) - max(0.0, bbox.x)
    let clippedH = min(1.0, bbox.y + bbox.h) - max(0.0, bbox.y)
    guard clippedW > 0 && clippedH > 0 else {
        return "mask bbox must intersect normalized window bounds [0, 1] x [0, 1]"
    }
    return nil
}

protocol EventLogSink: AnyObject, Sendable {
    func writeLineData(_ data: Data) throws
    func synchronize() throws
    func close() throws
}

final class FileDescriptorEventLogSink: EventLogSink, @unchecked Sendable {
    typealias WriteAttempt = @Sendable (_ fd: Int32, _ bytes: ArraySlice<UInt8>) -> (written: Int, errCode: Int32)
    typealias TruncateFn = @Sendable (_ fd: Int32, _ length: off_t) -> (status: Int32, errCode: Int32)
    typealias SeekFn = @Sendable (_ fd: Int32, _ offset: off_t, _ whence: Int32) -> (offset: off_t, errCode: Int32)

    private let lock = NSLock()
    private var fd: Int32
    private let truncateFn: TruncateFn
    private let seekFn: SeekFn
    private let customWriteAttempt: WriteAttempt?

    private static func defaultTruncate(fd: Int32, length: off_t) -> (status: Int32, errCode: Int32) {
        let rc = Darwin.ftruncate(fd, length)
        return (rc, rc == 0 ? 0 : errno)
    }

    private static func defaultSeek(fd: Int32, offset: off_t, whence: Int32) -> (offset: off_t, errCode: Int32) {
        let pos = Darwin.lseek(fd, offset, whence)
        return (pos, pos >= 0 ? 0 : errno)
    }

    init(
        fileDescriptor: Int32,
        truncateFn: @escaping TruncateFn = FileDescriptorEventLogSink.defaultTruncate,
        seekFn: @escaping SeekFn = FileDescriptorEventLogSink.defaultSeek,
        customWriteAttempt: WriteAttempt? = nil
    ) {
        self.fd = fileDescriptor
        self.truncateFn = truncateFn
        self.seekFn = seekFn
        self.customWriteAttempt = customWriteAttempt
    }

    deinit {
        lock.lock()
        let currentFd = fd
        fd = -1
        lock.unlock()
        if currentFd >= 0 {
            _ = Darwin.close(currentFd)
        }
    }

    func writeLineData(_ data: Data) throws {
        guard !data.isEmpty else { return }
        lock.lock()
        defer { lock.unlock() }

        guard fd >= 0 else {
            throw CaptureEngineError.eventWriteFailed("Event log sink is closed")
        }

        let (startOffset, startSeekErr) = seekFn(fd, 0, SEEK_END)
        if startOffset < 0 {
            throw CaptureEngineError.eventWriteFailed("Failed to seek end of events.jsonl (errno=\(startSeekErr))")
        }

        var writtenTotal = 0
        var writeErrCode: Int32?
        if let customWriteAttempt {
            let bytes = [UInt8](data)
            while writtenTotal < bytes.count {
                let (written, errCode) = customWriteAttempt(fd, bytes[writtenTotal...])
                if written > 0 {
                    writtenTotal += written
                } else if written < 0 && errCode == EINTR {
                    continue
                } else {
                    writeErrCode = written == 0 ? EIO : errCode
                    break
                }
            }
        } else {
            writeErrCode = data.withUnsafeBytes { rawBuf in
                guard let baseAddr = rawBuf.baseAddress else { return nil }
                while writtenTotal < rawBuf.count {
                    let ptr = baseAddr.advanced(by: writtenTotal)
                    let remaining = rawBuf.count - writtenTotal
                    let n = Darwin.write(fd, ptr, remaining)
                    if n > 0 {
                        writtenTotal += n
                    } else if n < 0 && errno == EINTR {
                        continue
                    } else {
                        return n == 0 ? EIO : errno
                    }
                }
                return nil
            }
        }

        if let errCode = writeErrCode {
            var truncRc: Int32 = -1
            var truncErr: Int32 = 0
            repeat {
                (truncRc, truncErr) = truncateFn(fd, startOffset)
            } while truncRc != 0 && truncErr == EINTR

            var reseekPos: off_t = -1
            var reseekErr: Int32 = 0
            repeat {
                (reseekPos, reseekErr) = seekFn(fd, startOffset, SEEK_SET)
            } while reseekPos < 0 && reseekErr == EINTR

            var rollbackFailures: [String] = []
            if truncRc != 0 {
                rollbackFailures.append("ftruncate failed (status=\(truncRc), errno=\(truncErr))")
            }
            if reseekPos != startOffset {
                rollbackFailures.append("lseek failed (offset=\(reseekPos) != expected \(startOffset), errno=\(reseekErr))")
            }

            if !rollbackFailures.isEmpty {
                let rollbackDetail = rollbackFailures.joined(separator: "; ")
                throw CaptureEngineError.eventLogCorrupted(
                    "EVENT_LOG_CORRUPTED: Failed to write events.jsonl (errno=\(errCode), wrote=\(writtenTotal)/\(data.count)) and rollback failed [\(rollbackDetail)]; events.jsonl may retain corrupted partial line"
                )
            }

            throw CaptureEngineError.eventWriteFailed(
                "Failed to write events.jsonl (errno=\(errCode), wrote=\(writtenTotal)/\(data.count)); rolled back cleanly to offset \(startOffset)"
            )
        }
    }

    func synchronize() throws {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else {
            throw CaptureEngineError.eventWriteFailed("Event log sink is closed before synchronize")
        }
        while Darwin.fsync(fd) != 0 {
            let errCode = errno
            if errCode == EINTR {
                continue
            }
            throw CaptureEngineError.eventWriteFailed("Failed to synchronize events.jsonl (errno=\(errCode))")
        }
    }

    func close() throws {
        lock.lock()
        defer { lock.unlock() }
        guard fd >= 0 else { return }
        let targetFd = fd
        fd = -1
        if Darwin.close(targetFd) != 0 {
            let errCode = errno
            throw CaptureEngineError.eventWriteFailed("Failed to close events.jsonl (errno=\(errCode))")
        }
    }
}

struct FrameGeometryCheckResult: Sendable, Equatable {
    let isResolved: Bool
    let failureReason: String?
    let epochChanged: Bool
    let newBounds: RectBox
    let newScaleFactor: Double
    var sourceCropRectPx: CGRect? = nil
}

struct PendingGeometryTransition: Sendable, Equatable {
    let observationSeq: UInt64
    let observedBounds: RectBox
    let observedAtContinuousNs: UInt64
}

struct FrameGeometrySnapshot: Sendable {
    let observationSeq: UInt64
    let initialBounds: RectBox
    let initialScaleFactor: Double
    let currentBounds: RectBox
    let currentScaleFactor: Double
    let firstPTS: CMTime?
    let sourceWidth: Int
    let sourceHeight: Int
}

struct DisplayCaptureDimensions: Sendable, Equatable {
    let pixelWidth: Int
    let pixelHeight: Int
    let effectiveScaleFactor: Double
}

struct DisplayCaptureRegion: Sendable, Equatable {
    let x: Int
    let y: Int
    let width: Int
    let height: Int

    var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    var cliString: String {
        "\(x),\(y),\(width),\(height)"
    }
}

struct AutoAppSwitchTracker: Sendable {
    let debounceNs: UInt64
    private(set) var committedPid: Int32?
    private var lastEmittedNs: UInt64?

    init(debounceNs: UInt64 = 300_000_000, initialPid: Int32? = nil) {
        self.debounceNs = debounceNs
        self.committedPid = initialPid
    }

    mutating func seedInitialPid(_ pid: Int32?) {
        self.committedPid = pid
    }

    mutating func evaluate(
        selection: FrontmostWindowSelection,
        nowNs: UInt64
    ) -> ResolvedDisplayFocusTarget? {
        switch selection {
        case .excludedAppOnTop, .none:
            return nil
        case .selected(let target):
            guard target.pid != committedPid else {
                return nil
            }
            if let lastEmittedNs, nowNs >= lastEmittedNs, nowNs - lastEmittedNs < debounceNs {
                return nil
            }
            committedPid = target.pid
            lastEmittedNs = nowNs
            return target
        }
    }
}

/// Retries the optional stop-time held frame without blocking the capture writer
/// queue. The queue serializes retries, timeout, and completion so the finish
/// callback can only run once.
private final class WriterTailFrameAppendRetry: @unchecked Sendable {
    private let queue: DispatchQueue
    private let timeout: DispatchTimeInterval
    private let append: () -> Bool?
    private let finish: (Bool) -> Void
    private var completed = false

    init(
        queue: DispatchQueue,
        timeout: DispatchTimeInterval,
        append: @escaping () -> Bool?,
        finish: @escaping (Bool) -> Void
    ) {
        self.queue = queue
        self.timeout = timeout
        self.append = append
        self.finish = finish
    }

    func start() {
        queue.asyncAfter(deadline: .now() + timeout) { [self] in complete(false) }
        attempt()
    }

    private func attempt() {
        guard !completed else { return }
        switch append() {
        case .some(true):
            complete(true)
        case .some(false):
            complete(false)
        case .none:
            queue.asyncAfter(deadline: .now() + .milliseconds(20)) { [self] in attempt() }
        }
    }

    private func complete(_ appended: Bool) {
        guard !completed else { return }
        completed = true
        finish(appended)
    }
}

final class ScreenCaptureEngine: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let captureMode: CaptureMode
    let initialWindowInfo: WindowInfo
    let initialDisplayInfo: DisplayInfo?
    let excludedBundleIds: [String]
    private let excludedBundleIdSet: Set<String>
    let maxPixelWidth: Int
    let captureRegion: DisplayCaptureRegion?
    let outDir: URL
    let fps: Int
    let showsCursor: Bool

    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    private let audio = CaptureAudioRecorder()
    private var cameraRecorder: CaptureCameraRecorder?
    private var audioTimer: DispatchSourceTimer?
    // Keep the last committed frame so stop can cover a static screen and align
    // the final video frame with the requested stop time.
    private var lastCommittedVideoBuffer: CVPixelBuffer?
    private var stopWriterReadyOverrideForSelfTest: (@Sendable () -> Bool)?

    private let writeQueue = DispatchQueue(label: "agent.screen.studio.capture.write")
    private let monitorQueue = DispatchQueue(label: "agent.screen.studio.capture.monitor")
    private let stateLock = NSLock()
    private var geometryTimer: DispatchSourceTimer?
    private lazy var windowCropContext = CIContext(options: [.cacheIntermediates: false])
    private var workspaceActivationObserver: NSObjectProtocol?

    private var anchorHostTimeNs: UInt64 = 0
    private var firstPTS: CMTime?
    private var lastPTS: CMTime = .zero
    private var frameCount: Int = 0
    private var sessionStarted = false
    private var isStopping = false
    private var eventsClosed = false
    private var eventSeq = 0
    private var autoAppSwitchSeq = 0
    private var appSwitchTracker = AutoAppSwitchTracker()
    private var sourceWidth = 0
    private var sourceHeight = 0
    private var initialScaleFactor = 1.0
    private var scaleFactor = 1.0
    private var initialDisplayNativeScale = 1.0
    private var currentEpoch = 1
    private var initialDisplayBounds: RectBox?
    private var resolvedWindowInfo: WindowInfo
    private var initialBounds: RectBox
    private var currentBounds: RectBox
    private var geometryEpochs: [GeometryEpochInfo] = []
    private var geometryObservationSeq: UInt64 = 0
    private var pendingGeometryTransition: PendingGeometryTransition?
    private var mappingUnresolvedReason: String?
    private var eventLogCorruptedReason: String?
    private var eventWriteFailureReason: String?
    private var fatalStreamError: Error?
    private var fatalEmitted = false
    private var activeActionDepth = 0
    private var deferredFatal: (code: String, message: String)?

    private var startContinuation: CheckedContinuation<RecordReadyMessage, Error>?
    private var readyMessage: RecordReadyMessage?
    private var onFatalCallback: (@Sendable (String, String) -> Void)?
    private var stopStreamOverrideForSelfTest: (@Sendable () async throws -> Void)?

    private let eventSink: any EventLogSink
    private let movieURL: URL

    convenience init(
        windowInfo: WindowInfo,
        outDir: URL,
        fps: Int,
        showsCursor: Bool,
        eventSink: (any EventLogSink)? = nil
    ) throws {
        try self.init(
            captureMode: .window,
            windowInfo: windowInfo,
            displayInfo: nil,
            excludedBundleIds: [],
            maxPixelWidth: 3840,
            captureRegion: nil,
            outDir: outDir,
            fps: fps,
            showsCursor: showsCursor,
            eventSink: eventSink
        )
    }

    convenience init(
        displayInfo: DisplayInfo,
        outDir: URL,
        fps: Int,
        showsCursor: Bool,
        excludedBundleIds: [String] = [],
        maxPixelWidth: Int = 3840,
        region: DisplayCaptureRegion? = nil,
        eventSink: (any EventLogSink)? = nil
    ) throws {
        let resolvedCaptureBounds = try Self.resolveDisplayCaptureBounds(
            displayBounds: displayInfo.bounds,
            region: region
        )
        let syntheticWindow = WindowInfo(
            windowId: 0,
            pid: 0,
            appName: "Display \(displayInfo.displayId)",
            bundleId: nil,
            title: displayInfo.name ?? "Display \(displayInfo.displayId)",
            bounds: resolvedCaptureBounds,
            isOnScreen: true,
            layer: 0
        )
        try self.init(
            captureMode: .display,
            windowInfo: syntheticWindow,
            displayInfo: displayInfo,
            excludedBundleIds: excludedBundleIds,
            maxPixelWidth: maxPixelWidth,
            captureRegion: region,
            outDir: outDir,
            fps: fps,
            showsCursor: showsCursor,
            eventSink: eventSink
        )
    }

    private init(
        captureMode: CaptureMode,
        windowInfo: WindowInfo,
        displayInfo: DisplayInfo?,
        excludedBundleIds: [String],
        maxPixelWidth: Int,
        captureRegion: DisplayCaptureRegion?,
        outDir: URL,
        fps: Int,
        showsCursor: Bool,
        eventSink: (any EventLogSink)?
    ) throws {
        self.captureMode = captureMode
        self.initialWindowInfo = windowInfo
        self.initialDisplayInfo = displayInfo
        var seenExcluded = Set<String>()
        var normalizedExcluded: [String] = []
        for raw in excludedBundleIds {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seenExcluded.insert(trimmed).inserted {
                normalizedExcluded.append(trimmed)
            }
        }
        self.excludedBundleIds = normalizedExcluded
        self.excludedBundleIdSet = seenExcluded
        self.maxPixelWidth = max(2, maxPixelWidth)
        self.captureRegion = captureRegion
        self.initialDisplayBounds = displayInfo?.bounds
        self.resolvedWindowInfo = windowInfo
        self.initialBounds = windowInfo.bounds
        self.currentBounds = windowInfo.bounds
        self.outDir = outDir.standardizedFileURL
        self.fps = max(15, min(60, fps))
        self.showsCursor = showsCursor

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: self.outDir.path, isDirectory: &isDir), !isDir.boolValue {
            throw CaptureEngineError.sessionAlreadyExists("Output path exists and is not a directory: \(self.outDir.path)")
        }

        let manifestURL = self.outDir.appendingPathComponent("manifest.json")
        let eventsURL = self.outDir.appendingPathComponent("events.jsonl")
        let movieURL = self.outDir.appendingPathComponent("media/screen.mov")
        if fm.fileExists(atPath: manifestURL.path) ||
           fm.fileExists(atPath: eventsURL.path) ||
           fm.fileExists(atPath: movieURL.path) {
            throw CaptureEngineError.sessionAlreadyExists("Session output directory already contains existing recording artifacts")
        }

        let mediaDir = self.outDir.appendingPathComponent("media", isDirectory: true)
        try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        if let eventSink {
            self.eventSink = eventSink
        } else {
            let fd = Darwin.open(eventsURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            if fd < 0 {
                throw CaptureEngineError.sessionAlreadyExists("Failed to create events.jsonl exclusively (errno=\(errno))")
            }
            self.eventSink = FileDescriptorEventLogSink(fileDescriptor: fd)
        }
        self.movieURL = movieURL
        super.init()
    }

    deinit {
        stopGeometryMonitorTimer()
        stopWorkspaceActivationObserver()
        closeEventsHandleLoggingFailure(context: "deinit")
    }

    private func withStateLock<T>(_ body: () throws -> T) rethrows -> T {
        stateLock.lock()
        defer { stateLock.unlock() }
        return try body()
    }

    static func parseDisplayRegion(_ raw: String) -> Result<DisplayCaptureRegion, CaptureEngineError> {
        let parts = raw.split(separator: ",", omittingEmptySubsequences: false)
        guard parts.count == 4 else {
            return .failure(.invalidArgument("Invalid --region format '\(raw)'; expected integer x,y,w,h"))
        }
        var parsed: [Int] = []
        parsed.reserveCapacity(4)
        for part in parts {
            let token = String(part)
            guard !token.isEmpty, let value = Int(token) else {
                return .failure(.invalidArgument("Invalid --region integer component in '\(raw)'; expected integer x,y,w,h"))
            }
            parsed.append(value)
        }
        let x = parsed[0]
        let y = parsed[1]
        let width = parsed[2]
        let height = parsed[3]
        guard x >= 0, y >= 0, width > 0, height > 0 else {
            return .failure(.invalidArgument("Display --region must satisfy x >= 0, y >= 0, w > 0, h > 0 (got '\(raw)')"))
        }
        guard !x.addingReportingOverflow(width).overflow,
              !y.addingReportingOverflow(height).overflow else {
            return .failure(.invalidArgument("Display --region coordinates overflow integer bounds (got '\(raw)')"))
        }
        return .success(DisplayCaptureRegion(x: x, y: y, width: width, height: height))
    }

    static func cameraTrackForScreenDuration(
        _ candidate: RecordingCameraTrack?,
        durationMs: Int64
    ) -> RecordingCameraTrack? {
        guard let candidate, durationMs > 0, candidate.startOffsetMs >= 0,
              Int64(candidate.startOffsetMs) < durationMs else { return nil }
        return candidate
    }

    static func resolveDisplayCaptureBounds(
        displayBounds: RectBox,
        region: DisplayCaptureRegion?
    ) throws -> RectBox {
        guard displayBounds.x.isFinite, displayBounds.y.isFinite,
              displayBounds.w.isFinite, displayBounds.h.isFinite,
              displayBounds.w > 0, displayBounds.h > 0 else {
            throw CaptureEngineError.invalidArgument("Display bounds are invalid or non-positive")
        }
        guard let region else {
            return displayBounds
        }
        guard region.x >= 0, region.y >= 0, region.width > 0, region.height > 0 else {
            throw CaptureEngineError.invalidArgument(
                "Display capture region (\(region.cliString)) must have x >= 0, y >= 0, w > 0, h > 0"
            )
        }
        guard !region.x.addingReportingOverflow(region.width).overflow,
              !region.y.addingReportingOverflow(region.height).overflow else {
            throw CaptureEngineError.invalidArgument(
                "Display capture region (\(region.cliString)) overflows integer bounds"
            )
        }
        let right = Double(region.x) + Double(region.width)
        let bottom = Double(region.y) + Double(region.height)
        guard right <= displayBounds.w, bottom <= displayBounds.h else {
            throw CaptureEngineError.invalidArgument(
                "Display capture region (\(region.cliString)) is out of bounds for display size \(Int(displayBounds.w))x\(Int(displayBounds.h))"
            )
        }
        return RectBox(
            x: displayBounds.x + Double(region.x),
            y: displayBounds.y + Double(region.y),
            w: Double(region.width),
            h: Double(region.height)
        )
    }

    static func makeStreamConfiguration(
        widthPx: Int,
        heightPx: Int,
        fps: Int,
        showsCursor: Bool,
        captureMode: CaptureMode,
        region: DisplayCaptureRegion?
    ) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.width = widthPx
        config.height = heightPx
        config.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(fps))
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = showsCursor
        config.queueDepth = 6
        if captureMode == .display, let region {
            config.sourceRect = region.cgRect
        }
        return config
    }

    static func isDisplayContentRectValid(
        _ cr: CGRect,
        expectedCaptureBounds: RectBox,
        expectedSourceWidth: Int,
        expectedSourceHeight: Int,
        observedNativeScale: Double
    ) -> Bool {
        guard cr.width > 0, cr.height > 0 else {
            return true
        }
        let safeScale = (observedNativeScale.isFinite && observedNativeScale > 0) ? observedNativeScale : 1.0
        let matchesCaptureLogical =
            abs(cr.width - expectedCaptureBounds.w) <= 2.0 &&
            abs(cr.height - expectedCaptureBounds.h) <= 2.0
        let expectedSurfacePtsW = Double(expectedSourceWidth) / safeScale
        let expectedSurfacePtsH = Double(expectedSourceHeight) / safeScale
        let matchesSurfacePoints =
            abs(cr.width - expectedSurfacePtsW) <= 2.0 &&
            abs(cr.height - expectedSurfacePtsH) <= 2.0
        return abs(cr.origin.x) <= 2.0 &&
            abs(cr.origin.y) <= 2.0 &&
            (matchesCaptureLogical || matchesSurfacePoints)
    }

    static func computeDisplayCaptureDimensions(
        boundsWidth: Double,
        boundsHeight: Double,
        nativeScaleFactor: Double,
        maxPixelWidth: Int
    ) -> DisplayCaptureDimensions {
        let safeW = max(1.0, boundsWidth)
        let safeH = max(1.0, boundsHeight)
        let safeScale = (nativeScaleFactor.isFinite && nativeScaleFactor > 0) ? nativeScaleFactor : 1.0
        let rawW = safeW * safeScale
        let rawH = safeH * safeScale
        let capW = max(2, maxPixelWidth)

        let downscale = rawW > Double(capW) ? (Double(capW) / rawW) : 1.0
        let scaledW = rawW * downscale
        let scaledH = rawH * downscale

        let widthPx = max(2, (Int(scaledW.rounded()) / 2) * 2)
        let heightPx = max(2, (Int(scaledH.rounded()) / 2) * 2)
        let effectiveScale = Double(widthPx) / safeW

        return DisplayCaptureDimensions(
            pixelWidth: widthPx,
            pixelHeight: heightPx,
            effectiveScaleFactor: effectiveScale
        )
    }

    static func evaluateDisplayGeometryTransition(
        initialBounds: RectBox,
        initialNativeScaleFactor: Double,
        liveDisplay: DisplayInfo?,
        frameContentRect: CGRect?,
        frameScaleFactor: Double?,
        pixelWidth: Int?,
        pixelHeight: Int?,
        expectedSourceWidth: Int,
        expectedSourceHeight: Int,
        captureRegion: DisplayCaptureRegion? = nil
    ) -> FrameGeometryCheckResult {
        let expectedCaptureBounds: RectBox
        do {
            expectedCaptureBounds = try resolveDisplayCaptureBounds(
                displayBounds: initialBounds,
                region: captureRegion
            )
        } catch {
            let fallbackScale = initialBounds.w > 0
                ? Double(expectedSourceWidth) / initialBounds.w
                : initialNativeScaleFactor
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: error.localizedDescription,
                epochChanged: false,
                newBounds: initialBounds,
                newScaleFactor: fallbackScale
            )
        }

        let captureScale = expectedCaptureBounds.w > 0
            ? Double(expectedSourceWidth) / expectedCaptureBounds.w
            : initialNativeScaleFactor

        guard let liveDisplay, liveDisplay.bounds.w > 0, liveDisplay.bounds.h > 0 else {
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: "Target display disconnected or became unavailable",
                epochChanged: false,
                newBounds: expectedCaptureBounds,
                newScaleFactor: captureScale
            )
        }

        if let pw = pixelWidth, let ph = pixelHeight,
           (pw != expectedSourceWidth || ph != expectedSourceHeight) {
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: "Captured display pixel dimensions (\(pw)x\(ph)) no longer match fixed canvas (\(expectedSourceWidth)x\(expectedSourceHeight))",
                epochChanged: false,
                newBounds: liveDisplay.bounds,
                newScaleFactor: captureScale
            )
        }

        if abs(liveDisplay.bounds.x - initialBounds.x) > 1.0 ||
           abs(liveDisplay.bounds.y - initialBounds.y) > 1.0 ||
           abs(liveDisplay.bounds.w - initialBounds.w) > 1.0 ||
           abs(liveDisplay.bounds.h - initialBounds.h) > 1.0 {
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: "Display bounds or resolution changed ((\(liveDisplay.bounds.x),\(liveDisplay.bounds.y)) \(liveDisplay.bounds.w)x\(liveDisplay.bounds.h) vs (\(initialBounds.x),\(initialBounds.y)) \(initialBounds.w)x\(initialBounds.h)); display mapping unresolved",
                epochChanged: false,
                newBounds: liveDisplay.bounds,
                newScaleFactor: captureScale
            )
        }

        let observedNativeScale = (frameScaleFactor != nil && frameScaleFactor! > 0)
            ? frameScaleFactor!
            : liveDisplay.scaleFactor
        if abs(observedNativeScale - initialNativeScaleFactor) > 0.01 ||
           abs(liveDisplay.scaleFactor - initialNativeScaleFactor) > 0.01 {
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: "Display native scaleFactor changed (\(observedNativeScale) vs \(initialNativeScaleFactor)); display mapping unresolved",
                epochChanged: false,
                newBounds: liveDisplay.bounds,
                newScaleFactor: captureScale
            )
        }

        if let cr = frameContentRect,
           !isDisplayContentRectValid(
               cr,
               expectedCaptureBounds: expectedCaptureBounds,
               expectedSourceWidth: expectedSourceWidth,
               expectedSourceHeight: expectedSourceHeight,
               observedNativeScale: observedNativeScale
           ) {
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: "Display frame contentRect no longer matches target capture bounds",
                epochChanged: false,
                newBounds: expectedCaptureBounds,
                newScaleFactor: captureScale
            )
        }

        return FrameGeometryCheckResult(
            isResolved: true,
            failureReason: nil,
            epochChanged: false,
            newBounds: expectedCaptureBounds,
            newScaleFactor: captureScale
        )
    }

    static func evaluateGeometryTransition(
        initialBounds: RectBox,
        initialScaleFactor: Double,
        currentBounds: RectBox,
        currentScaleFactor: Double,
        liveBounds: RectBox?,
        liveScaleFactor: Double?,
        frameContentRect: CGRect?,
        frameContentScale: Double?,
        pixelWidth: Int?,
        pixelHeight: Int?,
        expectedSourceWidth: Int,
        expectedSourceHeight: Int,
        auxiliaryBounds: () -> [RectBox] = { [] }
    ) -> FrameGeometryCheckResult {
        guard let liveBounds, liveBounds.w > 0, liveBounds.h > 0 else {
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: "Bound window disappeared or became off-screen",
                epochChanged: false,
                newBounds: currentBounds,
                newScaleFactor: currentScaleFactor
            )
        }

        if let pw = pixelWidth, let ph = pixelHeight,
           (pw != expectedSourceWidth || ph != expectedSourceHeight) {
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: "Captured pixel dimensions (\(pw)x\(ph)) no longer match fixed canvas (\(expectedSourceWidth)x\(expectedSourceHeight))",
                epochChanged: false,
                newBounds: liveBounds,
                newScaleFactor: liveScaleFactor ?? currentScaleFactor
            )
        }

        let effectiveScale = (liveScaleFactor != nil && liveScaleFactor! > 0)
            ? liveScaleFactor!
            : currentScaleFactor

        if abs(liveBounds.w - initialBounds.w) > 1.0 || abs(liveBounds.h - initialBounds.h) > 1.0 {
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: "Window size changed (\(liveBounds.w)x\(liveBounds.h) vs \(initialBounds.w)x\(initialBounds.h)); fixed M1 canvas mapping unresolved",
                epochChanged: true,
                newBounds: liveBounds,
                newScaleFactor: effectiveScale
            )
        }

        if abs(effectiveScale - initialScaleFactor) > 0.01 {
            return FrameGeometryCheckResult(
                isResolved: false,
                failureReason: "Display scaleFactor changed (\(effectiveScale) vs \(initialScaleFactor)); cross-display mapping unresolved",
                epochChanged: true,
                newBounds: liveBounds,
                newScaleFactor: effectiveScale
            )
        }

        var frameMappingFailure = frameContentScale.flatMap { cs in
            cs > 0 && abs(cs - 1.0) > 0.02
                ? "Frame contentScale (\(cs)) diverged from 1:1 canvas mapping" : nil
        }
        if let cr = frameContentRect, cr.width > 0, cr.height > 0 {
            let expectedW = Double(expectedSourceWidth)
            let expectedH = Double(expectedSourceHeight)
            if abs(cr.origin.x) > 2.0 ||
               abs(cr.origin.y) > 2.0 ||
               abs(cr.width * effectiveScale - expectedW) > 4.0 ||
               abs(cr.height * effectiveScale - expectedH) > 4.0 {
                frameMappingFailure = frameMappingFailure ?? "Frame contentRect no longer fills fixed canvas 1:1"
            }
        }

        var crop: CGRect?
        if let frameMappingFailure {
            guard let cr = frameContentRect, let cs = frameContentScale,
                  let resolved = resolveWindowCrop(
                      bounds: liveBounds, contentRect: cr, contentScale: cs, backingScale: effectiveScale,
                      canvas: CGRect(x: 0, y: 0, width: expectedSourceWidth, height: expectedSourceHeight),
                      auxiliaryBounds: auxiliaryBounds()
                  ) else {
                return FrameGeometryCheckResult(
                    isResolved: false,
                    failureReason: frameMappingFailure,
                    epochChanged: false,
                    newBounds: liveBounds,
                    newScaleFactor: effectiveScale
                )
            }
            crop = resolved
        }

        let translated =
            abs(liveBounds.x - currentBounds.x) > 0.5 ||
            abs(liveBounds.y - currentBounds.y) > 0.5

        return FrameGeometryCheckResult(
            isResolved: true,
            failureReason: nil,
            epochChanged: translated,
            newBounds: liveBounds,
            newScaleFactor: effectiveScale,
            sourceCropRectPx: crop
        )
    }

    private static func resolveWindowCrop(
        bounds: RectBox, contentRect: CGRect, contentScale: Double, backingScale: Double,
        canvas: CGRect, auxiliaryBounds: [RectBox]
    ) -> CGRect? {
        guard contentScale > 0, contentScale <= 1.02,
              contentRect.width > 0, contentRect.height > 0,
              abs(bounds.w * backingScale - canvas.width) <= 4,
              abs(bounds.h * backingScale - canvas.height) <= 4 else { return nil }

        let window = CGRect(x: bounds.x, y: bounds.y, width: bounds.w, height: bounds.h)
        let compositeSize = CGSize(width: contentRect.width / contentScale, height: contentRect.height / contentScale)
        let paddedCanvas = canvas.insetBy(dx: -1, dy: -1)
        var matchedCrop: CGRect?
        for bounds in auxiliaryBounds where bounds.w > 0 && bounds.h > 0 {
            let auxiliary = CGRect(x: bounds.x, y: bounds.y, width: bounds.w, height: bounds.h)
            guard window.insetBy(dx: -2.5, dy: -2.5).intersects(auxiliary) else { continue }
            let union = window.union(auxiliary)
            guard union != window,
                  abs(union.width - compositeSize.width) <= 2.5,
                  abs(union.height - compositeSize.height) <= 2.5 else { continue }

            // ScreenCaptureKit reports the fitted surface in points; convert the main-window offset to buffer pixels.
            let pointsToPixels = contentScale * backingScale
            let crop = CGRect(
                x: contentRect.minX * backingScale + (window.minX - union.minX) * pointsToPixels,
                y: contentRect.minY * backingScale + (window.minY - union.minY) * pointsToPixels,
                width: window.width * pointsToPixels,
                height: window.height * pointsToPixels
            )
            guard paddedCanvas.contains(crop) else { return nil }
            if let matchedCrop {
                guard abs(matchedCrop.minX - crop.minX) <= 1,
                      abs(matchedCrop.minY - crop.minY) <= 1 else { return nil }
            } else {
                matchedCrop = crop
            }
        }
        return matchedCrop
    }

    static func normalizeWindowFrame(
        _ source: CVPixelBuffer, crop: CGRect, width: Int, height: Int,
        pool: CVPixelBufferPool?, context: CIContext
    ) -> CVPixelBuffer? {
        let outputRect = CGRect(x: 0, y: 0, width: width, height: height)
        let image = CIImage(cvPixelBuffer: source)
        // Geometry is top-left based; Core Image uses the bottom-left and softens fractional crop edges.
        let ciCrop = CGRect(x: crop.minX, y: image.extent.height - crop.maxY, width: crop.width, height: crop.height)
        let inner = CGRect(x: ceil(ciCrop.minX), y: ceil(ciCrop.minY),
                           width: floor(ciCrop.maxX) - ceil(ciCrop.minX),
                           height: floor(ciCrop.maxY) - ceil(ciCrop.minY)).intersection(image.extent)
        guard inner.width >= 1, inner.height >= 1 else { return nil }
        let normalized = image.cropped(to: inner).clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -ciCrop.minX, y: -ciCrop.minY))
            .transformed(by: CGAffineTransform(scaleX: outputRect.width / crop.width, y: outputRect.height / crop.height))
            .cropped(to: outputRect)

        var buffer: CVPixelBuffer?
        let status: CVReturn
        if let pool {
            status = CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &buffer)
        } else {
            // The writer pool may not exist before its first session starts.
            let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
            status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &buffer)
        }
        guard status == kCVReturnSuccess, let buffer else { return nil }
        context.render(normalized, to: buffer, bounds: outputRect, colorSpace: CGColorSpaceCreateDeviceRGB())
        return buffer
    }

    func setOnFatal(_ handler: @escaping @Sendable (String, String) -> Void) {
        withStateLock {
            self.onFatalCallback = handler
        }
    }

    func start(
        audio options: CaptureAudioOptions = .init(),
        cameraDeviceID: String? = nil,
        cameraPreviewPublisher: CameraPreviewPublisher? = nil
    ) async throws -> RecordReadyMessage {
        guard CGPreflightScreenCaptureAccess() else {
            closeEventsHandleLoggingFailure(context: "permission_denied")
            throw CaptureEngineError.permissionDenied("Screen Recording permission is not granted")
        }
        let microphone: AVCaptureDevice? = if let id = options.microphoneID {
            try await CaptureMicrophones.authorize(id)
        } else {
            nil as AVCaptureDevice?
        }
        if let cameraDeviceID {
            let device = try await CaptureCameras.authorize(cameraDeviceID)
            let previewHandler: (@Sendable (CMSampleBuffer) -> Void)?
            if let publisher = cameraPreviewPublisher {
                previewHandler = { sampleBuffer in publisher.submit(sampleBuffer) }
            } else {
                previewHandler = nil
            }
            cameraRecorder = try CaptureCameraRecorder(
                device: device,
                outputURL: outDir.appendingPathComponent("media/camera.mov"),
                onPreviewSample: previewHandler,
                warning: { JSONOut.emitLine($0) }
            )
            // Warm the single camera session before SCStream starts so its first
            // buffered frame is available for a low-latency UI preview.
            cameraRecorder?.beginCapture()
        }

        let filter: SCContentFilter
        let resolvedScale: Double
        let nativeScaleForDisplay: Double
        let widthPx: Int
        let heightPx: Int
        let initialBounds: RectBox
        var displayPhysicalBounds: RectBox?
        var updatedWindowInfo: WindowInfo?

        switch captureMode {
        case .window:
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            guard let scWindow = content.windows.first(where: { $0.windowID == initialWindowInfo.windowId }) else {
                closeEventsHandleLoggingFailure(context: "window_not_found")
                throw CaptureEngineError.windowNotFound("Window \(initialWindowInfo.windowId) not found in SCShareableContent")
            }

            let windowFilter = SCContentFilter(desktopIndependentWindow: scWindow)
            let winScale = resolveInitialScaleFactor(
                filter: windowFilter,
                scWindow: scWindow,
                displays: content.displays
            )

            let contentSize: CGSize
            if windowFilter.contentRect.width > 1, windowFilter.contentRect.height > 1 {
                contentSize = windowFilter.contentRect.size
            } else {
                contentSize = scWindow.frame.size
            }

            let rawW = max(2, Int((contentSize.width * winScale).rounded()))
            let rawH = max(2, Int((contentSize.height * winScale).rounded()))
            widthPx = max(2, (rawW / 2) * 2)
            heightPx = max(2, (rawH / 2) * 2)
            resolvedScale = winScale
            nativeScaleForDisplay = winScale
            initialBounds = WindowInspector.findWindowSingle(windowId: initialWindowInfo.windowId)?.bounds
                ?? RectBox(
                    x: scWindow.frame.origin.x,
                    y: scWindow.frame.origin.y,
                    w: scWindow.frame.width,
                    h: scWindow.frame.height
                )
            filter = windowFilter

        case .display:
            guard let targetDisplay = initialDisplayInfo else {
                closeEventsHandleLoggingFailure(context: "display_not_found")
                throw CaptureEngineError.windowNotFound("Missing display metadata for display capture mode")
            }
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            guard let scDisplay = content.displays.first(where: { $0.displayID == targetDisplay.displayId }) else {
                closeEventsHandleLoggingFailure(context: "display_not_found")
                throw CaptureEngineError.windowNotFound("Display \(targetDisplay.displayId) not found in SCShareableContent")
            }

            let excludedApps = content.applications.filter { app in
                excludedBundleIdSet.contains(app.bundleIdentifier)
            }
            // For application exclusion, ScreenCaptureKit *inverts* the rule for each
            // exception window. Adding a window of an already excluded app would
            // show it. Keep ordinary Studio windows capturable when the user wants.
            var previewExceptions: [SCWindow] = []
            if let cameraPreviewPublisher,
               !excludedApps.contains(where: { $0.processID == getppid() }) {
                previewExceptions = content.windows.filter {
                    $0.owningApplication?.processID == getppid()
                        && $0.title == "Agent Screen Studio Camera Preview"
                }
                if previewExceptions.isEmpty {
                    // A missing window cannot be excluded. Keep recording both tracks
                    // but never display identifiable frames over this display capture.
                    cameraPreviewPublisher.disable()
                }
            }
            let displayFilter = SCContentFilter(
                display: scDisplay,
                excludingApplications: excludedApps,
                exceptingWindows: previewExceptions
            )
            let liveDisplay = WindowInspector.findDisplay(displayId: targetDisplay.displayId, includeScreenInfo: true) ?? targetDisplay
            let resolvedCaptureBounds: RectBox
            do {
                resolvedCaptureBounds = try Self.resolveDisplayCaptureBounds(
                    displayBounds: liveDisplay.bounds,
                    region: captureRegion
                )
            } catch {
                closeEventsHandleLoggingFailure(context: "invalid_region")
                throw error
            }
            let filterScale = Double(displayFilter.pointPixelScale)
            let nativeScale = filterScale > 0 ? filterScale : liveDisplay.scaleFactor
            let dims = Self.computeDisplayCaptureDimensions(
                boundsWidth: resolvedCaptureBounds.w,
                boundsHeight: resolvedCaptureBounds.h,
                nativeScaleFactor: nativeScale,
                maxPixelWidth: maxPixelWidth
            )
            widthPx = dims.pixelWidth
            heightPx = dims.pixelHeight
            resolvedScale = dims.effectiveScaleFactor
            nativeScaleForDisplay = nativeScale
            displayPhysicalBounds = liveDisplay.bounds
            initialBounds = resolvedCaptureBounds
            updatedWindowInfo = WindowInfo(
                windowId: initialWindowInfo.windowId,
                pid: initialWindowInfo.pid,
                appName: initialWindowInfo.appName,
                bundleId: initialWindowInfo.bundleId,
                title: initialWindowInfo.title,
                bounds: resolvedCaptureBounds,
                isOnScreen: initialWindowInfo.isOnScreen,
                layer: initialWindowInfo.layer
            )
            filter = displayFilter
        }

        withStateLock {
            self.initialScaleFactor = resolvedScale
            self.scaleFactor = resolvedScale
            self.initialDisplayNativeScale = nativeScaleForDisplay
            self.sourceWidth = widthPx
            self.sourceHeight = heightPx
            if let displayPhysicalBounds {
                self.initialDisplayBounds = displayPhysicalBounds
            }
            if let updatedWindowInfo {
                self.resolvedWindowInfo = updatedWindowInfo
            }
            self.initialBounds = initialBounds
            self.currentBounds = initialBounds
            self.currentEpoch = 1
        }

        let writer = try AVAssetWriter(outputURL: movieURL, fileType: .mov)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: widthPx,
            AVVideoHeightKey: heightPx,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: max(8_000_000, widthPx * heightPx * 6),
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ]
        ]

        let vInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        vInput.expectsMediaDataInRealTime = true
        let pbAttrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: widthPx,
            kCVPixelBufferHeightKey as String: heightPx
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: vInput,
            sourcePixelBufferAttributes: pbAttrs
        )

        guard writer.canAdd(vInput) else {
            closeEventsHandleLoggingFailure(context: "writer_canAdd")
            throw CaptureEngineError.captureFailed("Cannot add AVAssetWriterInput")
        }
        writer.add(vInput)
        try audio.setup(options, writer: writer, microphone: microphone)

        guard writer.startWriting(), writer.status == .writing else {
            closeEventsHandleLoggingFailure(context: "writer_startWriting")
            let errMsg = writer.error?.localizedDescription ?? "AVAssetWriter failed to start writing"
            throw CaptureEngineError.captureFailed(errMsg)
        }

        withStateLock {
            self.writer = writer
            self.videoInput = vInput
            self.adaptor = adaptor
        }

        let config = Self.makeStreamConfiguration(
            widthPx: widthPx,
            heightPx: heightPx,
            fps: fps,
            showsCursor: showsCursor,
            captureMode: captureMode,
            region: captureRegion
        )

        config.capturesAudio = options.system
        config.sampleRate = 48_000
        config.channelCount = 2
        config.captureMicrophone = microphone != nil
        config.microphoneCaptureDeviceID = microphone?.uniqueID
        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        withStateLock {
            self.stream = stream
        }

        do {
            try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: writeQueue)
            if options.system { try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: writeQueue) }
            if microphone != nil { try stream.addStreamOutput(self, type: .microphone, sampleHandlerQueue: writeQueue) }
            do {
                try await stream.startCapture()
            } catch let error as SCStreamError where error.code == .userDeclined {
                throw CaptureEngineError.permissionDenied(error.localizedDescription)
            }
            let timeoutTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                guard !Task.isCancelled else { return }
                self?.checkReadinessDeadline()
            }
            defer { timeoutTask.cancel() }
            let readyMsg: RecordReadyMessage = try await withCheckedThrowingContinuation { cont in
                enum StartResolution {
                    case ready(RecordReadyMessage)
                    case failed(Error)
                    case pending
                }
                let resolution: StartResolution = self.withStateLock {
                    if let ready = self.readyMessage {
                        return .ready(ready)
                    }
                    if let existingErr = self.fatalStreamError {
                        return .failed(existingErr)
                    }
                    self.startContinuation = cont
                    return .pending
                }
                switch resolution {
                case .ready(let ready):
                    cont.resume(returning: ready)
                case .failed(let err):
                    cont.resume(throwing: err)
                case .pending:
                    break
                }
            }
            if captureMode == .display {
                seedInitialDisplayFocusTarget()
                startWorkspaceActivationObserver()
            }
            startGeometryMonitorTimer()
            return readyMsg
        } catch {
            stopGeometryMonitorTimer()
            stopWorkspaceActivationObserver()
            try? await stream.stopCapture()
            cameraRecorder?.cancel()
            await finishOrCancelWriter(cancelOnly: true)
            closeEventsHandleLoggingFailure(context: "start_abort")
            throw error
        }
    }

    private func checkReadinessDeadline() {
        writeQueue.async {
            guard self.withStateLock({ self.readyMessage == nil && self.fatalStreamError == nil }) else { return }
            let pending = self.audio.pendingSources
            let waitingFor = !self.withStateLock({ self.sessionStarted })
                ? "first captured video frame"
                : "first audio samples from: \(pending.joined(separator: ", "))"
            self.failStartIfPending(CaptureEngineError.captureFailed("Timed out waiting for \(waitingFor) within 5s"))
        }
    }

    func startAudioMonitoring() {
        writeQueue.async { [self] in
            guard self.audio.isEnabled, self.audioTimer == nil,
                  !self.withStateLock({ self.isStopping }) else { return }
            let timer = DispatchSource.makeTimerSource(queue: self.writeQueue)
            timer.schedule(deadline: .now() + .milliseconds(250), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in
                guard let self, !self.withStateLock({ self.isStopping }) else { return }
                for warning in self.audio.check(at: MonotonicClock.nowNs()) { JSONOut.emitLine(warning) }
            }
            self.audioTimer = timer
            timer.resume()
        }
    }

    private func resolveReadyIfPossible() {
        guard audio.hasStarted else { return }
        let resolution = withStateLock { () -> (RecordReadyMessage, CheckedContinuation<RecordReadyMessage, Error>?)? in
            guard sessionStarted, readyMessage == nil, fatalStreamError == nil, !isStopping else { return nil }
            let ready = RecordReadyMessage(
                type: "ready", status: "recording", protocolVersion: 1, sessionId: outDir.lastPathComponent,
                windowId: initialWindowInfo.windowId, outDir: outDir.path, geometryEpoch: currentEpoch,
                scaleFactor: scaleFactor, captureMode: captureMode.rawValue,
                displayId: captureMode == .display ? initialDisplayInfo?.displayId : nil
            )
            readyMessage = ready
            let continuation = startContinuation
            startContinuation = nil
            return (ready, continuation)
        }
        if let (ready, continuation) = resolution { continuation?.resume(returning: ready) }
    }

    private func seedInitialDisplayFocusTarget() {
        let initialSelection = WindowInspector.frontmostDisplayFocusTarget(
            displayBounds: initialBounds,
            excludedBundleIds: excludedBundleIdSet
        )
        withStateLock {
            if case .selected(let target) = initialSelection {
                self.appSwitchTracker.seedInitialPid(target.pid)
            } else {
                self.appSwitchTracker.seedInitialPid(nil)
            }
        }
    }

    private func startWorkspaceActivationObserver() {
        let observer = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            self.monitorQueue.async {
                self.pollDisplayAppSwitchIfActive()
            }
        }
        withStateLock {
            if let existing = self.workspaceActivationObserver {
                NSWorkspace.shared.notificationCenter.removeObserver(existing)
            }
            self.workspaceActivationObserver = observer
        }
    }

    private func stopWorkspaceActivationObserver() {
        let observer = withStateLock { () -> NSObjectProtocol? in
            let existing = self.workspaceActivationObserver
            self.workspaceActivationObserver = nil
            return existing
        }
        if let observer {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        }
    }

    private func pollDisplayAppSwitchIfActive() {
        let active = withStateLock {
            self.captureMode == .display &&
            self.sessionStarted &&
            !self.isStopping &&
            self.mappingUnresolvedReason == nil &&
            self.eventWriteFailureReason == nil &&
            self.fatalStreamError == nil
        }
        guard active else { return }
        let selection = WindowInspector.frontmostDisplayFocusTarget(
            displayBounds: initialBounds,
            excludedBundleIds: excludedBundleIdSet
        )
        _ = evaluateDisplayAutoAppSwitch(selection: selection)
    }

    @discardableResult
    func evaluateDisplayAutoAppSwitch(
        selection: FrontmostWindowSelection,
        nowNs: UInt64 = MonotonicClock.nowNs()
    ) -> FocusEvent? {
        let decision: (target: ResolvedDisplayFocusTarget, switchSeq: Int)? = withStateLock {
            guard self.captureMode == .display,
                  self.sessionStarted,
                  !self.isStopping,
                  self.mappingUnresolvedReason == nil,
                  self.eventWriteFailureReason == nil,
                  self.fatalStreamError == nil else {
                return nil
            }
            guard let target = self.appSwitchTracker.evaluate(selection: selection, nowNs: nowNs) else {
                return nil
            }
            self.autoAppSwitchSeq += 1
            return (target, self.autoAppSwitchSeq)
        }
        guard let decision else { return nil }
        let trimmedName = decision.target.appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayApp = trimmedName.isEmpty
            ? (decision.target.bundleId ?? "PID \(decision.target.pid)")
            : trimmedName
        return try? appendEvent(
            actionId: "app_switch_\(decision.switchSeq)",
            phase: .mark,
            expectedGeometryEpoch: nil,
            bbox: decision.target.normalizedBounds,
            cursor: nil,
            click: nil,
            semanticLabel: "应用切换: \(displayApp)",
            spaceOverride: "display_norm",
            appBundleId: decision.target.bundleId,
            appPid: decision.target.pid,
            windowId: decision.target.windowId,
            origin: .autoAppSwitch
        ).event
    }

    private func startGeometryMonitorTimer() {
        let timer = DispatchSource.makeTimerSource(queue: monitorQueue)
        timer.schedule(deadline: .now() + .milliseconds(150), repeating: .milliseconds(150))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let active = self.withStateLock {
                self.sessionStarted &&
                !self.isStopping &&
                self.mappingUnresolvedReason == nil &&
                self.eventWriteFailureReason == nil &&
                self.fatalStreamError == nil
            }
            guard active else { return }
            switch self.captureMode {
            case .window:
                let liveWin = WindowInspector.findWindowSingle(windowId: self.initialWindowInfo.windowId)
                _ = try? self.observeLiveGeometry(liveWin, notifyOnUnresolved: true)
            case .display:
                guard let displayId = self.initialDisplayInfo?.displayId else { return }
                let liveDisplay = WindowInspector.findDisplay(displayId: displayId, includeScreenInfo: false)
                if (try? self.observeLiveDisplayGeometry(liveDisplay, notifyOnUnresolved: true)) != nil {
                    self.pollDisplayAppSwitchIfActive()
                }
            }
        }
        withStateLock {
            self.geometryTimer?.cancel()
            self.geometryTimer = timer
        }
        timer.resume()
    }

    private func stopGeometryMonitorTimer() {
        let timer = withStateLock { () -> DispatchSourceTimer? in
            let t = self.geometryTimer
            self.geometryTimer = nil
            return t
        }
        timer?.cancel()
    }

    private func resolveInitialScaleFactor(
        filter: SCContentFilter,
        scWindow: SCWindow,
        displays: [SCDisplay]
    ) -> Double {
        let filterScale = Double(filter.pointPixelScale)
        if filterScale > 0 {
            return filterScale
        }

        var bestDisplay: SCDisplay?
        var bestArea = 0.0
        for display in displays {
            let inter = display.frame.intersection(scWindow.frame)
            if !inter.isNull, !inter.isEmpty {
                let area = Double(inter.width * inter.height)
                if area > bestArea {
                    bestArea = area
                    bestDisplay = display
                }
            }
        }

        if let display = bestDisplay {
            if let mode = CGDisplayCopyDisplayMode(display.displayID), mode.width > 0 {
                let modeScale = Double(mode.pixelWidth) / Double(mode.width)
                if modeScale > 0 {
                    return modeScale
                }
            }
            for screen in NSScreen.screens {
                if let num = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID,
                   num == display.displayID,
                   screen.backingScaleFactor > 0 {
                    return Double(screen.backingScaleFactor)
                }
            }
        }

        return 1.0
    }

    private func failStartIfPending(_ error: Error) {
        let cont: CheckedContinuation<RecordReadyMessage, Error>? = withStateLock {
            if self.fatalStreamError == nil {
                self.fatalStreamError = error
            }
            let pending = self.startContinuation
            self.startContinuation = nil
            return pending
        }
        cont?.resume(throwing: error)
    }

    func seedSessionForSelfTest(
        anchorNs: UInt64,
        firstPTS: CMTime,
        sourceWidth: Int,
        sourceHeight: Int,
        scaleFactor: Double,
        nativeDisplayScaleFactor: Double? = nil
    ) {
        withStateLock {
            self.sessionStarted = true
            self.anchorHostTimeNs = anchorNs
            self.firstPTS = firstPTS
            self.lastPTS = firstPTS
            self.frameCount = 1
            self.sourceWidth = sourceWidth
            self.sourceHeight = sourceHeight
            self.initialScaleFactor = scaleFactor
            self.scaleFactor = scaleFactor
            self.initialDisplayNativeScale = nativeDisplayScaleFactor ?? scaleFactor
            self.currentEpoch = 1
            self.currentBounds = self.initialBounds
            self.geometryObservationSeq = 0
            self.pendingGeometryTransition = nil
            self.autoAppSwitchSeq = 0
            self.appSwitchTracker = AutoAppSwitchTracker()
            self.mappingUnresolvedReason = nil
            self.eventLogCorruptedReason = nil
            self.eventWriteFailureReason = nil
            self.fatalStreamError = nil
            self.fatalEmitted = false
            self.activeActionDepth = 0
            self.deferredFatal = nil
            self.geometryEpochs = [
                GeometryEpochInfo(
                    geometryEpoch: 1,
                    startPtsUs: 0,
                    bounds: self.initialBounds,
                    scaleFactor: scaleFactor
                )
            ]
        }
    }

    func currentGeometryStateForSelfTest() -> (epoch: Int, bounds: RectBox, observationSeq: UInt64, pending: PendingGeometryTransition?, epochs: [GeometryEpochInfo]) {
        return withStateLock {
            (self.currentEpoch, self.currentBounds, self.geometryObservationSeq, self.pendingGeometryTransition, self.geometryEpochs)
        }
    }

    func currentEventHealthForSelfTest() -> (eventSeq: Int, writeFailureReason: String?, logCorruptedReason: String?, eventsClosed: Bool, fatalEmitted: Bool) {
        return withStateLock {
            (self.eventSeq, self.eventWriteFailureReason, self.eventLogCorruptedReason, self.eventsClosed, self.fatalEmitted)
        }
    }

    func currentActionCoordinationForSelfTest() -> (activeActionDepth: Int, deferredFatalCode: String?, fatalEmitted: Bool) {
        return withStateLock {
            (self.activeActionDepth, self.deferredFatal?.code, self.fatalEmitted)
        }
    }

    func setStreamStopOverrideForSelfTest(_ handler: (@Sendable () async throws -> Void)?) {
        withStateLock {
            self.stopStreamOverrideForSelfTest = handler
        }
    }

    func useCameraRecorderForSelfTest(_ recorder: CaptureCameraRecorder) {
        cameraRecorder = recorder
    }

    func setStopWriterReadyOverrideForSelfTest(_ handler: (@Sendable () -> Bool)?) {
        withStateLock {
            self.stopWriterReadyOverrideForSelfTest = handler
        }
    }

    func seedStaticVideoWriterForSelfTest(
        width: Int,
        height: Int,
        firstPTS: CMTime,
        audioSample: CMSampleBuffer? = nil
    ) throws {
        let writer = try AVAssetWriter(outputURL: movieURL, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 1_000_000]
        ])
        input.expectsMediaDataInRealTime = true
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
        )
        guard writer.canAdd(input) else { throw CaptureEngineError.captureFailed("Self-test cannot add video writer input") }
        writer.add(input)
        if audioSample != nil {
            try audio.setup(.init(system: true), writer: writer, microphone: nil)
        }
        guard writer.startWriting(), writer.status == .writing else {
            throw writer.error ?? CaptureEngineError.captureFailed("Self-test video writer failed to start")
        }
        writer.startSession(atSourceTime: firstPTS)
        var pixelBuffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey as String: [:]] as CFDictionary,
            &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer,
              adaptor.append(pixelBuffer, withPresentationTime: firstPTS),
              writer.status == .writing else {
            writer.cancelWriting()
            throw writer.error ?? CaptureEngineError.captureFailed("Self-test could not append its static frame")
        }
        if let audioSample {
            _ = audio.append(audioSample, type: .audio, from: firstPTS, now: MonotonicClock.nowNs())
            guard audio.latestSampleEnd.isNumeric else {
                writer.cancelWriting()
                throw CaptureEngineError.captureFailed("Self-test could not append its synthetic system audio sample")
            }
        }
        withStateLock {
            self.writer = writer
            self.videoInput = input
            self.adaptor = adaptor
            self.lastPTS = firstPTS
            self.lastCommittedVideoBuffer = pixelBuffer
        }
    }

    func beginFrameGeometrySnapshot() -> FrameGeometrySnapshot {
        return withStateLock {
            FrameGeometrySnapshot(
                observationSeq: self.geometryObservationSeq,
                initialBounds: self.initialBounds,
                initialScaleFactor: self.initialScaleFactor,
                currentBounds: self.currentBounds,
                currentScaleFactor: self.scaleFactor,
                firstPTS: self.firstPTS,
                sourceWidth: self.sourceWidth,
                sourceHeight: self.sourceHeight
            )
        }
    }

    private static func boundsApproximatelyEqual(_ a: RectBox, _ b: RectBox) -> Bool {
        return abs(a.x - b.x) <= 0.5 &&
            abs(a.y - b.y) <= 0.5 &&
            abs(a.w - b.w) <= 0.5 &&
            abs(a.h - b.h) <= 0.5
    }

    @discardableResult
    func observeLiveDisplayGeometry(
        _ liveDisplay: DisplayInfo?,
        notifyOnUnresolved: Bool = false
    ) throws -> (epoch: Int, bounds: RectBox, scaleFactor: Double) {
        var unresolvedToNotify: String?
        let result: (epoch: Int, bounds: RectBox, scaleFactor: Double)
        do {
            result = try withStateLock {
                if let corruptReason = self.eventLogCorruptedReason {
                    throw CaptureEngineError.eventLogCorrupted(corruptReason)
                }
                if let writeErrReason = self.eventWriteFailureReason {
                    throw CaptureEngineError.eventWriteFailed(writeErrReason)
                }
                if let existingReason = self.mappingUnresolvedReason {
                    throw CaptureEngineError.geometryMappingUnresolved(existingReason)
                }
                if let fatalErr = self.fatalStreamError {
                    throw fatalErr
                }

                let check = Self.evaluateDisplayGeometryTransition(
                    initialBounds: self.initialDisplayBounds ?? self.initialBounds,
                    initialNativeScaleFactor: self.initialDisplayNativeScale,
                    liveDisplay: liveDisplay,
                    frameContentRect: nil,
                    frameScaleFactor: nil,
                    pixelWidth: nil,
                    pixelHeight: nil,
                    expectedSourceWidth: self.sourceWidth,
                    expectedSourceHeight: self.sourceHeight,
                    captureRegion: self.captureRegion
                )

                if !check.isResolved {
                    let reason = check.failureReason ?? "Display geometry mapping unresolved"
                    self.mappingUnresolvedReason = reason
                    self.pendingGeometryTransition = nil
                    self.geometryObservationSeq &+= 1
                    let err = CaptureEngineError.geometryMappingUnresolved(reason)
                    if self.fatalStreamError == nil {
                        self.fatalStreamError = err
                    }
                    if notifyOnUnresolved {
                        unresolvedToNotify = reason
                    }
                    throw err
                }

                return (self.currentEpoch, self.currentBounds, self.scaleFactor)
            }
        } catch {
            if let reason = unresolvedToNotify {
                notifyFatal(code: "GEOMETRY_MAPPING_UNRESOLVED", message: reason)
            }
            throw error
        }

        return result
    }

    /// Observes live window geometry without prematurely committing an epoch before a video frame is appended.
    /// Window translations transition into `pendingGeometryTransition` (blocking inputs/events with GEOMETRY_PENDING_FRAME)
    /// until `commitAppendedFrameGeometry` confirms the next written frame with matching `observationSeq`.
    @discardableResult
    func observeLiveGeometry(
        _ liveWindow: WindowInfo?,
        notifyOnUnresolved: Bool = false,
        observedAtContinuousNs: UInt64 = MonotonicClock.nowNs()
    ) throws -> (epoch: Int, bounds: RectBox, scaleFactor: Double) {
        var unresolvedToNotify: String?
        let result: (epoch: Int, bounds: RectBox, scaleFactor: Double)
        do {
            result = try withStateLock {
                if let corruptReason = self.eventLogCorruptedReason {
                    throw CaptureEngineError.eventLogCorrupted(corruptReason)
                }
                if let writeErrReason = self.eventWriteFailureReason {
                    throw CaptureEngineError.eventWriteFailed(writeErrReason)
                }
                if let existingReason = self.mappingUnresolvedReason {
                    throw CaptureEngineError.geometryMappingUnresolved(existingReason)
                }
                if let fatalErr = self.fatalStreamError {
                    throw fatalErr
                }

                let check = Self.evaluateGeometryTransition(
                    initialBounds: self.initialBounds,
                    initialScaleFactor: self.initialScaleFactor,
                    currentBounds: self.currentBounds,
                    currentScaleFactor: self.scaleFactor,
                    liveBounds: liveWindow?.bounds,
                    liveScaleFactor: nil,
                    frameContentRect: nil,
                    frameContentScale: nil,
                    pixelWidth: nil,
                    pixelHeight: nil,
                    expectedSourceWidth: self.sourceWidth,
                    expectedSourceHeight: self.sourceHeight
                )

                if !check.isResolved {
                    let reason = check.failureReason ?? "Geometry mapping unresolved"
                    self.mappingUnresolvedReason = reason
                    self.pendingGeometryTransition = nil
                    self.geometryObservationSeq &+= 1
                    let err = CaptureEngineError.geometryMappingUnresolved(reason)
                    if self.fatalStreamError == nil {
                        self.fatalStreamError = err
                    }
                    if notifyOnUnresolved {
                        unresolvedToNotify = reason
                    }
                    throw err
                }

                if self.sessionStarted && check.epochChanged {
                    if self.pendingGeometryTransition == nil ||
                       !Self.boundsApproximatelyEqual(self.pendingGeometryTransition!.observedBounds, check.newBounds) {
                        self.geometryObservationSeq &+= 1
                        self.pendingGeometryTransition = PendingGeometryTransition(
                            observationSeq: self.geometryObservationSeq,
                            observedBounds: check.newBounds,
                            observedAtContinuousNs: observedAtContinuousNs
                        )
                    }
                    throw CaptureEngineError.geometryPendingFrame(
                        "Window moved; waiting for next captured video frame before committing new geometryEpoch"
                    )
                }

                if self.sessionStarted, let existingPending = self.pendingGeometryTransition {
                    if !Self.boundsApproximatelyEqual(existingPending.observedBounds, check.newBounds) {
                        self.geometryObservationSeq &+= 1
                        self.pendingGeometryTransition = PendingGeometryTransition(
                            observationSeq: self.geometryObservationSeq,
                            observedBounds: check.newBounds,
                            observedAtContinuousNs: observedAtContinuousNs
                        )
                    }
                    throw CaptureEngineError.geometryPendingFrame(
                        "Geometry transition is pending confirmation on the next captured video frame"
                    )
                }

                return (self.currentEpoch, self.currentBounds, self.scaleFactor)
            }
        } catch {
            if let reason = unresolvedToNotify {
                notifyFatal(code: "GEOMETRY_MAPPING_UNRESOLVED", message: reason)
            }
            throw error
        }

        return result
    }

    /// Commits a confirmed frame and clears/advances `pendingGeometryTransition` ONLY if:
    /// - When a pending transition already exists:
    ///   (a) `geometryObservationSeq == expectedObservationSeq`,
    ///   (b) `frameSampleContinuousNs >= pending.observedAtContinuousNs`, and
    ///   (c) `boundsApproximatelyEqual(check.newBounds, pending.observedBounds)`.
    /// - When `pending == nil` and `check.epochChanged == true` (frame callback discovered the move before monitor timer):
    ///   NEVER confirm with this frame (which may have been sampled before the move); instead register
    ///   `pendingGeometryTransition` with `observedAtContinuousNs` and wait for a post-observation frame.
    @discardableResult
    func commitAppendedFrameGeometry(
        pts: CMTime,
        framePtsUs: Int64,
        check: FrameGeometryCheckResult,
        expectedObservationSeq: UInt64,
        observedAtContinuousNs: UInt64 = MonotonicClock.nowNs()
    ) -> Bool {
        return withStateLock {
            guard !self.isStopping,
                  self.mappingUnresolvedReason == nil,
                  self.eventWriteFailureReason == nil,
                  check.isResolved else {
                return false
            }
            self.lastPTS = pts
            self.frameCount += 1

            // (a) CAS guard: preserve newer pending transition if observationSeq advanced
            guard self.geometryObservationSeq == expectedObservationSeq else {
                return false
            }

            let effectiveAnchorNs = self.anchorHostTimeNs > 0 ? self.anchorHostTimeNs : MonotonicClock.nowNs()
            let safePtsUs = framePtsUs > 0 ? UInt64(framePtsUs) : 0
            let (ptsNs, mulOverflow) = safePtsUs.multipliedReportingOverflow(by: 1000)
            let frameSampleContinuousNs = mulOverflow ? UInt64.max : effectiveAnchorNs &+ ptsNs

            if let pending = self.pendingGeometryTransition {
                // (b) Reject frames sampled prior to when the pending move was observed
                guard frameSampleContinuousNs >= pending.observedAtContinuousNs else {
                    return false
                }
                // (c) Require the frame's verified geometry to match the pending target bounds;
                // if window moved yet again before confirming, update pending instead of committing.
                guard Self.boundsApproximatelyEqual(check.newBounds, pending.observedBounds) else {
                    self.geometryObservationSeq &+= 1
                    self.pendingGeometryTransition = PendingGeometryTransition(
                        observationSeq: self.geometryObservationSeq,
                        observedBounds: check.newBounds,
                        observedAtContinuousNs: observedAtContinuousNs
                    )
                    return false
                }

                self.pendingGeometryTransition = nil
                self.geometryObservationSeq &+= 1
                if check.epochChanged {
                    self.currentEpoch += 1
                    self.currentBounds = check.newBounds
                    self.scaleFactor = check.newScaleFactor
                    self.geometryEpochs.append(GeometryEpochInfo(
                        geometryEpoch: self.currentEpoch,
                        startPtsUs: framePtsUs,
                        bounds: self.currentBounds,
                        scaleFactor: self.scaleFactor
                    ))
                }
                return true
            }

            if check.epochChanged {
                // Frame callback discovered a translation before the monitor timer did:
                // register as pending first so only a frame sampled >= observedAtContinuousNs can confirm it.
                self.geometryObservationSeq &+= 1
                self.pendingGeometryTransition = PendingGeometryTransition(
                    observationSeq: self.geometryObservationSeq,
                    observedBounds: check.newBounds,
                    observedAtContinuousNs: observedAtContinuousNs
                )
                return false
            }

            return true
        }
    }

    private func mapEventWriteError(_ error: Error) -> CaptureEngineError {
        if let capErr = error as? CaptureEngineError {
            switch capErr {
            case .eventWriteFailed, .eventLogCorrupted:
                return capErr
            default:
                break
            }
        }
        return CaptureEngineError.eventWriteFailed(error.localizedDescription)
    }

    private func recordEventWriteFailureLocked(_ error: CaptureEngineError) {
        let msg = error.localizedDescription
        if case .eventLogCorrupted = error {
            if self.eventLogCorruptedReason == nil {
                self.eventLogCorruptedReason = msg
            }
            if self.eventWriteFailureReason == nil {
                self.eventWriteFailureReason = msg
            }
            if self.fatalStreamError == nil {
                self.fatalStreamError = CaptureEngineError.eventLogCorrupted(msg)
            } else if let existing = self.fatalStreamError as? CaptureEngineError,
                      case .eventWriteFailed = existing {
                self.fatalStreamError = CaptureEngineError.eventLogCorrupted(msg)
            }
        } else {
            if self.eventWriteFailureReason == nil {
                self.eventWriteFailureReason = msg
            }
            if self.fatalStreamError == nil {
                self.fatalStreamError = CaptureEngineError.eventWriteFailed(self.eventWriteFailureReason ?? msg)
            }
        }
    }

    func recordEventWriteFailure(_ error: Error) {
        let mapped = mapEventWriteError(error)
        withStateLock {
            recordEventWriteFailureLocked(mapped)
        }
    }

    func isStoppingOrClosed() -> Bool {
        return withStateLock {
            self.isStopping || self.eventsClosed
        }
    }

    private static func captureError(forCode code: String, message: String) -> CaptureEngineError {
        switch code {
        case "GEOMETRY_MAPPING_UNRESOLVED":
            return .geometryMappingUnresolved(message)
        case "EVENT_LOG_CORRUPTED":
            return .eventLogCorrupted(message)
        case "EVENT_WRITE_FAILED":
            return .eventWriteFailed(message)
        default:
            return .captureFailed(message)
        }
    }

    private func activeActionPreflightErrorLocked(allowPending: Bool = true) -> CaptureEngineError? {
        if self.isStopping || self.eventsClosed {
            return .invalidState("Recording is stopping or already stopped")
        }
        if let corruptReason = self.eventLogCorruptedReason {
            return .eventLogCorrupted(corruptReason)
        }
        if let writeErrReason = self.eventWriteFailureReason {
            return .eventWriteFailed(writeErrReason)
        }
        if let reason = self.mappingUnresolvedReason {
            return .geometryMappingUnresolved(reason)
        }
        if let fatalErr = self.fatalStreamError {
            return (fatalErr as? CaptureEngineError) ?? .captureFailed(fatalErr.localizedDescription)
        }
        if let pending = self.deferredFatal {
            return Self.captureError(forCode: pending.code, message: pending.message)
        }
        if self.fatalEmitted {
            return .invalidState("Recording has already terminated with a fatal error")
        }
        if !allowPending && self.pendingGeometryTransition != nil {
            return .geometryPendingFrame("Geometry transition is pending confirmation on the next captured video frame")
        }
        return nil
    }

    private func nextPendingFatalLocked() -> (code: String, message: String)? {
        if let reason = self.mappingUnresolvedReason {
            return ("GEOMETRY_MAPPING_UNRESOLVED", reason)
        }
        if let corruptReason = self.eventLogCorruptedReason {
            return ("EVENT_LOG_CORRUPTED", corruptReason)
        }
        if let writeReason = self.eventWriteFailureReason {
            return ("EVENT_WRITE_FAILED", writeReason)
        }
        if let deferred = self.deferredFatal {
            return deferred
        }
        if let fatalErr = self.fatalStreamError {
            let code = (fatalErr as? CaptureEngineError)?.errorCode ?? "CAPTURE_FAILED"
            return (code, fatalErr.localizedDescription)
        }
        return nil
    }

    func claimFatalEmission() -> Bool {
        return withStateLock {
            guard !self.fatalEmitted else { return false }
            self.fatalEmitted = true
            self.deferredFatal = nil
            return true
        }
    }

    /// Marks the start of an in-flight `act` execution so asynchronous fatal events defer
    /// callback/exit until after the active `result` (with accurate `actionEffect`) is emitted.
    func beginActiveAction() throws {
        try withStateLock {
            if let err = self.activeActionPreflightErrorLocked() {
                throw err
            }
            self.activeActionDepth += 1
        }
    }

    /// Checks lock-protected session/fatal health for an already-entered active action.
    func activeActionAbortError() -> CaptureEngineError? {
        return withStateLock {
            self.activeActionPreflightErrorLocked()
        }
    }

    /// Atomically verifies engine health, absence of pending geometry transitions, and optional expected epoch
    /// under `stateLock`, then invokes `body` while holding the lock so async fatals or geometry changes
    /// cannot interleave between pre-dispatch checks and actual input event posting.
    func performProtectedActionStep<T>(
        expectedEpoch: Int? = nil,
        _ body: () -> T
    ) -> Result<T, CaptureEngineError> {
        return withStateLock {
            if let err = self.activeActionPreflightErrorLocked(allowPending: false) {
                return .failure(err)
            }
            if let expected = expectedEpoch, self.currentEpoch != expected {
                return .failure(.staleGeometry("Expected geometryEpoch \(expected), current is \(self.currentEpoch)"))
            }
            return .success(body())
        }
    }

    /// Completes an in-flight `act` and flushes any deferred fatal once the action depth hits zero.
    func endActiveAction() {
        let pendingToEmit: (code: String, message: String, handler: @Sendable (String, String) -> Void)? = withStateLock {
            if self.activeActionDepth > 0 {
                self.activeActionDepth -= 1
            }
            guard self.activeActionDepth == 0 else { return nil }
            guard self.sessionStarted, !self.isStopping, !self.fatalEmitted,
                  let cb = self.onFatalCallback,
                  let pending = self.nextPendingFatalLocked() else {
                return nil
            }
            self.deferredFatal = nil
            self.fatalEmitted = true
            return (pending.code, pending.message, cb)
        }
        if let pendingToEmit {
            dispatchFatalEffect(code: pendingToEmit.code, message: pendingToEmit.message, handler: pendingToEmit.handler)
        }
    }

    func triggerFatalIfNeeded() {
        let pendingFatal: (code: String, message: String)? = withStateLock {
            guard !self.fatalEmitted, self.activeActionDepth == 0 else { return nil }
            return self.nextPendingFatalLocked()
        }
        if let pendingFatal {
            notifyFatal(code: pendingFatal.code, message: pendingFatal.message)
        }
    }

    func appendEvent(
        actionId: String?,
        phase: FocusPhase,
        expectedGeometryEpoch: Int?,
        bbox: RectBox?,
        cursor: Point2D?,
        click: Bool?,
        semanticLabel: String?,
        spaceOverride: String? = nil,
        appBundleId: String? = nil,
        appPid: Int32? = nil,
        windowId: UInt32? = nil,
        origin: FocusOrigin? = nil
    ) throws -> (epoch: Int, event: FocusEvent) {
        return try withStateLock {
            if isStopping {
                throw CaptureEngineError.invalidState("Recording is stopping or already stopped")
            }
            if let corruptReason = eventLogCorruptedReason {
                throw CaptureEngineError.eventLogCorrupted(corruptReason)
            }
            if let writeErrReason = eventWriteFailureReason {
                throw CaptureEngineError.eventWriteFailed(writeErrReason)
            }
            if let reason = mappingUnresolvedReason {
                throw CaptureEngineError.geometryMappingUnresolved(reason)
            }
            if let fatalErr = fatalStreamError {
                throw fatalErr
            }
            if eventsClosed {
                throw CaptureEngineError.invalidState("Recording is stopping or already stopped")
            }
            if pendingGeometryTransition != nil {
                throw CaptureEngineError.geometryPendingFrame(
                    "Geometry transition is pending confirmation on the next captured video frame"
                )
            }
            if let expected = expectedGeometryEpoch, expected != currentEpoch {
                throw CaptureEngineError.staleGeometry("Expected geometryEpoch \(expected), current is \(currentEpoch)")
            }
            if let bboxErr = validateEventBbox(phase: phase, bbox: bbox) {
                throw CaptureEngineError.invalidArgument(bboxErr)
            }

            let nextSeq = eventSeq + 1
            let nowNs = MonotonicClock.nowNs()
            let anchor = anchorHostTimeNs == 0 ? nowNs : anchorHostTimeNs
            let ptsUs = MonotonicClock.ptsUs(eventContinuousNs: nowNs, anchorContinuousNs: anchor)
            let resolvedSpace = spaceOverride ?? (captureMode == .display ? "display_norm" : "window_norm")

            let ev = FocusEvent(
                seq: nextSeq,
                actionId: (actionId?.isEmpty == false) ? actionId! : "ev_\(nextSeq)",
                phase: phase,
                hostTimeNs: nowNs,
                hostTimeNsStr: String(nowNs),
                ptsUs: ptsUs,
                geometryEpoch: currentEpoch,
                space: resolvedSpace,
                bbox: bbox,
                cursor: cursor,
                click: click,
                semanticLabel: semanticLabel,
                appBundleId: appBundleId,
                appPid: appPid,
                windowId: windowId,
                origin: origin
            )

            guard let line = JSONOut.encodeLine(ev), let data = (line + "\n").data(using: .utf8) else {
                let err = CaptureEngineError.eventWriteFailed("Failed to encode FocusEvent")
                recordEventWriteFailureLocked(err)
                throw err
            }
            do {
                try eventSink.writeLineData(data)
            } catch {
                let mapped = mapEventWriteError(error)
                recordEventWriteFailureLocked(mapped)
                throw mapped
            }
            eventSeq = nextSeq
            return (currentEpoch, ev)
        }
    }

    private func closeEventsHandleIfNeeded() throws {
        let shouldClose: Bool = withStateLock {
            if eventsClosed {
                return false
            }
            eventsClosed = true
            return true
        }
        guard shouldClose else { return }

        var syncOrCloseErr: Error?
        do {
            try eventSink.synchronize()
        } catch {
            syncOrCloseErr = error
        }
        do {
            try eventSink.close()
        } catch {
            if syncOrCloseErr == nil {
                syncOrCloseErr = error
            }
        }
        if let err = syncOrCloseErr {
            let mapped = mapEventWriteError(err)
            withStateLock {
                recordEventWriteFailureLocked(mapped)
            }
            throw mapped
        }
    }

    private func closeEventsHandleLoggingFailure(context: String) {
        do {
            try closeEventsHandleIfNeeded()
        } catch {
            JSONOut.logStderr("[ScreenCaptureEngine] events close failed (\(context)): \(error.localizedDescription)")
        }
    }

    private func finishOrCancelWriter(cancelOnly: Bool, stopPTS: CMTime = .invalid) async {
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            writeQueue.async {
                self.audioTimer?.cancel()
                self.audioTimer = nil
                let writerSnapshot = self.withStateLock { (self.writer, self.videoInput, self.sessionStarted, self.frameCount) }
                guard let writer = writerSnapshot.0 else {
                    cont.resume()
                    return
                }
                guard !cancelOnly, writerSnapshot.2, writerSnapshot.3 > 0, writer.status == .writing,
                      let videoInput = writerSnapshot.1 else {
                    self.lastCommittedVideoBuffer = nil
                    if writer.status == .writing {
                        writer.cancelWriting()
                    }
                    cont.resume()
                    return
                }

                let lastVideo = self.withStateLock { self.lastPTS }
                let frameLength = CMTime(value: 1, timescale: CMTimeScale(self.fps))
                let minimumVideoEnd = lastVideo + frameLength
                var requestedVideoEnd = minimumVideoEnd
                // Always close the video timeline at stop, even if audio is disabled.
                // ScreenCaptureKit may deliver only one frame for a static screen.
                if stopPTS.isNumeric { requestedVideoEnd = max(requestedVideoEnd, stopPTS) }
                let audioEnd = self.audio.latestSampleEnd
                if audioEnd.isNumeric { requestedVideoEnd = max(requestedVideoEnd, audioEnd) }
                let heldFramePTS = requestedVideoEnd - frameLength
                let needsHeldFrame = heldFramePTS > lastVideo
                let buffer = self.lastCommittedVideoBuffer
                let adaptor = self.withStateLock { self.adaptor }
                let readinessOverride = self.withStateLock { self.stopWriterReadyOverrideForSelfTest }

                let finish = { (videoEnd: CMTime) in
                    self.lastCommittedVideoBuffer = nil
                    writer.endSession(atSourceTime: videoEnd)
                    videoInput.markAsFinished()
                    self.audio.finish()
                    writer.finishWriting { cont.resume() }
                }
                guard needsHeldFrame else {
                    finish(requestedVideoEnd)
                    return
                }
                guard let buffer, let adaptor else {
                    // Keep the already-written video intact. Stop can still report a
                    // playable movie whose duration is based on its actual samples.
                    finish(requestedVideoEnd)
                    return
                }

                let retry = WriterTailFrameAppendRetry(
                    queue: self.writeQueue,
                    timeout: .seconds(1),
                    append: {
                        let ready = videoInput.isReadyForMoreMediaData && (readinessOverride?() ?? true)
                        guard ready else { return nil }
                        if adaptor.append(buffer, withPresentationTime: heldFramePTS) {
                            return true
                        }
                        return writer.status == .writing ? nil : false
                    },
                    finish: { _ in
                        // A transient or persistent encoder backpressure must never
                        // cancel the already-written screen movie. endSession keeps the
                        // real audio/stop end, while manifest duration is measured from
                        // the finalized video track.
                        guard writer.status == .writing else {
                            self.lastCommittedVideoBuffer = nil
                            cont.resume()
                            return
                        }
                        finish(requestedVideoEnd)
                    }
                )
                retry.start()
            }
        }
    }

    func stop() async throws -> (manifest: SessionManifest, manifestPath: String) {
        let stopPTS = CMClockGetTime(CMClockGetHostTimeClock())
        try withStateLock {
            if isStopping {
                throw CaptureEngineError.alreadyStopping
            }
            isStopping = true
        }

        stopGeometryMonitorTimer()
        stopWorkspaceActivationObserver()

        let (currentStream, stopOverride) = withStateLock { (self.stream, self.stopStreamOverrideForSelfTest) }
        var stopStreamError: Error?
        if let stopOverride {
            do {
                try await stopOverride()
            } catch {
                stopStreamError = error
            }
        } else if let currentStream {
            do {
                try await currentStream.stopCapture()
            } catch {
                stopStreamError = error
            }
        }

        do {
            try closeEventsHandleIfNeeded()
        } catch {
            recordEventWriteFailure(error)
        }

        let shouldCancelOnly: Bool = withStateLock {
            self.mappingUnresolvedReason != nil ||
            self.eventLogCorruptedReason != nil ||
            self.eventWriteFailureReason != nil ||
            self.fatalStreamError != nil ||
            self.deferredFatal != nil
        }

        await finishOrCancelWriter(cancelOnly: shouldCancelOnly || stopStreamError != nil, stopPTS: stopPTS)

        let snapshot = withStateLock {
            (
                started: self.sessionStarted,
                frames: self.frameCount,
                writerStatus: self.writer?.status ?? .unknown,
                writerError: self.writer?.error,
                unresolvedReason: self.mappingUnresolvedReason,
                eventLogCorruptedReason: self.eventLogCorruptedReason,
                eventWriteFailReason: self.eventWriteFailureReason,
                streamFatal: self.fatalStreamError,
                deferred: self.deferredFatal,
                anchor: self.anchorHostTimeNs,
                firstPTS: self.firstPTS,
                lastPTS: self.lastPTS,
                width: self.sourceWidth,
                height: self.sourceHeight,
                scale: self.initialScaleFactor,
                epochs: self.geometryEpochs,
                windowInfo: self.resolvedWindowInfo
            )
        }

        let candidateCameraTrack: RecordingCameraTrack?
        if snapshot.started, !shouldCancelOnly, stopStreamError == nil {
            candidateCameraTrack = await cameraRecorder?.stop(screenFirstPTS: snapshot.firstPTS)
        } else {
            cameraRecorder?.cancel()
            candidateCameraTrack = nil
        }

        if let unresolved = snapshot.unresolvedReason {
            throw CaptureEngineError.geometryMappingUnresolved(unresolved)
        }
        if let corruptReason = snapshot.eventLogCorruptedReason {
            throw CaptureEngineError.eventLogCorrupted(corruptReason)
        }
        if let eventWriteFail = snapshot.eventWriteFailReason {
            throw CaptureEngineError.eventWriteFailed(eventWriteFail)
        }
        if let fatal = snapshot.streamFatal {
            throw fatal
        }
        if let deferred = snapshot.deferred {
            throw Self.captureError(forCode: deferred.code, message: deferred.message)
        }
        if let stopStreamError {
            throw CaptureEngineError.captureFailed("SCStream stopCapture failed: \(stopStreamError.localizedDescription)")
        }

        guard snapshot.started, snapshot.frames > 0, snapshot.writerStatus == .completed else {
            let reason = snapshot.writerError?.localizedDescription
                ?? "started=\(snapshot.started), frames=\(snapshot.frames), writerStatus=\(snapshot.writerStatus.rawValue)"
            throw CaptureEngineError.captureFailed("Recording did not finalize cleanly: \(reason)")
        }

        var durationUs: Int64 = 0
        let asset = AVURLAsset(url: movieURL)
        let audioTracks = audio.descriptors
        if !audioTracks.isEmpty, try await asset.loadTracks(withMediaType: .audio).count != audioTracks.count {
            throw CaptureEngineError.captureFailed("Finalized movie is missing a selected audio track")
        }
        let videoTrack = try await asset.loadTracks(withMediaType: .video).first
        if let assetDuration = try? await videoTrack?.load(.timeRange).duration,
           assetDuration.isNumeric,
           !assetDuration.isIndefinite {
            let secs = CMTimeGetSeconds(assetDuration)
            if secs.isFinite && secs > 0 {
                durationUs = Int64((secs * 1_000_000.0).rounded())
            }
        }
        if durationUs <= 0, let first = snapshot.firstPTS {
            let diff = CMTimeSubtract(snapshot.lastPTS, first)
            let secs = CMTimeGetSeconds(diff)
            if secs.isFinite && secs > 0 {
                durationUs = Int64((secs * 1_000_000.0).rounded())
            } else {
                durationUs = Int64(1_000_000 / max(1, fps))
            }
        }
        let durationMs = max(1, (durationUs + 999) / 1000)
        let cameraTrack = Self.cameraTrackForScreenDuration(candidateCameraTrack, durationMs: durationMs)

        let anchor = snapshot.anchor == 0 ? MonotonicClock.nowNs() : snapshot.anchor
        let iso = ISO8601DateFormatter().string(from: Date())
        let manifest = SessionManifest(
            schemaVersion: 1,
            sessionId: outDir.lastPathComponent,
            createdAt: iso,
            anchorHostTimeNs: anchor,
            anchorHostTimeNsStr: String(anchor),
            durationMs: durationMs,
            durationUs: durationUs,
            fps: fps,
            sourceWidth: snapshot.width,
            sourceHeight: snapshot.height,
            scaleFactor: snapshot.scale,
            window: snapshot.windowInfo,
            showsCursor: showsCursor,
            mediaPath: "media/screen.mov",
            eventsPath: "events.jsonl",
            geometryEpochs: snapshot.epochs,
            captureMode: captureMode,
            display: captureMode == .display ? initialDisplayInfo : nil,
            excludedBundleIds: captureMode == .display ? excludedBundleIds : nil,
            audioTracks: audioTracks,
            cameraTrack: cameraTrack
        )

        let manifestURL = outDir.appendingPathComponent("manifest.json")
        let tmpURL = outDir.appendingPathComponent(".manifest.json.tmp.\(UUID().uuidString)")
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(manifest)
        do {
            try data.write(to: tmpURL, options: [])
            let fh = try FileHandle(forWritingTo: tmpURL)
            var syncOrCloseErr: Error?
            do {
                try fh.synchronize()
            } catch {
                syncOrCloseErr = error
            }
            do {
                try fh.close()
            } catch {
                if syncOrCloseErr == nil {
                    syncOrCloseErr = error
                }
            }
            if let syncOrCloseErr {
                throw syncOrCloseErr
            }
        } catch {
            try? FileManager.default.removeItem(at: tmpURL)
            throw error
        }
        if Darwin.rename(tmpURL.path, manifestURL.path) != 0 {
            let errCode = errno
            try? FileManager.default.removeItem(at: tmpURL)
            throw CaptureEngineError.captureFailed("Atomic rename failed for manifest.json (errno=\(errCode))")
        }

        return (manifest, manifestURL.path)
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard CMSampleBufferDataIsReady(sampleBuffer) else { return }
        if type != .screen {
            let (first, writer) = withStateLock {
                (!isStopping && fatalStreamError == nil ? firstPTS : nil, self.writer)
            }
            guard let first, let writer else { return }
            if let warning = audio.append(sampleBuffer, type: type, from: first, now: MonotonicClock.nowNs()) {
                JSONOut.emitLine(warning)
            }
            if writer.status == .failed {
                let message = writer.error?.localizedDescription ?? "Audio append failed"
                if withStateLock({ readyMessage == nil }) {
                    failStartIfPending(CaptureEngineError.captureFailed(message))
                } else {
                    notifyFatal(code: "CAPTURE_FAILED", message: message)
                }
                return
            }
            resolveReadyIfPossible()
            return
        }
        guard let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              let status = SCFrameStatus(rawValue: statusRaw),
              status == .complete else {
            return
        }

        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            return
        }

        let refs = withStateLock {
            (
                self.writer,
                self.videoInput,
                self.adaptor,
                self.isStopping,
                self.sessionStarted,
                self.mappingUnresolvedReason,
                self.eventWriteFailureReason,
                self.fatalStreamError
            )
        }
        guard !refs.3, refs.5 == nil, refs.6 == nil, refs.7 == nil,
              let writer = refs.0, let vInput = refs.1, let adaptor = refs.2 else {
            return
        }

        if writer.status == .failed {
            let err = writer.error ?? CaptureEngineError.captureFailed("AVAssetWriter entered failed state")
            failStartIfPending(err)
            notifyFatal(code: "CAPTURE_FAILED", message: err.localizedDescription)
            return
        }
        guard writer.status == .writing else { return }

        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let pbWidth = CVPixelBufferGetWidth(pixelBuffer)
        let pbHeight = CVPixelBufferGetHeight(pixelBuffer)

        let frameScale: Double?
        if let num = attachments.first?[.scaleFactor] as? NSNumber, num.doubleValue > 0 {
            frameScale = num.doubleValue
        } else if let dbl = attachments.first?[.scaleFactor] as? Double, dbl > 0 {
            frameScale = dbl
        } else {
            frameScale = nil
        }

        let frameContentScale: Double?
        if let num = attachments.first?[.contentScale] as? NSNumber, num.doubleValue > 0 {
            frameContentScale = num.doubleValue
        } else if let dbl = attachments.first?[.contentScale] as? Double, dbl > 0 {
            frameContentScale = dbl
        } else {
            frameContentScale = nil
        }

        let frameContentRect: CGRect?
        if let rectDict = attachments.first?[.contentRect] as? [String: Any],
           let rect = CGRect(dictionaryRepresentation: rectDict as CFDictionary) {
            frameContentRect = rect
        } else if let rectVal = attachments.first?[.contentRect] as? NSValue {
            frameContentRect = rectVal.rectValue
        } else {
            frameContentRect = nil
        }

        let isFirstFrame = !refs.4
        if isFirstFrame && !vInput.isReadyForMoreMediaData { return }
        // Capture observationSeq before querying live geometry so a concurrent move cannot confirm a stale frame.
        let geomSnapshot = beginFrameGeometrySnapshot()
        let observedAtNs = MonotonicClock.nowNs()
        if isFirstFrame {
            guard pbWidth == geomSnapshot.sourceWidth, pbHeight == geomSnapshot.sourceHeight else {
                let err = CaptureEngineError.captureFailed("First frame size \(pbWidth)x\(pbHeight) mismatched configured \(geomSnapshot.sourceWidth)x\(geomSnapshot.sourceHeight)")
                failStartIfPending(err)
                return
            }
        }

        let check: FrameGeometryCheckResult?
        switch captureMode {
        case .window:
            let liveWin = WindowInspector.findWindowSingle(windowId: initialWindowInfo.windowId)
            check = Self.evaluateGeometryTransition(
                initialBounds: geomSnapshot.initialBounds,
                initialScaleFactor: isFirstFrame ? (frameScale ?? geomSnapshot.initialScaleFactor) : geomSnapshot.initialScaleFactor,
                currentBounds: geomSnapshot.currentBounds,
                currentScaleFactor: geomSnapshot.currentScaleFactor,
                liveBounds: liveWin?.bounds,
                liveScaleFactor: frameScale,
                frameContentRect: frameContentRect,
                frameContentScale: frameContentScale,
                pixelWidth: pbWidth,
                pixelHeight: pbHeight,
                expectedSourceWidth: geomSnapshot.sourceWidth,
                expectedSourceHeight: geomSnapshot.sourceHeight,
                auxiliaryBounds: {
                    WindowInspector.rawOnScreenWindows().compactMap { entry in
                        entry.pid == self.initialWindowInfo.pid && entry.windowId != self.initialWindowInfo.windowId &&
                            entry.isOnScreen && entry.layer >= 0 ? entry.bounds : nil
                    }
                }
            )
        case .display where isFirstFrame:
            let nativeScale = withStateLock { self.initialDisplayNativeScale }
            let observedScale = (frameScale != nil && frameScale! > 0) ? frameScale! : nativeScale
            if let cr = frameContentRect,
               !Self.isDisplayContentRectValid(
                   cr,
                   expectedCaptureBounds: geomSnapshot.initialBounds,
                   expectedSourceWidth: geomSnapshot.sourceWidth,
                   expectedSourceHeight: geomSnapshot.sourceHeight,
                   observedNativeScale: observedScale
               ) {
                check = FrameGeometryCheckResult(
                    isResolved: false,
                    failureReason: "Display frame contentRect no longer matches target capture bounds",
                    epochChanged: false,
                    newBounds: geomSnapshot.initialBounds,
                    newScaleFactor: geomSnapshot.initialScaleFactor
                )
            } else {
                check = nil
            }
        case .display:
            let (nativeScale, displayBoundsSnapshot) = withStateLock {
                (self.initialDisplayNativeScale, self.initialDisplayBounds)
            }
            let liveDisplay = initialDisplayInfo.flatMap {
                WindowInspector.findDisplay(displayId: $0.displayId, includeScreenInfo: false)
            }
            check = Self.evaluateDisplayGeometryTransition(
                initialBounds: displayBoundsSnapshot ?? geomSnapshot.initialBounds,
                initialNativeScaleFactor: nativeScale,
                liveDisplay: liveDisplay,
                frameContentRect: frameContentRect,
                frameScaleFactor: frameScale,
                pixelWidth: pbWidth,
                pixelHeight: pbHeight,
                expectedSourceWidth: geomSnapshot.sourceWidth,
                expectedSourceHeight: geomSnapshot.sourceHeight,
                captureRegion: captureRegion
            )
        }

        if let check, !check.isResolved {
            let reason = check.failureReason ?? "Geometry mapping unresolved"
            if isFirstFrame {
                failStartIfPending(CaptureEngineError.geometryMappingUnresolved(reason))
            } else {
                withStateLock {
                    if self.mappingUnresolvedReason == nil {
                        self.mappingUnresolvedReason = reason
                        self.pendingGeometryTransition = nil
                        self.geometryObservationSeq &+= 1
                        self.fatalStreamError = CaptureEngineError.geometryMappingUnresolved(reason)
                    }
                }
                notifyFatal(code: "GEOMETRY_MAPPING_UNRESOLVED", message: reason)
            }
            return
        }

        guard vInput.isReadyForMoreMediaData else { return }
        let bufferToAppend: CVPixelBuffer
        if let crop = check?.sourceCropRectPx {
            guard let normalized = Self.normalizeWindowFrame(
                pixelBuffer, crop: crop, width: geomSnapshot.sourceWidth, height: geomSnapshot.sourceHeight,
                pool: adaptor.pixelBufferPool, context: windowCropContext
            ) else {
                let message = "Failed to normalize captured window frame"
                if isFirstFrame {
                    failStartIfPending(CaptureEngineError.captureFailed(message))
                } else {
                    notifyFatal(code: "CAPTURE_FAILED", message: message)
                }
                return
            }
            bufferToAppend = normalized
        } else {
            bufferToAppend = pixelBuffer
        }

        if isFirstFrame {
            let hostClockNow = CMClockGetTime(CMClockGetHostTimeClock())
            let continuousNowNs = MonotonicClock.nowNs()
            let resolvedAnchorNs: UInt64
            do {
                resolvedAnchorNs = try MonotonicClock.resolveFirstFrameAnchorNs(
                    framePTS: pts,
                    hostClockNow: hostClockNow,
                    continuousNowNs: continuousNowNs
                )
            } catch {
                failStartIfPending(error)
                return
            }

            writer.startSession(atSourceTime: pts)
            let appended = adaptor.append(bufferToAppend, withPresentationTime: pts)
            guard appended, writer.status == .writing else {
                let err = writer.error ?? CaptureEngineError.captureFailed("Failed to append first video frame")
                failStartIfPending(err)
                return
            }
            lastCommittedVideoBuffer = bufferToAppend
            cameraRecorder?.anchorToScreenFirstFrame(pts)

            withStateLock {
                self.sessionStarted = true
                self.firstPTS = pts
                self.lastPTS = pts
                self.frameCount = 1
                self.anchorHostTimeNs = resolvedAnchorNs
                if let check {
                    self.currentBounds = check.newBounds
                }
                if let frameScale, frameScale > 0 {
                    if self.captureMode == .display {
                        self.initialDisplayNativeScale = frameScale
                    } else {
                        self.scaleFactor = frameScale
                        self.initialScaleFactor = frameScale
                    }
                }
                self.geometryEpochs = [
                    GeometryEpochInfo(
                        geometryEpoch: 1,
                        startPtsUs: 0,
                        bounds: self.currentBounds,
                        scaleFactor: self.scaleFactor
                    )
                ]
            }
            resolveReadyIfPossible()
            return
        }

        guard let check else { return }
        let framePtsUs = geomSnapshot.firstPTS.map { MonotonicClock.framePtsUs(framePTS: pts, firstPTS: $0) } ?? 0
        if adaptor.append(bufferToAppend, withPresentationTime: pts) {
            lastCommittedVideoBuffer = bufferToAppend
            commitAppendedFrameGeometry(
                pts: pts,
                framePtsUs: framePtsUs,
                check: check,
                expectedObservationSeq: geomSnapshot.observationSeq,
                observedAtContinuousNs: observedAtNs
            )
        } else if writer.status == .failed {
            let err = writer.error ?? CaptureEngineError.captureFailed("AVAssetWriter failed during append")
            notifyFatal(code: "CAPTURE_FAILED", message: err.localizedDescription)
        }
    }

    private func notifyFatal(code: String, message: String) {
        let handler: (@Sendable (String, String) -> Void)? = withStateLock {
            if code == "EVENT_LOG_CORRUPTED" {
                if self.eventLogCorruptedReason == nil {
                    self.eventLogCorruptedReason = message
                }
                if self.eventWriteFailureReason == nil {
                    self.eventWriteFailureReason = message
                }
                if self.fatalStreamError == nil {
                    self.fatalStreamError = CaptureEngineError.eventLogCorrupted(message)
                } else if let existing = self.fatalStreamError as? CaptureEngineError,
                          case .eventWriteFailed = existing {
                    self.fatalStreamError = CaptureEngineError.eventLogCorrupted(message)
                }
            } else if code == "EVENT_WRITE_FAILED", self.eventWriteFailureReason == nil {
                self.eventWriteFailureReason = message
            }
            if self.fatalStreamError == nil {
                self.fatalStreamError = Self.captureError(forCode: code, message: message)
            }
            guard self.sessionStarted, !self.isStopping, !self.fatalEmitted, let cb = self.onFatalCallback else {
                return nil
            }
            if self.activeActionDepth > 0 {
                if self.deferredFatal == nil ||
                   (code == "EVENT_LOG_CORRUPTED" && self.deferredFatal?.code == "EVENT_WRITE_FAILED") {
                    self.deferredFatal = (code: code, message: message)
                }
                return nil
            }
            self.fatalEmitted = true
            return cb
        }
        if let handler {
            dispatchFatalEffect(code: code, message: message, handler: handler)
        }
    }

    private func dispatchFatalEffect(
        code: String,
        message: String,
        handler: @Sendable (String, String) -> Void
    ) {
        stopGeometryMonitorTimer()
        stopWorkspaceActivationObserver()
        closeEventsHandleLoggingFailure(context: "notifyFatal")
        handler(code, message)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        JSONOut.logStderr("[ScreenCaptureEngine] stream stopped with error: \(error.localizedDescription)")
        failStartIfPending(error)
        notifyFatal(code: "CAPTURE_FAILED", message: error.localizedDescription)
    }
}
