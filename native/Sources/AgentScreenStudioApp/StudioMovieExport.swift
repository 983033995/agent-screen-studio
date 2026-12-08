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
        guard let session = StudioSessionLoader.loadSingleSession(at: sessionDir),
              session.rawVideoURL.resolvingSymlinksInPath().standardizedFileURL != destination.resolvingSymlinksInPath().standardizedFileURL else {
            throw CaptureBridgeError.processFailed("成片路径与原片冲突，已保留原片。")
        }
        let started = ContinuousClock.now
        let result: StudioClipExportResult
        if let audioTracks = session.manifest.audioTracks, !audioTracks.isEmpty {
            let enabledTracks = audioTracks
                .filter { !options.mutedAudioSources.contains($0.source) }
                .sorted { $0.index < $1.index }
            if enabledTracks.isEmpty {
                // Preserve the user's intentional video-only export; do not fall back
                // to the mixed audio in the first FFmpeg pass.
                result = try await StudioClipExporter.exportEditedMP4(
                    sourceURL: passURL, audioOverrideURL: session.rawVideoURL, draft: draft,
                    fps: Double(options.fps), destinationURL: destination, audioTracks: audioTracks,
                    mutedAudioSources: Set(audioTracks.map(\.source))
                )
            } else {
                var laneFiles: [(url: URL, source: StudioAudioSource)] = []
                let videoURL = sessionDir.appendingPathComponent(".camera-video-\(UUID().uuidString).mp4")
                defer {
                    try? FileManager.default.removeItem(at: videoURL)
                    laneFiles.forEach { try? FileManager.default.removeItem(at: $0.url) }
                }
                let videoResult = try await StudioClipExporter.exportEditedMP4(
                    sourceURL: passURL, audioOverrideURL: session.rawVideoURL, draft: draft,
                    fps: Double(options.fps), destinationURL: videoURL, audioTracks: audioTracks,
                    mutedAudioSources: Set(audioTracks.map(\.source))
                )
                for track in enabledTracks {
                    let file = sessionDir.appendingPathComponent(".camera-audio-\(track.source.rawValue)-\(UUID().uuidString).m4a")
                    let muted = Set(audioTracks.map(\.source))
                        .subtracting([track.source])
                        .union(options.mutedAudioSources)
                    try await StudioClipExporter.exportEditedAudioTrack(
                        sourceURL: passURL, audioOverrideURL: session.rawVideoURL, draft: draft,
                        fps: Double(options.fps), audioTracks: audioTracks, mutedAudioSources: muted,
                        destinationURL: file
                    )
                    laneFiles.append((file, track.source))
                }
                try await Self.muxIndependentAudioLanes(
                    laneFiles, videoURL: videoURL, ffmpegURL: ffmpegURL,
                    sessionDir: sessionDir, destination: destination
                )
                result = StudioClipExportResult(
                    outputURL: destination,
                    durationMs: videoResult.durationMs,
                    hasAudio: true,
                    clipCount: videoResult.clipCount
                )
            }
        } else {
            // Older sessions have no audio source map. Keep the existing mixed-audio path.
            result = try await StudioClipExporter.exportEditedMP4(sourceURL: passURL, draft: draft,
                fps: Double(options.fps), destinationURL: destination)
        }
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

    private static func muxIndependentAudioLanes(
        _ lanes: [(url: URL, source: StudioAudioSource)],
        videoURL: URL,
        ffmpegURL: URL?,
        sessionDir: URL,
        destination: URL
    ) async throws {
        guard let ffmpegURL else {
            throw CaptureBridgeError.binaryNotFound("缺少 FFmpeg，无法封装独立声音轨。")
        }
        guard !lanes.isEmpty else { return }

        let temporaryURL = sessionDir.appendingPathComponent(".camera-final-\(UUID().uuidString).mp4")
        defer { try? FileManager.default.removeItem(at: temporaryURL) }

        var args = ["-hide_banner", "-loglevel", "error", "-y", "-i", videoURL.path]
        for lane in lanes {
            args.append(contentsOf: ["-i", lane.url.path])
        }
        args.append(contentsOf: ["-map", "0:v:0"])
        for index in lanes.indices {
            args.append(contentsOf: ["-map", "\(index + 1):a:0"])
        }
        args.append(contentsOf: ["-map_metadata", "0", "-c:v", "copy", "-c:a", "copy", "-movflags", "+faststart"])
        for (index, lane) in lanes.enumerated() {
            let label = lane.source.label
            args.append(contentsOf: ["-metadata:s:a:\(index)", "title=\(label)"])
            args.append(contentsOf: ["-metadata:s:a:\(index)", "handler_name=\(lane.source.rawValue)"])
            args.append(contentsOf: ["-disposition:a:\(index)", index == 0 ? "default" : "0"])
        }
        args.append(contentsOf: ["-f", "mp4", temporaryURL.path])
        let remuxArguments = args

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            DispatchQueue.global(qos: .userInitiated).async {
                let process = Process()
                process.executableURL = ffmpegURL
                process.currentDirectoryURL = sessionDir
                process.arguments = remuxArguments
                let stderr = Pipe()
                process.standardOutput = Pipe()
                process.standardError = stderr
                do {
                    try process.run()
                } catch {
                    continuation.resume(throwing: CaptureBridgeError.processFailed("启动独立音轨封装失败：\(error.localizedDescription)"))
                    return
                }
                let errorText = String(data: stderr.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                process.waitUntilExit()
                guard process.terminationStatus == 0 else {
                    continuation.resume(throwing: CaptureBridgeError.processFailed(
                        "独立音轨封装失败 (exit \(process.terminationStatus))：\(errorText)"
                    ))
                    return
                }
                continuation.resume()
            }
        }

        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: temporaryURL.path) else {
            throw CaptureBridgeError.processFailed("独立音轨封装结束但未生成 MP4 文件。")
        }
        if FileManager.default.fileExists(atPath: destination.path) {
            _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporaryURL)
        } else {
            try FileManager.default.moveItem(at: temporaryURL, to: destination)
        }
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
