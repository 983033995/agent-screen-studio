import Foundation

/// Keep all camera moves, click positions and privacy masks on the uncut source clock.
/// Only compositions needing AVFoundation effects require a second encoding pass.
enum StudioMovieExport {
    static func render(nodeURL: URL, exportScriptURL: URL, ffmpegURL: URL?, sessionDir: URL,
                       options: StudioExportOptions, draft: StudioClipDraft?) async throws -> StudioExportResponse {
        guard let draft, draft.hasVideoCompositionEffects || draft.clips.contains(where: { !(0.5...2.0).contains($0.clampedSpeed) }) else {
            return try await CaptureBridge.runExportPipeline(nodeURL: nodeURL, exportScriptURL: exportScriptURL,
                ffmpegURL: ffmpegURL, sessionDir: sessionDir, options: options)
        }
        var sourceOptions = options
        sourceOptions.sourceRanges = nil
        sourceOptions.autoTrimIdle = false
        sourceOptions.idleSpeedup = 1
        sourceOptions.trimStartMs = nil
        sourceOptions.trimEndMs = nil
        let name = "camera-pass-\(UUID().uuidString).mp4"
        let passURL = sessionDir.appendingPathComponent(name)
        defer { try? FileManager.default.removeItem(at: passURL) }
        var response = try await CaptureBridge.runExportPipeline(nodeURL: nodeURL, exportScriptURL: exportScriptURL,
            ffmpegURL: ffmpegURL, sessionDir: sessionDir, options: sourceOptions, outputName: name)
        let destination = sessionDir.appendingPathComponent("screen-edited.mp4")
        // A nonstandard source filename must never be replaced by the final movie.
        guard let manifest = try JSONSerialization.jsonObject(with: Data(contentsOf: sessionDir.appendingPathComponent("manifest.json"))) as? [String: Any],
              let media = manifest["mediaPath"] as? String,
              sessionDir.appendingPathComponent(media).resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL else {
            throw CaptureBridgeError.processFailed("成片路径与原片冲突，已保留原片。")
        }
        let started = ContinuousClock.now
        let result = try await StudioClipExporter.exportEditedMP4(sourceURL: passURL, draft: draft,
            fps: Double(options.fps), destinationURL: destination)
        let elapsed = started.duration(to: .now).components
        response.encodingMs = (response.encodingMs ?? 0) + Int(elapsed.seconds) * 1000 + Int(elapsed.attoseconds / 1_000_000_000_000_000)
        response.encodedVideoPath = result.outputURL.path
        response.editedDurationMs = Int64(result.durationMs)

        // v1 has no overlapping transitions; report the native project's actual placements as v2.
        if let path = response.timelineProjectPath {
            let clips: [[String: Any]] = draft.timelinePlacements().map { p in
                ["id": p.clip.id.uuidString, "sourceStartMs": p.clip.startMs, "sourceEndMs": p.clip.endMs,
                 "speed": p.clip.clampedSpeed, "kind": "manual", "outputStartMs": p.outputStartMs,
                 "outputEndMs": p.outputEndMs, "transitionOut": p.clip.transitionOut.kind.rawValue]
            }
            let project: [String: Any] = ["schemaVersion": 2, "sessionId": response.sessionId ?? sessionDir.lastPathComponent,
                "sourceDurationMs": draft.durationMs, "outputDurationMs": result.durationMs, "clips": clips,
                "editDraft": "edit-draft.json", "sourcePassRecipe": "ffmpeg-recipe.json"]
            try JSONSerialization.data(withJSONObject: project, options: [.sortedKeys]).write(to: URL(fileURLWithPath: path), options: .atomic)
        }
        return response
    }

    static func copyExistingEdit(in sessionDir: URL, to destination: URL) async throws {
        guard let source = StudioSessionLoader.loadSingleSession(at: sessionDir)?.editedCopyURL else {
            throw CaptureBridgeError.processFailed("成片缺失或脱敏状态无法确认，请从剪辑器重新导出。")
        }
        try await copyMovie(source, to: destination, sessionDir: sessionDir)
    }

    static func copyMovie(_ source: URL, to destination: URL, sessionDir: URL) async throws {
        let dir = sessionDir.resolvingSymlinksInPath().standardizedFileURL.path + "/"
        let dest = destination.resolvingSymlinksInPath().standardizedFileURL
        guard !dest.path.hasPrefix(dir), dest.pathExtension.lowercased() == "mp4" else {
            throw CaptureBridgeError.processFailed("请在会话目录外选择 .mp4 副本路径，以保留原片和草稿。")
        }
        let fm = FileManager.default
        let tmp = dest.deletingLastPathComponent().appendingPathComponent(".studio-copy-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: tmp) }
        try fm.copyItem(at: source, to: tmp)
        if fm.fileExists(atPath: dest.path) { _ = try fm.replaceItemAt(dest, withItemAt: tmp) }
        else { try fm.moveItem(at: tmp, to: dest) }
    }
}
