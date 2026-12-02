import AVFoundation
import CoreMedia
import Foundation

struct CaptureCameraInfo: Encodable, Sendable {
    let id: String
    let name: String
}

enum CaptureCameras {
    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external],
            mediaType: .video,
            position: .unspecified
        ).devices.filter(\.isConnected)
    }

    static func info() -> [CaptureCameraInfo] {
        devices().map { CaptureCameraInfo(id: $0.uniqueID, name: $0.localizedName) }
    }

    static func authorize(_ id: String) async throws -> AVCaptureDevice {
        guard devices().contains(where: { $0.uniqueID == id }) else {
            throw CaptureEngineError.invalidArgument("Selected camera is not connected; run list-cameras --json")
        }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        let granted: Bool
        if status == .notDetermined {
            granted = await AVCaptureDevice.requestAccess(for: .video)
        } else {
            granted = status == .authorized
        }
        guard granted else {
            throw CaptureEngineError.permissionDenied("Camera permission was denied. Enable camera access for Agent Screen Studio in System Settings > Privacy & Security > Camera.")
        }
        guard let device = devices().first(where: { $0.uniqueID == id }) else {
            throw CaptureEngineError.invalidArgument("Selected camera disconnected during authorization")
        }
        return device
    }
}

enum CaptureCameraTimeline {
    static func offsetMs(cameraPTS: CMTime, screenPTS: CMTime) -> Int? {
        guard cameraPTS.isValid, cameraPTS.isNumeric, screenPTS.isValid, screenPTS.isNumeric else { return nil }
        let delta = CMTimeGetSeconds(CMTimeSubtract(cameraPTS, screenPTS))
        guard delta.isFinite, delta >= -0.02,
              delta <= Double(Int.max) / 1000 else { return nil }
        return max(0, Int((delta * 1000).rounded()))
    }
}

