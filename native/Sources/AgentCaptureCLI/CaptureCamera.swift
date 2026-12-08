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
    static func hostTime(cameraPTS: CMTime, synchronizationClock: CMClock?) -> CMTime? {
        guard cameraPTS.isValid, cameraPTS.isNumeric, let synchronizationClock else { return nil }
        let converted = CMSyncConvertTime(
            cameraPTS,
            from: synchronizationClock,
            to: CMClockGetHostTimeClock()
        )
        guard converted.isValid, converted.isNumeric else { return nil }
        return converted
    }

    static func isAtOrAfterScreenAnchor(cameraPTS: CMTime, screenPTS: CMTime?) -> Bool {
        guard let screenPTS, screenPTS.isValid, screenPTS.isNumeric,
              cameraPTS.isValid, cameraPTS.isNumeric else { return false }
        return CMTimeCompare(cameraPTS, screenPTS) >= 0
    }

    static func offsetMs(cameraPTS: CMTime, screenPTS: CMTime) -> Int? {
        guard cameraPTS.isValid, cameraPTS.isNumeric, screenPTS.isValid, screenPTS.isNumeric else { return nil }
        let delta = CMTimeGetSeconds(CMTimeSubtract(cameraPTS, screenPTS))
        guard delta.isFinite, delta >= 0,
              delta <= Double(Int.max) / 1000 else { return nil }
        return max(0, Int((delta * 1000).rounded()))
    }
}

enum CaptureCameraRecoveryPolicy {
    static let maximumAttempts = 3

    static func delaySeconds(after attempt: Int) -> Double? {
        guard attempt >= 1, attempt <= maximumAttempts else { return nil }
        return min(2.0, 0.5 * pow(2.0, Double(attempt - 1)))
    }
}

enum CaptureCameraFormatPolicy {
    static let preference: [OSType] = [
        kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        kCVPixelFormatType_32BGRA,
    ]

    static func selectedPixelFormat(from available: [OSType]) -> OSType? {
        preference.first(where: available.contains)
    }
}

