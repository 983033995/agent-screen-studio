import CoreGraphics
import CoreMedia
import CoreVideo
import Darwin
import Foundation

enum CameraPreviewPublisherSelfTest {
    static func run() async throws {
        let root = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let name = "AgentScreenStudio-camera-preview-\(UUID().uuidString)"
        let directory = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: directory) }

        let publisher = try CameraPreviewPublisher(directoryPath: directory.path) { _ in
            // Synthetic preview runs without a capture device; no UI warning is expected.
        }
        let buffer = try syntheticSampleBuffer()
        publisher.submit(buffer)

        let latest = directory.appendingPathComponent("latest.jpg")
        let deadline = DispatchTime.now().uptimeNanoseconds + 3_000_000_000
        while !FileManager.default.fileExists(atPath: latest.path),
              DispatchTime.now().uptimeNanoseconds < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard let data = try? Data(contentsOf: latest), data.count > 100,
              data.starts(with: [0xff, 0xd8, 0xff]) else {
            publisher.stop()
            throw CaptureEngineError.captureFailed("Synthetic camera frame was not atomically published as a JPEG")
        }

        publisher.stop()
        guard !FileManager.default.fileExists(atPath: latest.path),
              (try FileManager.default.contentsOfDirectory(atPath: directory.path)).isEmpty else {
            throw CaptureEngineError.captureFailed("Stopping the publisher must remove only its latest JPEG")
        }

        let occupied = root.appendingPathComponent("AgentScreenStudio-camera-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: occupied,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        defer { try? FileManager.default.removeItem(at: occupied) }
        try Data([1]).write(to: occupied.appendingPathComponent("unexpected"))
        let rejectedOccupiedDirectory: Bool
        do {
            _ = try CameraPreviewPublisher(directoryPath: occupied.path) { _ in }
            rejectedOccupiedDirectory = false
        } catch {
            rejectedOccupiedDirectory = true
        }
        guard rejectedOccupiedDirectory else {
            throw CaptureEngineError.captureFailed("Publisher must reject a non-empty preview directory")
        }
    }

    private static func syntheticSampleBuffer() throws -> CMSampleBuffer {
        var pixelBuffer: CVPixelBuffer?
        let attributes = [
            kCVPixelBufferCGImageCompatibilityKey as String: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as CFDictionary,
        ] as CFDictionary
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, 160, 120, kCVPixelFormatType_32BGRA, attributes, &pixelBuffer
        ) == kCVReturnSuccess, let pixelBuffer else {
            throw CaptureEngineError.captureFailed("Could not create synthetic camera pixel buffer")
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(pixelBuffer) else {
            throw CaptureEngineError.captureFailed("Synthetic camera pixel buffer has no base address")
        }
        let rowBytes = CVPixelBufferGetBytesPerRow(pixelBuffer)
        for y in 0..<120 {
            let row = base.advanced(by: y * rowBytes).assumingMemoryBound(to: UInt8.self)
            for x in 0..<160 {
                row[x * 4] = 40
                row[x * 4 + 1] = 100
                row[x * 4 + 2] = 220
                row[x * 4 + 3] = 255
            }
        }

        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format
        ) == noErr, let format else {
            throw CaptureEngineError.captureFailed("Could not create a synthetic camera format description")
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: .zero,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr, let sample else {
            throw CaptureEngineError.captureFailed("Could not create a synthetic camera sample buffer")
        }
        return sample
    }
}
