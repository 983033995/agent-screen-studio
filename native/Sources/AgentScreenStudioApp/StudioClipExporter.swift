import AVFoundation
import Foundation

struct StudioClipExportResult: Equatable, Sendable {
    let outputURL: URL
    let durationMs: Int
    let hasAudio: Bool
    let clipCount: Int
}

private final class SendableExportSessionBox: @unchecked Sendable {
    let session: AVAssetExportSession

    init(session: AVAssetExportSession) {
        self.session = session
    }

    func cancel() {
        session.cancelExport()
    }
}

enum StudioClipExporter {
    static func exportEditedMP4(
        sourceURL: URL,
        audioOverrideURL: URL? = nil,
        draft: StudioClipDraft,
        fps: Double,
        destinationURL: URL,
        onProgress: (@MainActor @Sendable (Double) -> Void)? = nil
    ) async throws -> StudioClipExportResult {
        try Task.checkCancellation()

        let composed = try await StudioClipMediaLoader.buildEditedComposition(
            url: sourceURL,
            audioOverrideURL: audioOverrideURL,
            draft: draft,
            fps: fps
        )
        try Task.checkCancellation()

        let parentDir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)

        let tempURL = parentDir.appendingPathComponent(".\(destinationURL.lastPathComponent).tmp-\(UUID().uuidString).mp4")
        try? FileManager.default.removeItem(at: tempURL)

        let presetName = AVAssetExportPresetHighestQuality
        guard let exportSession = AVAssetExportSession(asset: composed.composition, presetName: presetName) else {
            throw CaptureBridgeError.processFailed("无法初始化原生 MP4 导出会话。")
        }
        guard exportSession.supportedFileTypes.contains(.mp4) else {
            throw CaptureBridgeError.processFailed("当前合成轨道不支持导出 MP4 格式。")
        }

        exportSession.outputURL = tempURL
        exportSession.outputFileType = .mp4
        exportSession.shouldOptimizeForNetworkUse = true
        exportSession.audioTimePitchAlgorithm = .timeDomain
        if let videoComposition = composed.videoComposition {
            exportSession.videoComposition = videoComposition
        }
        if let audioMix = composed.audioMix {
            exportSession.audioMix = audioMix
        }

        let box = SendableExportSessionBox(session: exportSession)
        let progressTask = Task { @MainActor in
            while !Task.isCancelled {
                onProgress?(Double(box.session.progress))
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
        defer { progressTask.cancel() }

        do {
            try await withTaskCancellationHandler {
                try await exportSession.export(to: tempURL, as: .mp4)
            } onCancel: {
                box.cancel()
            }
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: tempURL)
            throw CancellationError()
        } catch {
            try? FileManager.default.removeItem(at: tempURL)
            throw CaptureBridgeError.processFailed("导出剪辑成片失败：\(error.localizedDescription)")
        }

        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: tempURL.path) else {
            throw CaptureBridgeError.processFailed("导出结束但未生成 MP4 输出文件。")
        }

        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        }

        if let onProgress {
            await onProgress(1.0)
        }

        return StudioClipExportResult(
            outputURL: destinationURL,
            durationMs: composed.durationMs,
            hasAudio: composed.hasAudio,
            clipCount: draft.clips.count
        )
    }
}