/// Writes an optional camera stream beside the screen recording. All session and writer
/// mutations occur on `queue`; the screen writer and its callbacks are never awaited here.
final class CaptureCameraRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let device: AVCaptureDevice
    private let outputURL: URL
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "agent.screen.studio.capture.camera")
    private let warning: @Sendable (RecordCameraWarningMessage) -> Void
    private let stateLock = NSLock()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstPTS: CMTime?
    private var lastSampleNs: UInt64?
    private var captureStartedNs: UInt64?
    private var hasStarted = false
    private var isStopped = false
    private var isInterrupted = false
    private var monitor: DispatchSourceTimer?

    init(device: AVCaptureDevice, outputURL: URL,
         warning: @escaping @Sendable (RecordCameraWarningMessage) -> Void) throws {
        self.device = device
        self.outputURL = outputURL
        self.warning = warning
        super.init()

        session.beginConfiguration()
        session.sessionPreset = .high
        do {
            let cameraInput = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(cameraInput) else {
                throw CaptureEngineError.captureFailed("Selected camera cannot be added to the capture session")
            }
            session.addInput(cameraInput)
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
            ]
            guard session.canAddOutput(output) else {
                throw CaptureEngineError.captureFailed("Camera video output is unavailable")
            }
            session.addOutput(output)
            output.setSampleBufferDelegate(self, queue: queue)
            session.commitConfiguration()
        } catch {
            session.commitConfiguration()
            throw error
        }

        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionWasInterrupted(_:)),
            name: .AVCaptureSessionWasInterrupted, object: session
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionInterruptionEnded(_:)),
            name: .AVCaptureSessionInterruptionEnded, object: session
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(sessionRuntimeError(_:)),
            name: .AVCaptureSessionRuntimeError, object: session
        )
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Start asynchronously after the first screen frame is committed, keeping camera
    /// startup latency out of screen capture's readiness and frame queues.
    func beginCapture() {
        queue.async { [weak self] in
            guard let self, !self.isStopped, !self.session.isRunning else { return }
            self.captureStartedNs = MonotonicClock.nowNs()
            self.session.startRunning()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
            timer.setEventHandler { [weak self] in self?.checkDelivery() }
            self.monitor = timer
            timer.resume()
        }
    }

    func stop(screenFirstPTS: CMTime?, timeout: TimeInterval = 4.0) async -> RecordingCameraTrack? {
        await withCheckedContinuation { continuation in
            // Arm the deadline before queueing session shutdown: start/stopRunning can
            // block the capture queue, so a timeout created on that queue is not a timeout.
            let gate = CameraFinishGate(continuation)
            let cleanupTimeout = DispatchWorkItem { [weak self] in
                guard gate.resolve(nil) else { return }
                self?.warning(RecordCameraWarningMessage(
                    message: "摄像头视频写入超时；屏幕录制已安全保存。",
                    interrupted: true
                ))
                self?.queue.async { [weak self] in self?.cleanupAfterTimedOutStop() }
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: cleanupTimeout)
            queue.async { [self] in
                guard !gate.isResolved else {
                    cleanupTimeout.cancel()
                    cleanupAfterTimedOutStop()
                    return
                }
                isStopped = true
                monitor?.cancel()
                monitor = nil
                if session.isRunning { session.stopRunning() }
                guard !gate.isResolved else {
                    cleanupTimeout.cancel()
                    cleanupAfterTimedOutStop()
                    return
                }
                output.setSampleBufferDelegate(nil, queue: nil)
                guard hasStarted, let writer, let input, let firstPTS else {
                    if gate.resolve(nil) {
                        cleanupTimeout.cancel()
                        emitWarning("摄像头未收到可保存的画面。", interrupted: true)
                        try? FileManager.default.removeItem(at: outputURL)
                    }
                    return
                }
                input.markAsFinished()
                writer.finishWriting { [weak self, weak writer] in
                    guard let self else {
                        _ = gate.resolve(nil)
                        return
                    }
                    guard let writer else {
                        if gate.resolve(nil) {
                            cleanupTimeout.cancel()
                            self.emitWarning("摄像头视频未能完成保存。", interrupted: true)
                            try? self.removeCameraFile()
                        }
                        return
                    }
                    let candidate = writer.status == .completed
                        ? self.trackCandidate(firstPTS, screenFirstPTS)
                        : (track: nil, warning: "摄像头视频未能完成保存：\(writer.error?.localizedDescription ?? "未知写入错误")")
                    if gate.resolve(candidate.track) {
                        cleanupTimeout.cancel()
                        if let message = candidate.warning {
                            self.emitWarning(message, interrupted: true)
                            try? self.removeCameraFile()
                        }
                    } else {
                        // The timeout already resumed the caller. Late writer completion
                        // must not publish metadata or race a replacement session.
                        self.queue.async { [weak self] in self?.cleanupAfterTimedOutStop() }
                    }
                }
            }
        }
    }

    private func cleanupAfterTimedOutStop() {
        isStopped = true
        monitor?.cancel()
        monitor = nil
        if session.isRunning { session.stopRunning() }
        output.setSampleBufferDelegate(nil, queue: nil)
        writer?.cancelWriting()
        writer = nil
        input = nil
        try? removeCameraFile()
    }

    private func removeCameraFile() throws {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
    }

    func cancel() {
        queue.async { [self] in
            isStopped = true
            monitor?.cancel()
            monitor = nil
            if session.isRunning { session.stopRunning() }
            output.setSampleBufferDelegate(nil, queue: nil)
            writer?.cancelWriting()
            try? FileManager.default.removeItem(at: outputURL)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard !isStopped, CMSampleBufferDataIsReady(sampleBuffer), pts.isValid, pts.isNumeric else { return }

        if !hasStarted {
            do {
                guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer) else {
                    throw CaptureEngineError.captureFailed("Camera sample has no format description")
                }
                let dimensions = CMVideoFormatDescriptionGetDimensions(formatDescription)
                guard dimensions.width > 0, dimensions.height > 0 else {
                    throw CaptureEngineError.captureFailed("Camera returned an invalid video size")
                }
                let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
                let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
                    AVVideoCodecKey: AVVideoCodecType.h264,
                    AVVideoWidthKey: Int(dimensions.width),
                    AVVideoHeightKey: Int(dimensions.height),
                    AVVideoCompressionPropertiesKey: [
                        AVVideoAverageBitRateKey: max(2_000_000, Int(dimensions.width * dimensions.height) * 4),
                        AVVideoExpectedSourceFrameRateKey: 30,
                        AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
                    ]
                ], sourceFormatHint: formatDescription)
                input.expectsMediaDataInRealTime = true
                guard writer.canAdd(input) else {
                    throw CaptureEngineError.captureFailed("Cannot create camera video track")
                }
                writer.add(input)
                self.writer = writer
                self.input = input
                guard writer.startWriting(), writer.status == .writing else {
                    throw writer.error ?? CaptureEngineError.captureFailed("Camera writer failed to start")
                }
                writer.startSession(atSourceTime: pts)
                guard input.append(sampleBuffer), writer.status == .writing else {
                    throw writer.error ?? CaptureEngineError.captureFailed("Failed to append first camera frame")
                }
                firstPTS = pts
                hasStarted = true
                lastSampleNs = MonotonicClock.nowNs()
            } catch {
                emitWarning("摄像头录制失败：\(error.localizedDescription)", interrupted: true)
                self.writer?.cancelWriting()
                self.writer = nil
                self.input = nil
                try? FileManager.default.removeItem(at: outputURL)
                isStopped = true
                session.stopRunning()
            }
            return
        }

        guard let writer, let input else { return }
        guard input.isReadyForMoreMediaData else { return }
        if input.append(sampleBuffer) {
            lastSampleNs = MonotonicClock.nowNs()
            emitWarning("摄像头画面已恢复。", interrupted: false)
        } else if writer.status == .failed {
            emitWarning("摄像头画面写入失败：\(writer.error?.localizedDescription ?? "未知写入错误")", interrupted: true)
            isStopped = true
            session.stopRunning()
        }
    }

    @objc private func sessionWasInterrupted(_ note: Notification) {
        emitWarning("摄像头采集暂时中断。", interrupted: true)
    }

    @objc private func sessionInterruptionEnded(_ note: Notification) {
        // Report recovery only once a new sample has been appended.
    }

    @objc private func sessionRuntimeError(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
        emitWarning("摄像头发生错误：\(error?.localizedDescription ?? "采集设备不可用")", interrupted: true)
    }

    private func checkDelivery() {
        guard !isStopped else { return }
        if !device.isConnected {
            emitWarning("摄像头设备已断开。", interrupted: true)
            return
        }
        let now = MonotonicClock.nowNs()
        guard hasStarted, let lastSampleNs else {
            if let captureStartedNs, now >= captureStartedNs, now - captureStartedNs >= 5_000_000_000 {
                emitWarning("摄像头启动后 5 秒仍没有收到画面。", interrupted: true)
            }
            return
        }
        if now >= lastSampleNs, now - lastSampleNs >= 2_000_000_000 {
            emitWarning("超过 2 秒没有收到摄像头画面。", interrupted: true)
        }
    }

    private func emitWarning(_ message: String, interrupted: Bool) {
        stateLock.lock()
        guard self.isInterrupted != interrupted else {
            stateLock.unlock()
            return
        }
        self.isInterrupted = interrupted
        stateLock.unlock()
        warning(RecordCameraWarningMessage(message: message, interrupted: interrupted))
    }

    private func trackCandidate(_ cameraPTS: CMTime, _ screenPTS: CMTime?) -> (track: RecordingCameraTrack?, warning: String?) {
        guard let screenPTS, screenPTS.isValid, screenPTS.isNumeric else {
            return (nil, "找不到屏幕首帧时间，摄像头轨未加入会话。")
        }
        guard let offset = CaptureCameraTimeline.offsetMs(cameraPTS: cameraPTS, screenPTS: screenPTS) else {
            return (nil, "摄像头时间戳早于屏幕首帧，无法安全对齐；摄像头轨未加入会话。")
        }
        return (RecordingCameraTrack(mediaPath: "media/camera.mov", startOffsetMs: offset), nil)
    }
}

final class CameraFinishGate: @unchecked Sendable {
    private let lock = NSLock()
    private var resolved = false
    private let continuation: CheckedContinuation<RecordingCameraTrack?, Never>

    var isResolved: Bool {
        lock.lock()
        defer { lock.unlock() }
        return resolved
    }

    init(_ continuation: CheckedContinuation<RecordingCameraTrack?, Never>) {
        self.continuation = continuation
    }

    @discardableResult
    func resolve(_ value: RecordingCameraTrack?) -> Bool {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return false
        }
        resolved = true
        lock.unlock()
        continuation.resume(returning: value)
        return true
    }
}