/// Writes an optional camera stream beside the screen recording. All session and writer
/// mutations occur on `queue`; the screen writer and its callbacks are never awaited here.
final class CaptureCameraRecorder: NSObject, AVCaptureVideoDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let device: AVCaptureDevice?
    private let testSynchronizationClock: CMClock?
    private let outputURL: URL
    private let session = AVCaptureSession()
    private let output = AVCaptureVideoDataOutput()
    private let queue = DispatchQueue(label: "agent.screen.studio.capture.camera")
    private let warning: @Sendable (RecordCameraWarningMessage) -> Void
    private let onPreviewSample: (@Sendable (CMSampleBuffer) -> Void)?
    private let stateLock = NSLock()
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var firstPTS: CMTime?
    private var firstHostPTS: CMTime?
    private var screenFirstPTS: CMTime?
    private var pendingFirstSample: CMSampleBuffer?
    private var lastSampleNs: UInt64?
    private var captureStartedNs: UInt64?
    private var hasStarted = false
    private var isStopped = false
    private var isInterrupted = false
    private var monitor: DispatchSourceTimer?
    private var pendingRecovery: DispatchWorkItem?
    private var recoveryAttempts = 0
    private var recoveryNotBeforeNs: UInt64 = 0
    private var hasWriterFailed = false
    private var lastWarningMessage: String?
    private var firstWriterAttempts = 0
    private var firstWriterRetryAfterNs: UInt64 = 0

    init(device: AVCaptureDevice, outputURL: URL,
         onPreviewSample: (@Sendable (CMSampleBuffer) -> Void)? = nil,
         warning: @escaping @Sendable (RecordCameraWarningMessage) -> Void) throws {
        self.device = device
        self.testSynchronizationClock = nil
        self.outputURL = outputURL
        self.warning = warning
        self.onPreviewSample = onPreviewSample
        super.init()

        session.beginConfiguration()
        do {
            let cameraInput = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(cameraInput) else {
                throw CaptureEngineError.captureFailed("Selected camera cannot be added to the capture session")
            }
            session.addInput(cameraInput)
            if session.canSetSessionPreset(.high) {
                session.sessionPreset = .high
            } else if session.canSetSessionPreset(.medium) {
                session.sessionPreset = .medium
            } else if session.canSetSessionPreset(.low) {
                session.sessionPreset = .low
            }
            output.alwaysDiscardsLateVideoFrames = true
            guard session.canAddOutput(output) else {
                throw CaptureEngineError.captureFailed("Camera video output is unavailable")
            }
            session.addOutput(output)
            output.videoSettings = CaptureCameraFormatPolicy
                .selectedPixelFormat(from: output.availableVideoPixelFormatTypes)
                .map { [kCVPixelBufferPixelFormatTypeKey as String: NSNumber(value: $0)] }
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

    init(testOutputURL: URL, synchronizationClock: CMClock,
         onPreviewSample: (@Sendable (CMSampleBuffer) -> Void)? = nil,
         warning: @escaping @Sendable (RecordCameraWarningMessage) -> Void) {
        self.device = nil
        self.testSynchronizationClock = synchronizationClock
        self.outputURL = testOutputURL
        self.warning = warning
        self.onPreviewSample = onPreviewSample
        super.init()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    /// Warm the camera without delaying screen startup or the screen frame queue.
    func beginCapture() {
        queue.async { [weak self] in
            guard let self, self.device != nil, !self.isStopped, !self.session.isRunning else { return }
            self.captureStartedNs = MonotonicClock.nowNs()
            self.session.startRunning()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now() + .seconds(1), repeating: .seconds(1))
            timer.setEventHandler { [weak self] in self?.checkDelivery() }
            self.monitor = timer
            timer.resume()
        }
    }

    /// Establish the screen clock anchor once its first frame is committed.
    /// Preroll samples are neither written nor published to the preview.
    func anchorToScreenFirstFrame(_ pts: CMTime) {
        guard pts.isValid, pts.isNumeric else {
            warning(RecordCameraWarningMessage(message: "屏幕首帧时间无效，摄像头素材无法对齐。", interrupted: true))
            return
        }
        queue.async { [weak self] in
            guard let self, self.screenFirstPTS == nil else { return }
            self.screenFirstPTS = pts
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
                pendingRecovery?.cancel()
                pendingRecovery = nil
                if device != nil, session.isRunning { session.stopRunning() }
                guard !gate.isResolved else {
                    cleanupTimeout.cancel()
                    cleanupAfterTimedOutStop()
                    return
                }
                output.setSampleBufferDelegate(nil, queue: nil)
                if !hasStarted, pendingFirstSample != nil {
                    pendingFirstSample = nil
                    if writer?.status == .failed {
                        hasWriterFailed = true
                        if gate.resolve(nil) {
                            cleanupTimeout.cancel()
                            emitWarning("摄像头首帧写入失败：\(writer?.error?.localizedDescription ?? "未知错误")。", interrupted: true)
                        }
                        return
                    }
                    if gate.resolve(nil) {
                        cleanupTimeout.cancel()
                        emitWarning("停止时摄像头仍未成功写入首帧；未生成摄像头轨。", interrupted: true)
                        try? removeCameraFile()
                    }
                    return
                }
                if hasWriterFailed {
                    if gate.resolve(nil) {
                        cleanupTimeout.cancel()
                        self.emitWarning(
                            "摄像头写入失败；media/camera.mov 保留为待诊断素材，未加入成片。",
                            interrupted: true)
                    }
                    return
                }
                guard hasStarted, let writer, let input, let firstPTS, let firstHostPTS else {
                    if gate.resolve(nil) {
                        cleanupTimeout.cancel()
                        emitWarning("摄像头未生成可保存的视频轨；请检查授权、设备连接或采集状态。", interrupted: true)
                        try? FileManager.default.removeItem(at: outputURL)
                    }
                    return
                }
                guard writer.status == .writing else {
                    let detail = writer.error?.localizedDescription ?? "摄像头编码器状态为 \(writer.status.rawValue)"
                    hasWriterFailed = true
                    if gate.resolve(nil) {
                        cleanupTimeout.cancel()
                        emitWarning("摄像头视频写入失败：\(detail)。media/camera.mov 保留为待诊断素材。", interrupted: true)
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
                        }
                        return
                    }
                    let candidate = writer.status == .completed
                        ? self.trackCandidate(firstHostPTS, screenFirstPTS)
                        : (track: nil, warning: "摄像头视频未能完成保存：\(writer.error?.localizedDescription ?? "未知写入错误")")
                    if gate.resolve(candidate.track) {
                        cleanupTimeout.cancel()
                        if let message = candidate.warning {
                            self.emitWarning(message, interrupted: true)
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
        pendingRecovery?.cancel()
        pendingRecovery = nil
        if device != nil, session.isRunning { session.stopRunning() }
        output.setSampleBufferDelegate(nil, queue: nil)
        if !hasWriterFailed && !hasStarted {
            if writer?.status == .writing { writer?.cancelWriting() }
            try? removeCameraFile()
        }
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
            pendingRecovery?.cancel()
            pendingRecovery = nil
            if device != nil, session.isRunning { session.stopRunning() }
            output.setSampleBufferDelegate(nil, queue: nil)
            if writer?.status == .writing { writer?.cancelWriting() }
            try? FileManager.default.removeItem(at: outputURL)
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        processSampleBuffer(sampleBuffer)
    }

    func appendSyntheticSampleForSelfTest(_ sampleBuffer: CMSampleBuffer) async {
        await withCheckedContinuation { continuation in
            queue.async {
                self.processSampleBuffer(sampleBuffer)
                continuation.resume()
            }
        }
    }

    private var sampleSynchronizationClock: CMClock? {
        testSynchronizationClock ?? session.synchronizationClock
    }

    private func processSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        guard !isStopped, CMSampleBufferDataIsReady(sampleBuffer), pts.isValid, pts.isNumeric else { return }
        guard let hostPTS = CaptureCameraTimeline.hostTime(
            cameraPTS: pts, synchronizationClock: sampleSynchronizationClock
        ) else {
            emitWarning("无法把摄像头时间戳转换到系统主时钟；请检查设备采集状态。", interrupted: true)
            return
        }
        guard !hasWriterFailed,
              CaptureCameraTimeline.isAtOrAfterScreenAnchor(cameraPTS: hostPTS, screenPTS: screenFirstPTS) else { return }

        if !hasStarted, pendingFirstSample != nil {
            appendPendingFirstSample()
            if !hasStarted { return }
        }

        if !hasStarted {
            guard MonotonicClock.nowNs() >= firstWriterRetryAfterNs else { return }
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
                self.firstPTS = pts
                self.firstHostPTS = hostPTS
                guard writer.startWriting(), writer.status == .writing else {
                    throw writer.error ?? CaptureEngineError.captureFailed("Camera writer failed to start")
                }
                writer.startSession(atSourceTime: pts)
                if !input.isReadyForMoreMediaData {
                    pendingFirstSample = sampleBuffer
                    return
                }
                try appendFirstSample(sampleBuffer, writer: writer, input: input)
            } catch {
                retryInitialWriter(error.localizedDescription)
            }
            return
        }

        guard let writer, let input else { return }
        guard writer.status == .writing else {
            if writer.status == .failed {
                markWriterFailed(writer.error?.localizedDescription ?? "未知写入错误")
            }
            return
        }
        guard input.isReadyForMoreMediaData else { return }
        if input.append(sampleBuffer) {
            lastSampleNs = MonotonicClock.nowNs()
            pendingRecovery?.cancel()
            pendingRecovery = nil
            recoveryAttempts = 0
            onPreviewSample?(sampleBuffer)
            emitRecoveredIfNeeded()
        } else if writer.status == .failed {
            markWriterFailed(writer.error?.localizedDescription ?? "未知写入错误")
        }
    }

    private func appendFirstSample(_ sample: CMSampleBuffer, writer: AVAssetWriter,
                                  input: AVAssetWriterInput) throws {
        guard input.isReadyForMoreMediaData, writer.status == .writing else {
            throw writer.error ?? CaptureEngineError.captureFailed("摄像头编码器尚未就绪")
        }
        guard input.append(sample), writer.status == .writing else {
            throw writer.error ?? CaptureEngineError.captureFailed("摄像头首帧写入失败")
        }
        pendingFirstSample = nil
        hasStarted = true
        lastSampleNs = MonotonicClock.nowNs()
        pendingRecovery?.cancel()
        pendingRecovery = nil
        recoveryAttempts = 0
        firstWriterAttempts = 0
        firstWriterRetryAfterNs = 0
        onPreviewSample?(sample)
        emitRecoveredIfNeeded()
    }

    private func appendPendingFirstSample() {
        guard let sample = pendingFirstSample, let writer, let input else { return }
        guard writer.status == .writing else {
            retryInitialWriter(writer.error?.localizedDescription ?? "摄像头编码器启动失败")
            return
        }
        guard input.isReadyForMoreMediaData else { return }
        do {
            try appendFirstSample(sample, writer: writer, input: input)
        } catch {
            retryInitialWriter(error.localizedDescription)
        }
    }

    private func retryInitialWriter(_ detail: String) {
        guard !hasStarted else {
            markWriterFailed(detail)
            return
        }
        firstWriterAttempts += 1
        pendingFirstSample = nil
        input = nil
        if writer?.status == .writing { writer?.cancelWriting() }
        writer = nil
        try? removeCameraFile()
        guard firstWriterAttempts < 3 else {
            markWriterFailed("摄像头首帧写入连续失败（\(detail)）")
            return
        }
        let delay = CaptureCameraRecoveryPolicy.delaySeconds(after: firstWriterAttempts) ?? 1
        firstWriterRetryAfterNs = MonotonicClock.nowNs() &+ UInt64(delay * 1_000_000_000)
        emitWarning(
            "摄像头首帧写入失败（\(detail)）；将在 \(String(format: "%.1f", delay)) 秒后重试。",
            interrupted: true
        )
    }

    private func markWriterFailed(_ detail: String) {
        guard !hasWriterFailed else { return }
        hasWriterFailed = true
        pendingFirstSample = nil
        let outcome = hasStarted ? "已写入的人像素材保留供检查。" : "本次没有可用的人像轨。"
        emitWarning("摄像头视频写入失败：\(detail)。\(outcome)屏幕录制继续。", interrupted: true)
    }

    @objc private func sessionWasInterrupted(_ note: Notification) {
        emitWarning("摄像头采集暂时中断。", interrupted: true)
    }

    @objc private func sessionInterruptionEnded(_ note: Notification) {
        queue.async { [weak self] in
            self?.attemptRecovery(reason: "系统中断结束")
        }
    }

    @objc private func sessionRuntimeError(_ note: Notification) {
        let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
        let detail = error?.localizedDescription ?? "采集设备不可用"
        emitWarning("摄像头发生错误：\(detail)", interrupted: true)
        queue.async { [weak self] in self?.attemptRecovery(reason: detail) }
    }

    private func checkDelivery() {
        guard !isStopped, !hasWriterFailed else { return }
        if let writer, writer.status == .failed {
            let detail = writer.error?.localizedDescription ?? "摄像头编码器在采集中失败"
            if hasStarted { markWriterFailed(detail) } else { retryInitialWriter(detail) }
            return
        }
        if let device, !device.isConnected {
            emitWarning("摄像头设备已断开。", interrupted: true)
            return
        }
        let now = MonotonicClock.nowNs()
        guard hasStarted, let lastSampleNs else {
            // Camera may be warming up while the screen commits its
            // first frame. Do not call this a missing camera until a screen anchor exists.
            guard screenFirstPTS != nil else { return }
            if let captureStartedNs, now >= captureStartedNs, now - captureStartedNs >= 5_000_000_000 {
                emitWarning("摄像头启动后 5 秒仍没有收到画面；请检查权限、设备占用或连接。", interrupted: true)
                let startupGraceNs: UInt64 = 12_000_000_000
                if now - captureStartedNs >= startupGraceNs, pendingFirstSample == nil {
                    attemptRecovery(reason: "启动后没有收到可编码的首帧")
                } else if pendingFirstSample != nil, now - captureStartedNs >= startupGraceNs {
                    retryInitialWriter("摄像头编码器等待首帧超时")
                }
            }
            return
        }
        if now >= lastSampleNs, now - lastSampleNs >= 2_000_000_000 {
            emitWarning("超过 2 秒没有收到摄像头画面。", interrupted: true)
            attemptRecovery(reason: "视频帧超时")
        } else if recoveryAttempts > 0 {
            attemptRecovery(reason: "设备重新连接")
        }
    }

    private func attemptRecovery(reason: String) {
        guard !isStopped, !hasWriterFailed, pendingRecovery == nil else { return }
        let now = MonotonicClock.nowNs()
        guard now >= recoveryNotBeforeNs else { return }
        guard let delay = CaptureCameraRecoveryPolicy.delaySeconds(after: recoveryAttempts + 1) else {
            emitWarning("摄像头连续恢复失败，最近原因：\(reason)。保留已录画面，屏幕录制继续。", interrupted: true)
            return
        }
        recoveryAttempts += 1
        let delayNs = UInt64(delay * 1_000_000_000)
        recoveryNotBeforeNs = now &+ delayNs &+ 10_000_000_000
        let retry = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingRecovery = nil
            guard !isStopped, !hasWriterFailed else { return }
            guard let device, device.isConnected else {
                emitWarning("摄像头仍未连接，保留已录画面。", interrupted: true)
                return
            }
            if session.isRunning { session.stopRunning() }
            session.startRunning()
        }
        pendingRecovery = retry
        queue.asyncAfter(deadline: .now() + delay, execute: retry)
    }

    private func emitWarning(_ message: String, interrupted: Bool) {
        stateLock.lock()
        guard self.isInterrupted != interrupted || self.lastWarningMessage != message else {
            stateLock.unlock()
            return
        }
        self.isInterrupted = interrupted
        self.lastWarningMessage = message
        stateLock.unlock()
        warning(RecordCameraWarningMessage(message: message, interrupted: interrupted))
    }

    private func emitRecoveredIfNeeded() {
        stateLock.lock()
        let wasInterrupted = isInterrupted
        stateLock.unlock()
        if wasInterrupted {
            emitWarning("摄像头画面已恢复。", interrupted: false)
        }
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
