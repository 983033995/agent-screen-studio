import AVFoundation
import CoreImage
import CoreMedia
import Foundation
import Darwin

/// Publishes a small latest-only JPEG for the desktop UI. It observes samples
/// from the same AVCapture session that writes camera.mov; it never opens a device.
final class CameraPreviewPublisher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "agent.screen.studio.camera.preview", qos: .utility)
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let lock = NSLock()
    private var inFlight = false
    private var stopped = false
    private var lastEnqueuedNs: UInt64 = 0
    private var failureReported = false
    private var directoryFD: Int32 = -1
    private var isClosed = false
    private var disableReported = false
    private let warning: @Sendable (RecordCameraPreviewWarningMessage) -> Void
    private let maxDimension = 384
    private let minimumIntervalNs: UInt64 = 200_000_000

    init(directoryPath: String, warning: @escaping @Sendable (RecordCameraPreviewWarningMessage) -> Void) throws {
        let path = URL(fileURLWithPath: directoryPath, isDirectory: true).standardizedFileURL.path
        let temporaryRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .resolvingSymlinksInPath().standardizedFileURL.path
        let directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        let name = directoryURL.lastPathComponent
        let prefix = "AgentScreenStudio-camera-preview-"
        guard directoryURL.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL.path == temporaryRoot,
              name.hasPrefix(prefix),
              UUID(uuidString: String(name.dropFirst(prefix.count))) != nil else {
            throw CaptureEngineError.invalidArgument("--camera-preview-dir must be a dedicated UUID directory directly inside the system temporary directory")
        }
        var info = stat()
        guard lstat(path, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR,
              info.st_uid == geteuid(), (info.st_mode & 0o777) == 0o700 else {
            throw CaptureEngineError.invalidArgument("--camera-preview-dir must be an existing non-symlink directory with mode 0700 owned by the current user")
        }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
        guard fd >= 0 else { throw CaptureEngineError.invalidArgument("Could not safely open --camera-preview-dir") }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_dev == info.st_dev, opened.st_ino == info.st_ino,
              opened.st_uid == geteuid(), (opened.st_mode & 0o777) == 0o700 else {
            _ = close(fd)
            throw CaptureEngineError.invalidArgument("--camera-preview-dir changed while it was opened")
        }
        guard Self.isEmptyDirectory(fd: fd) else {
            _ = close(fd)
            throw CaptureEngineError.invalidArgument("--camera-preview-dir must be a new empty directory")
        }
        self.directoryFD = fd
        self.warning = warning
    }

    /// Drop work while encoding or when the 5fps cadence has not elapsed.
    /// Capturing the CMSampleBuffer in the submitted closure retains it until
    /// this latest-only job has completed, with no unbounded queue.
    func submit(_ sampleBuffer: CMSampleBuffer) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else {
            reportFailure("Camera preview sample has no pixel buffer")
            return
        }
        submit(CIImage(cvPixelBuffer: pixelBuffer))
    }

    /// Shared pixel publisher used by capture samples and no-device synthetic tests.
    func submit(_ source: CIImage) {
        let now = DispatchTime.now().uptimeNanoseconds
        lock.lock()
        guard !stopped, !inFlight, now >= lastEnqueuedNs, now - lastEnqueuedNs >= minimumIntervalNs else {
            lock.unlock()
            return
        }
        inFlight = true
        lastEnqueuedNs = now
        lock.unlock()

        queue.async { [weak self] in
            guard let self else { return }
            defer {
                self.lock.lock()
                self.inFlight = false
                self.lock.unlock()
            }
            do {
                let extent = source.extent
                guard extent.width > 0, extent.height > 0 else {
                    throw CaptureEngineError.captureFailed("Camera preview sample has invalid dimensions")
                }
                let scale = min(1.0, Double(maxDimension) / max(extent.width, extent.height))
                let rendered = source
                    .transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                    .cropped(to: CGRect(x: 0, y: 0, width: floor(extent.width * scale), height: floor(extent.height * scale)))
                guard let data = self.context.jpegRepresentation(
                    of: rendered,
                    colorSpace: CGColorSpaceCreateDeviceRGB(),
                    options: [:]
                ), !data.isEmpty else {
                    throw CaptureEngineError.captureFailed("Could not encode a camera preview frame")
                }
                try self.replaceLatest(data)
            } catch {
                self.reportFailure(error.localizedDescription)
            }
        }
    }

    /// Stop accepting frames and remove the last frame so the UI can go blank.
    /// The app owns and removes the temporary directory.
    func stop(clearLatest: Bool = true) {
        lock.lock()
        let shouldClose = !isClosed
        isClosed = true
        stopped = true
        let fd = directoryFD
        directoryFD = -1
        lock.unlock()
        queue.sync {}
        guard shouldClose, fd >= 0 else { return }
        if clearLatest { _ = unlinkat(fd, "latest.jpg", 0) }
        _ = close(fd)
    }

    /// Fail closed when the caller cannot prove that captured system content
    /// excludes sensitive recorder controls or floating preview panels.
    func disable() {
        lock.lock()
        let shouldReport = !disableReported && !stopped
        disableReported = true
        stopped = true
        let fd = directoryFD
        directoryFD = -1
        let shouldClose = !isClosed
        isClosed = true
        lock.unlock()
        queue.sync {}
        if shouldClose, fd >= 0 {
            _ = unlinkat(fd, "latest.jpg", 0)
            _ = close(fd)
        }
        if shouldReport {
            warning(RecordCameraPreviewWarningMessage(
                message: "为避免预览窗口进入录屏画面，本次已关闭实时摄像头预览；摄像头录制轨道仍会保存。"
            ))
        }
    }

    private func replaceLatest(_ data: Data) throws {
        lock.lock()
        let shouldWrite = !stopped && directoryFD >= 0
        let fd = directoryFD
        lock.unlock()
        guard shouldWrite else { return }

        let tempName = ".latest.jpg.tmp"
        let fileFD = openat(fd, tempName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(0o600))
        guard fileFD >= 0 else {
            throw CaptureEngineError.captureFailed("Could not create the temporary camera preview frame")
        }
        var shouldClose = true
        defer {
            if shouldClose { _ = close(fileFD) }
            _ = unlinkat(fd, tempName, 0)
        }
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { throw CaptureEngineError.captureFailed("Empty camera preview frame") }
            var offset = 0
            while offset < raw.count {
                let count = write(fileFD, base.advanced(by: offset), raw.count - offset)
                if count < 0 {
                    if errno == EINTR { continue }
                    throw CaptureEngineError.captureFailed("Could not write camera preview frame")
                }
                offset += count
            }
        }
        _ = close(fileFD)
        shouldClose = false
        guard renameat(fd, tempName, fd, "latest.jpg") == 0 else {
            throw CaptureEngineError.captureFailed("Could not publish camera preview frame")
        }
    }

    private func reportFailure(_ message: String) {
        lock.lock()
        guard !failureReported, !stopped else {
            lock.unlock()
            return
        }
        failureReported = true
        lock.unlock()
        warning(RecordCameraPreviewWarningMessage(message: "摄像头实时预览暂不可用：\(message)"))
    }

    private static func isEmptyDirectory(fd: Int32) -> Bool {
        let duplicate = dup(fd)
        guard duplicate >= 0, let stream = fdopendir(duplicate) else {
            if duplicate >= 0 { _ = close(duplicate) }
            return false
        }
        defer { closedir(stream) }
        while let entry = readdir(stream) {
            let name = withUnsafePointer(to: entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX)) { String(cString: $0) }
            }
            if name != "." && name != ".." { return false }
        }
        return true
    }
}
