import AVFoundation
import CoreGraphics
import CoreMedia
import Foundation

struct StudioClipLoadedMedia: Equatable, Sendable {
    let url: URL
    let mediaDurationMs: Int
    let nominalFps: Double
    let naturalSize: CGSize
    let hasAudio: Bool
}

struct StudioClipCompositionOutput: @unchecked Sendable {
    let composition: AVMutableComposition
    let videoComposition: AVVideoComposition?
    let audioMix: AVAudioMix?
    let durationMs: Int
    let hasAudio: Bool
    let renderSize: CGSize
    let fps: Double
}

private final class CancellableAVAssetBox: @unchecked Sendable {
    let asset: AVURLAsset

    init(url: URL) {
        self.asset = AVURLAsset(
            url: url,
            options: [AVURLAssetPreferPreciseDurationAndTimingKey: true]
        )
    }

    func cancel() {
        asset.cancelLoading()
    }
}

private struct PlacedCompositionSegment {
    let clipIndex: Int
    let clip: StudioClipItem
    let videoTrackID: CMPersistentTrackID
    let startCM: CMTime
    let endCM: CMTime
    let fadeInCM: CMTime
    let fadeOutCM: CMTime
}

private struct PlacedAudioLane {
    let source: AVAssetTrack
    let available: CMTimeRange
    let origin: CMTime
    let main: AVMutableCompositionTrack
    let overlap: AVMutableCompositionTrack?
    let mainParameters: AVMutableAudioMixInputParameters
    let overlapParameters: AVMutableAudioMixInputParameters?
}

enum StudioClipMediaLoader {
    private static let compositionTimescale: CMTimeScale = 60_000

    static func loadMediaMetadata(url: URL, fallbackFps: Int) async throws -> StudioClipLoadedMedia {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CaptureBridgeError.processFailed("找不到原始录屏文件：\(url.lastPathComponent)")
        }

        let box = CancellableAVAssetBox(url: url)
        return try await withTaskCancellationHandler {
            let asset = box.asset
            let (isPlayable, assetDuration, _) = try await asset.load(.isPlayable, .duration, .tracks)
            try Task.checkCancellation()
            guard isPlayable else {
                throw CaptureBridgeError.processFailed("原片格式无法播放，或媒体文件尚未写入完整。")
            }

            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            try Task.checkCancellation()
            guard let videoTrack = videoTracks.first else {
                throw CaptureBridgeError.processFailed("原片没有可播放的视频轨道。")
            }

            let (videoRange, rawSize, transform, rawFps) = try await videoTrack.load(
                .timeRange,
                .naturalSize,
                .preferredTransform,
                .nominalFrameRate
            )
            try Task.checkCancellation()

            let durationSec = max(
                videoRange.duration.seconds.isFinite ? videoRange.duration.seconds : 0,
                assetDuration.seconds.isFinite ? assetDuration.seconds : 0
            )
            guard durationSec > 0 else {
                throw CaptureBridgeError.processFailed("原片视频时长为 0，无法加载时间轴。")
            }

            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            try Task.checkCancellation()
            var hasPlayableAudio = false
            if let audioTrack = audioTracks.first {
                let audioRange = try await audioTrack.load(.timeRange)
                hasPlayableAudio = audioRange.duration > .zero
            }

            let transformed = rawSize.applying(transform)
            let naturalSize = CGSize(
                width: max(2, abs(transformed.width).rounded()),
                height: max(2, abs(transformed.height).rounded())
            )
            let sanitizedFps: Double
            if rawFps.isFinite && rawFps >= 1 && rawFps <= 240 {
                sanitizedFps = Double(rawFps)
            } else {
                sanitizedFps = Double(max(1, fallbackFps))
            }

            return StudioClipLoadedMedia(
                url: url,
                mediaDurationMs: max(1, Int((durationSec * 1000.0).rounded())),
                nominalFps: sanitizedFps,
                naturalSize: naturalSize,
                hasAudio: hasPlayableAudio
            )
        } onCancel: {
            box.cancel()
        }
    }

    static func prepareSourceAsset(url: URL) async throws -> sending AVURLAsset {
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CaptureBridgeError.processFailed("找不到原始录屏文件：\(url.lastPathComponent)")
        }

        let box = CancellableAVAssetBox(url: url)
        return try await withTaskCancellationHandler {
            let asset = box.asset
            let (isPlayable, _, _) = try await asset.load(.isPlayable, .duration, .tracks)
            try Task.checkCancellation()
            guard isPlayable else {
                throw CaptureBridgeError.processFailed("原片格式无法播放，或媒体文件尚未写入完整。")
            }

            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            try Task.checkCancellation()
            guard let videoTrack = videoTracks.first else {
                throw CaptureBridgeError.processFailed("原片没有可播放的视频轨道。")
            }
            _ = try await videoTrack.load(.timeRange, .preferredTransform)

            if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first {
                _ = try await audioTrack.load(.timeRange)
            }
            try Task.checkCancellation()

            return asset
        } onCancel: {
            box.cancel()
        }
    }

    static func buildStitchedComposition(
        url: URL,
        ranges: [StudioSourceRange]
    ) async throws -> sending AVMutableComposition {
        try Task.checkCancellation()
        guard !ranges.isEmpty else {
            throw CaptureBridgeError.processFailed("没有可用于拼接预览的保留片段。")
        }
        let clips = ranges.map { StudioClipItem(startMs: $0.startMs, endMs: $0.endMs) }
        let out = try await buildEditedComposition(url: url, clips: clips, fps: 30.0)
        return out.composition
    }

    static func buildEditedComposition(
        url: URL,
        audioOverrideURL: URL? = nil,
        draft: StudioClipDraft,
        fps: Double,
        audioTracks: [StudioAudioTrack]? = nil,
        mutedAudioSources: Set<StudioAudioSource> = []
    ) async throws -> StudioClipCompositionOutput {
        try await buildEditedComposition(
            url: url,
            audioOverrideURL: audioOverrideURL,
            clips: draft.clips,
            fps: fps,
            audioTracks: audioTracks,
            mutedAudioSources: mutedAudioSources
        )
    }

    static func buildEditedComposition(
        url: URL,
        audioOverrideURL: URL? = nil,
        clips: [StudioClipItem],
        fps: Double,
        audioTracks: [StudioAudioTrack]? = nil,
        mutedAudioSources: Set<StudioAudioSource> = []
    ) async throws -> StudioClipCompositionOutput {
        try Task.checkCancellation()
        guard !clips.isEmpty else {
            throw CaptureBridgeError.processFailed("没有可用于拼接预览的保留片段。")
        }
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw CaptureBridgeError.processFailed("找不到原始录屏文件：\(url.lastPathComponent)")
        }

        let box = CancellableAVAssetBox(url: url)
        let audioBox = audioOverrideURL.flatMap { override -> CancellableAVAssetBox? in
            guard FileManager.default.fileExists(atPath: override.path),
                  override.standardizedFileURL != url.standardizedFileURL else {
                return nil
            }
            return CancellableAVAssetBox(url: override)
        }
        return try await withTaskCancellationHandler {
            let asset = box.asset
            let (isPlayable, _, _) = try await asset.load(.isPlayable, .duration, .tracks)
            try Task.checkCancellation()
            guard isPlayable else {
                throw CaptureBridgeError.processFailed("原片格式无法播放，无法构建剪辑合成。")
            }

            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            try Task.checkCancellation()
            guard let sourceVideo = videoTracks.first else {
                throw CaptureBridgeError.processFailed("原片没有可播放的视频轨道。")
            }

            let (videoAvailable, rawSize, preferredTransform, rawNominalFps) = try await sourceVideo.load(
                .timeRange,
                .naturalSize,
                .preferredTransform,
                .nominalFrameRate
            )
            try Task.checkCancellation()

            let transformed = rawSize.applying(preferredTransform)
            let renderSize = CGSize(
                width: max(2, Int(abs(transformed.width).rounded())),
                height: max(2, Int(abs(transformed.height).rounded()))
            )
            let resolvedFps: Double
            if fps.isFinite && fps >= 1 && fps <= 240 {
                resolvedFps = fps
            } else if rawNominalFps.isFinite && rawNominalFps >= 1 && rawNominalFps <= 240 {
                resolvedFps = Double(rawNominalFps)
            } else {
                resolvedFps = 30.0
            }

            // During the second export pass, the visual source is the already-rendered
            // camera/mask MP4 while audio must still come from the original, separately
            // captured tracks. The manifest descriptors bind that override's track order.
            let audioAsset = audioTracks != nil ? (audioBox?.asset ?? asset) : asset
            var audioTimelineOrigin = videoAvailable.start
            if audioTracks != nil, let audioBox {
                guard let originalVideo = try await audioBox.asset.loadTracks(withMediaType: .video).first else {
                    throw CaptureBridgeError.processFailed("原片缺少视频时间基准，无法对齐录音轨。")
                }
                audioTimelineOrigin = try await originalVideo.load(.timeRange).start
            }
            let primaryAudioTracks = try await audioAsset.loadTracks(withMediaType: .audio)
            try Task.checkCancellation()
            let mutedTrackIDs: Set<CMPersistentTrackID>
            if let audioTracks {
                let bySource = try StudioPlaybackAudio.trackIDs(tracks: primaryAudioTracks, descriptors: audioTracks)
                mutedTrackIDs = Set(mutedAudioSources.compactMap { bySource[$0] })
            } else {
                mutedTrackIDs = []
            }
            var sources: [(track: AVAssetTrack, range: CMTimeRange, origin: CMTime)] = []
            for candidate in primaryAudioTracks where !mutedTrackIDs.contains(candidate.trackID) {
                let range = try await candidate.load(.timeRange)
                if range.duration > .zero {
                    sources.append((candidate, range, audioTimelineOrigin))
                }
            }
            if sources.isEmpty, audioTracks == nil, let audioBox {
                let extTracks = try await audioBox.asset.loadTracks(withMediaType: .audio)
                try Task.checkCancellation()
                if let extAudio = extTracks.first {
                    let range = try await extAudio.load(.timeRange)
                    if range.duration > .zero {
                        sources.append((extAudio, range, range.start))
                    }
                }
            }
            try Task.checkCancellation()

            // Determine whether any boundary uses an overlap transition (crossDissolve)
            let hasVideoEffects = clips.contains { !$0.colorGrade.isIdentity }
                || (0..<max(0, clips.count - 1)).contains { idx in
                    !clips[idx].transitionOut.isNone && computeEffectiveTransitionMs(clips: clips, index: idx) > 0
                }
            let hasCrossDissolve = (0..<max(0, clips.count - 1)).contains { idx in
                clips[idx].transitionOut.kind == .crossDissolve
                    && computeEffectiveTransitionMs(clips: clips, index: idx) > 0
            }

            let composition = AVMutableComposition()
            guard let compVideoA = composition.addMutableTrack(
                withMediaType: .video,
                preferredTrackID: kCMPersistentTrackID_Invalid
            ) else {
                throw CaptureBridgeError.processFailed("无法创建视频拼接轨道。")
            }
            compVideoA.preferredTransform = preferredTransform

            let compVideoB: AVMutableCompositionTrack?
            if hasCrossDissolve {
                guard let b = composition.addMutableTrack(
                    withMediaType: .video,
                    preferredTrackID: kCMPersistentTrackID_Invalid
                ) else {
                    throw CaptureBridgeError.processFailed("无法创建转场视频轨道。")
                }
                b.preferredTransform = preferredTransform
                compVideoB = b
            } else {
                compVideoB = nil
            }

            func addAudioTrack() throws -> AVMutableCompositionTrack {
                guard let track = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else {
                    throw CaptureBridgeError.processFailed("无法创建声音拼接轨道。")
                }
                return track
            }
            let audioLanes = try sources.map { source in
                let main = try addAudioTrack()
                let overlap = hasCrossDissolve ? try addAudioTrack() : nil
                return PlacedAudioLane(source: source.track, available: source.range, origin: source.origin,
                    main: main, overlap: overlap, mainParameters: AVMutableAudioMixInputParameters(track: main),
                    overlapParameters: overlap.map { AVMutableAudioMixInputParameters(track: $0) })
            }

            var preparedClips: [(clip: StudioClipItem, rawRange: CMTimeRange, targetDuration: CMTime)] = []
            preparedClips.reserveCapacity(clips.count)
            for clip in clips {
                try Task.checkCancellation()
                let clipStart = CMTime(value: Int64(clip.startMs), timescale: 1000)
                let clipEnd = CMTime(value: Int64(clip.endMs), timescale: 1000)
                let clampedStart = max(videoAvailable.start, videoAvailable.start + clipStart)
                let clampedEnd = min(videoAvailable.start + clipEnd, videoAvailable.end)
                guard clampedEnd > clampedStart else {
                    throw CaptureBridgeError.processFailed("剪辑区间超出原片的实际媒体范围。")
                }
                let rawVideoRange = CMTimeRange(start: clampedStart, end: clampedEnd)
                let speed = clip.clampedSpeed
                let targetDurationCM: CMTime
                if abs(speed - 1.0) < 0.001 {
                    targetDurationCM = CMTimeConvertScale(rawVideoRange.duration, timescale: compositionTimescale, method: .roundHalfAwayFromZero)
                } else {
                    let ticks = max(1, Int64((rawVideoRange.duration.seconds / speed * Double(compositionTimescale)).rounded()))
                    targetDurationCM = CMTime(value: ticks, timescale: compositionTimescale)
                }
                preparedClips.append((clip, rawVideoRange, targetDurationCM))
            }

            var placedSegments: [PlacedCompositionSegment] = []
            placedSegments.reserveCapacity(preparedClips.count)

            var cursorCM = CMTime.zero
            var prevOverlapOutCM = CMTime.zero
            var prevTransitionKind: StudioClipTransitionKind = .none

            for idx in preparedClips.indices {
                try Task.checkCancellation()
                let entry = preparedClips[idx]
                let clip = entry.clip
                let rawVideoRange = entry.rawRange
                let clampedStart = rawVideoRange.start
                let clampedEnd = rawVideoRange.end
                let speed = clip.clampedSpeed
                let targetDurationCM = entry.targetDuration

                let overlapInCM: CMTime
                if idx > 0 && prevTransitionKind == .crossDissolve {
                    overlapInCM = prevOverlapOutCM
                } else {
                    overlapInCM = .zero
                }

                let fadeInCM: CMTime
                if idx > 0 && prevTransitionKind == .fadeToBlack && prevOverlapOutCM > .zero {
                    fadeInCM = CMTime(value: max(1, prevOverlapOutCM.value / 2), timescale: compositionTimescale)
                } else {
                    fadeInCM = .zero
                }

                let nextTransMs = idx + 1 < preparedClips.count ? computeEffectiveTransitionMs(clips: clips, index: idx) : 0
                let nextTransKind = idx + 1 < preparedClips.count ? clip.transitionOut.kind : .none
                let nextOutCM: CMTime
                if nextTransMs > 0, idx + 1 < preparedClips.count {
                    let rawNextTicks = Int64((Double(nextTransMs) / 1000.0 * Double(compositionTimescale)).rounded())
                    let maxThis = Int64(floor(Double(targetDurationCM.value) * 0.4))
                    let maxNext = Int64(floor(Double(preparedClips[idx + 1].targetDuration.value) * 0.4))
                    let bounded = min(rawNextTicks, maxThis, maxNext)
                    nextOutCM = bounded >= 2400 ? CMTime(value: bounded, timescale: compositionTimescale) : .zero
                } else {
                    nextOutCM = .zero
                }

                let fadeOutCM: CMTime
                if nextTransKind == .fadeToBlack && nextOutCM > .zero {
                    fadeOutCM = CMTime(value: max(1, nextOutCM.value / 2), timescale: compositionTimescale)
                } else {
                    fadeOutCM = .zero
                }

                let outputStartCM = max(.zero, cursorCM - overlapInCM)
                let outputEndCM = outputStartCM + targetDurationCM
                cursorCM = outputEndCM

                let useB = hasCrossDissolve && (idx % 2 == 1)
                let videoTrack = (useB ? compVideoB : nil) ?? compVideoA

                try videoTrack.insertTimeRange(rawVideoRange, of: sourceVideo, at: outputStartCM)
                if abs(speed - 1.0) >= 0.001 {
                    videoTrack.scaleTimeRange(
                        CMTimeRange(start: outputStartCM, duration: rawVideoRange.duration),
                        toDuration: targetDurationCM
                    )
                }

                for lane in audioLanes {
                    let sourceAudio = lane.source
                    let audioAvailable = lane.available
                    let audioTrack = (useB ? lane.overlap : nil) ?? lane.main
                    let audioParams = (useB ? lane.overlapParameters : nil) ?? lane.mainParameters
                    let targetAudioStart = lane.origin + (clampedStart - videoAvailable.start)
                    let targetAudioEnd = lane.origin + (clampedEnd - videoAvailable.start)
                    let audioStart = max(targetAudioStart, audioAvailable.start)
                    let audioEnd = min(targetAudioEnd, audioAvailable.end)
                    if audioEnd > audioStart {
                        let rawOffset = audioStart - targetAudioStart
                        let rawAudioRange = CMTimeRange(start: audioStart, end: audioEnd)
                        if abs(speed - 1.0) < 0.001 {
                            try audioTrack.insertTimeRange(rawAudioRange, of: sourceAudio, at: outputStartCM + rawOffset)
                        } else {
                            let scaledOffsetTicks = max(0, Int64((rawOffset.seconds / speed * Double(compositionTimescale)).rounded()))
                            let scaledOffset = CMTime(value: scaledOffsetTicks, timescale: compositionTimescale)
                            let scaledAudioTicks = max(1, Int64((rawAudioRange.duration.seconds / speed * Double(compositionTimescale)).rounded()))
                            let maxRemainingTicks = max(1, targetDurationCM.value - scaledOffset.value)
                            let scaledAudioDuration = CMTime(value: min(scaledAudioTicks, maxRemainingTicks), timescale: compositionTimescale)
                            let insertAt = outputStartCM + scaledOffset
                            try audioTrack.insertTimeRange(rawAudioRange, of: sourceAudio, at: insertAt)
                            audioTrack.scaleTimeRange(
                                CMTimeRange(start: insertAt, duration: rawAudioRange.duration),
                                toDuration: scaledAudioDuration
                            )
                        }
                    }

                    do {
                        if overlapInCM > .zero {
                            audioParams.setVolumeRamp(
                                fromStartVolume: 0.0,
                                toEndVolume: 1.0,
                                timeRange: CMTimeRange(start: outputStartCM, duration: overlapInCM)
                            )
                        } else if fadeInCM > .zero {
                            audioParams.setVolumeRamp(
                                fromStartVolume: 0.0,
                                toEndVolume: 1.0,
                                timeRange: CMTimeRange(start: outputStartCM, duration: fadeInCM)
                            )
                        } else {
                            audioParams.setVolume(1.0, at: outputStartCM)
                        }

                        if nextTransKind == .crossDissolve && nextOutCM > .zero {
                            audioParams.setVolumeRamp(
                                fromStartVolume: 1.0,
                                toEndVolume: 0.0,
                                timeRange: CMTimeRange(start: outputEndCM - nextOutCM, duration: nextOutCM)
                            )
                        } else if fadeOutCM > .zero {
                            audioParams.setVolumeRamp(
                                fromStartVolume: 1.0,
                                toEndVolume: 0.0,
                                timeRange: CMTimeRange(start: outputEndCM - fadeOutCM, duration: fadeOutCM)
                            )
                        }
                    }
                }

                placedSegments.append(
                    PlacedCompositionSegment(
                        clipIndex: idx,
                        clip: clip,
                        videoTrackID: videoTrack.trackID,
                        startCM: outputStartCM,
                        endCM: outputEndCM,
                        fadeInCM: fadeInCM,
                        fadeOutCM: fadeOutCM
                    )
                )

                prevOverlapOutCM = nextOutCM
                prevTransitionKind = nextTransKind
            }

            let totalDurationCM = placedSegments.last?.endCM ?? .zero
            let durationMs = max(0, Int((totalDurationCM.seconds * 1000.0).rounded()))

            let videoComposition: AVVideoComposition?
            if hasVideoEffects && totalDurationCM > .zero {
                videoComposition = buildVideoComposition(
                    segments: placedSegments,
                    totalDuration: totalDurationCM,
                    preferredTransform: preferredTransform,
                    renderSize: renderSize,
                    fps: resolvedFps
                )
            } else {
                videoComposition = nil
            }

            let audioMix: AVAudioMix?
            let activeAudioParams = audioLanes.flatMap { [$0.mainParameters, $0.overlapParameters].compactMap { $0 } }
            if !activeAudioParams.isEmpty && (hasVideoEffects || audioLanes.count > 1) {
                let mix = AVMutableAudioMix()
                mix.inputParameters = activeAudioParams
                audioMix = mix
            } else {
                audioMix = nil
            }

            try Task.checkCancellation()
            return StudioClipCompositionOutput(
                composition: composition,
                videoComposition: videoComposition,
                audioMix: audioMix,
                durationMs: durationMs,
                hasAudio: !audioLanes.isEmpty,
                renderSize: renderSize,
                fps: resolvedFps
            )
        } onCancel: {
            box.cancel()
            audioBox?.cancel()
        }
    }

    private static func computeEffectiveTransitionMs(clips: [StudioClipItem], index: Int) -> Int {
        guard index >= 0, index + 1 < clips.count else { return 0 }
        let trans = clips[index].transitionOut
        guard !trans.isNone else { return 0 }
        let curOut = clips[index].outputDurationMs
        let nextOut = clips[index + 1].outputDurationMs
        let cap = min(Int(floor(Double(curOut) * 0.4)), Int(floor(Double(nextOut) * 0.4)))
        guard cap >= 40 else { return 0 }
        return min(trans.durationMs, cap)
    }

    private static func buildVideoComposition(
        segments: [PlacedCompositionSegment],
        totalDuration: CMTime,
        preferredTransform: CGAffineTransform,
        renderSize: CGSize,
        fps: Double
    ) -> AVVideoComposition {
        var boundaries: [CMTime] = [.zero, totalDuration]
        for seg in segments {
            boundaries.append(seg.startCM)
            boundaries.append(seg.endCM)
            if seg.fadeInCM > .zero {
                boundaries.append(seg.startCM + seg.fadeInCM)
            }
            if seg.fadeOutCM > .zero {
                boundaries.append(seg.endCM - seg.fadeOutCM)
            }
        }

        let sortedPoints = boundaries
            .map { CMTimeConvertScale($0, timescale: compositionTimescale, method: .roundHalfAwayFromZero) }
            .filter { $0 >= .zero && $0 <= totalDuration }
            .sorted { $0.value < $1.value }

        var uniquePoints: [CMTime] = []
        for pt in sortedPoints {
            if let last = uniquePoints.last, pt.value <= last.value {
                continue
            }
            uniquePoints.append(pt)
        }

        var instructions: [StudioClipCompositionInstruction] = []
        for i in 0..<max(0, uniquePoints.count - 1) {
            let t0 = uniquePoints[i]
            let t1 = uniquePoints[i + 1]
            let slice = CMTimeRange(start: t0, end: t1)
            let mid = CMTime(value: t0.value + max(1, (t1.value - t0.value) / 2), timescale: compositionTimescale)

            let active = segments.filter { $0.startCM <= mid && mid < $0.endCM }
            if active.count >= 2 {
                let outgoing = active[0]
                let incoming = active[1]
                let overlapWindow = CMTimeRange(start: incoming.startCM, end: outgoing.endCM)
                instructions.append(
                    StudioClipCompositionInstruction(
                        timeRange: slice,
                        primaryTrackID: outgoing.videoTrackID,
                        primaryColorGrade: outgoing.clip.colorGrade,
                        primaryTransform: preferredTransform,
                        secondaryTrackID: incoming.videoTrackID,
                        secondaryColorGrade: incoming.clip.colorGrade,
                        secondaryTransform: preferredTransform,
                        transitionPhase: .crossDissolve,
                        transitionWindow: overlapWindow,
                        renderSize: renderSize
                    )
                )
            } else if let primary = active.first {
                let phase: StudioClipTransitionPhase
                let window: CMTimeRange?
                if primary.fadeOutCM > .zero && mid >= primary.endCM - primary.fadeOutCM {
                    phase = .fadeOutToBlack
                    window = CMTimeRange(start: primary.endCM - primary.fadeOutCM, end: primary.endCM)
                } else if primary.fadeInCM > .zero && mid < primary.startCM + primary.fadeInCM {
                    phase = .fadeInFromBlack
                    window = CMTimeRange(start: primary.startCM, end: primary.startCM + primary.fadeInCM)
                } else {
                    phase = .none
                    window = nil
                }
                instructions.append(
                    StudioClipCompositionInstruction(
                        timeRange: slice,
                        primaryTrackID: primary.videoTrackID,
                        primaryColorGrade: primary.clip.colorGrade,
                        primaryTransform: preferredTransform,
                        transitionPhase: phase,
                        transitionWindow: window,
                        renderSize: renderSize
                    )
                )
            } else {
                instructions.append(
                    StudioClipCompositionInstruction(
                        timeRange: slice,
                        primaryTrackID: kCMPersistentTrackID_Invalid,
                        primaryColorGrade: .identity,
                        primaryTransform: .identity,
                        transitionPhase: .none,
                        renderSize: renderSize
                    )
                )
            }
        }

        let videoComp = AVMutableVideoComposition()
        videoComp.customVideoCompositorClass = StudioClipVideoCompositor.self
        videoComp.renderSize = renderSize
        let frameTimescale = Int32(max(1, min(240, Int(fps.rounded()))))
        videoComp.frameDuration = CMTime(value: 1, timescale: frameTimescale)
        videoComp.instructions = instructions
        return videoComp
    }
}

enum StudioClipTimeFormatter {
    static func timecode(ms rawMs: Int) -> String {
        let ms = max(0, rawMs)
        let hours = ms / 3_600_000
        let minutes = (ms % 3_600_000) / 60_000
        let seconds = (ms % 60_000) / 1000
        let millis = ms % 1000
        if hours > 0 {
            return String(format: "%d:%02d:%02d.%03d", hours, minutes, seconds, millis)
        }
        return String(format: "%02d:%02d.%03d", minutes, seconds, millis)
    }

    static func compactSeconds(ms rawMs: Int) -> String {
        let ms = max(0, rawMs)
        return String(format: "%.2fs", Double(ms) / 1000.0)
    }

    static func speedLabel(_ speed: Double) -> String {
        let rounded = (speed * 100.0).rounded() / 100.0
        if abs(rounded - rounded.rounded()) < 0.01 {
            return String(format: "%.0f×", rounded)
        }
        if abs(rounded * 10 - (rounded * 10).rounded()) < 0.05 {
            return String(format: "%.1f×", rounded)
        }
        return String(format: "%.2f×", rounded)
    }

    static func rulerLabel(ms rawMs: Int, majorStepMs: Int) -> String {
        let ms = max(0, rawMs)
        if majorStepMs < 1000 {
            let tenths = ms % 1000
            let totalSec = ms / 1000
            let mins = totalSec / 60
            let secs = totalSec % 60
            if mins > 0 {
                return String(format: "%d:%02d.%01d", mins, secs, tenths / 100)
            }
            return String(format: "%d.%01ds", secs, tenths / 100)
        }
        let hours = ms / 3_600_000
        let mins = (ms % 3_600_000) / 60_000
        let secs = (ms % 60_000) / 1000
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, mins, secs)
        }
        return String(format: "%d:%02d", mins, secs)
    }
}

struct StudioClipRulerTick: Identifiable, Equatable, Sendable {
    let ms: Int
    let isMajor: Bool
    let label: String?

    var id: String { "\(isMajor ? "M" : "m")_\(ms)" }
}

enum StudioClipRulerLayout {
    private static let majorStepCandidatesMs = [
        100, 200, 500,
        1_000, 2_000, 5_000, 10_000, 15_000, 30_000,
        60_000, 120_000, 300_000, 600_000, 1_800_000, 3_600_000
    ]

    static func ticks(
        durationMs: Int,
        totalWidth: CGFloat,
        visibleMsRange: ClosedRange<Int>? = nil
    ) -> [StudioClipRulerTick] {
        guard durationMs > 0, totalWidth > 1 else { return [] }
        let minMajorSpacingPx: CGFloat = 72
        let majorMs = majorStepCandidatesMs.first { step in
            (CGFloat(step) / CGFloat(durationMs)) * totalWidth >= minMajorSpacingPx
        } ?? majorStepCandidatesMs.last!

        let minorSubdivisions = majorMs % 5 == 0 ? 5 : (majorMs % 4 == 0 ? 4 : 2)
        let minorMs = max(1, majorMs / minorSubdivisions)

        let rawStart = visibleMsRange?.lowerBound ?? 0
        let rawEnd = visibleMsRange?.upperBound ?? durationMs
        let startMs = max(0, (rawStart / majorMs) * majorMs)
        let endMs = min(durationMs, rawEnd)

        var ticks: [StudioClipRulerTick] = []
        ticks.reserveCapacity(80)

        var current = startMs
        var safety = 0
        while current <= endMs && safety < 2000 {
            safety += 1
            let isMajor = current % majorMs == 0
            ticks.append(
                StudioClipRulerTick(
                    ms: current,
                    isMajor: isMajor,
                    label: isMajor ? StudioClipTimeFormatter.rulerLabel(ms: current, majorStepMs: majorMs) : nil
                )
            )
            current += minorMs
        }
        return ticks
    }
}

enum StudioClipScrubAction: Equatable, Sendable {
    case none
    case seekCoarse(targetPlayerMs: Int, requestId: UInt64)
    case seekExact(targetPlayerMs: Int, requestId: UInt64)
}

struct StudioClipScrubState: Equatable, Sendable {
    var isScrubbing: Bool = false
    var isSeekInFlight: Bool = false
    var activeRequestId: UInt64 = 0
    var lastSeekTimeNs: UInt64 = 0
    var lastDispatchedPlayerMs: Int?
    var pendingPlayerMs: Int?
    let coalesceIntervalNs: UInt64

    init(coalesceIntervalNs: UInt64 = 90_000_000) {
        self.coalesceIntervalNs = coalesceIntervalNs
    }

    mutating func beginScrub() {
        isScrubbing = true
        pendingPlayerMs = nil
    }

    mutating func updateScrub(playerMs: Int, nowNs: UInt64) -> StudioClipScrubAction {
        pendingPlayerMs = playerMs
        guard !isSeekInFlight,
              lastSeekTimeNs == 0 || nowNs >= lastSeekTimeNs + coalesceIntervalNs else {
            return .none
        }
        activeRequestId &+= 1
        isSeekInFlight = true
        lastSeekTimeNs = nowNs
        lastDispatchedPlayerMs = playerMs
        return .seekCoarse(targetPlayerMs: playerMs, requestId: activeRequestId)
    }

    mutating func endScrub(playerMs: Int, nowNs: UInt64) -> StudioClipScrubAction {
        isScrubbing = false
        pendingPlayerMs = nil
        activeRequestId &+= 1
        isSeekInFlight = true
        lastSeekTimeNs = nowNs
        lastDispatchedPlayerMs = playerMs
        return .seekExact(targetPlayerMs: playerMs, requestId: activeRequestId)
    }

    mutating func completeSeek(requestId: UInt64, nowNs: UInt64) -> StudioClipScrubAction {
        guard requestId == activeRequestId else {
            return .none
        }
        isSeekInFlight = false
        guard isScrubbing,
              let pending = pendingPlayerMs,
              pending != lastDispatchedPlayerMs,
              nowNs >= lastSeekTimeNs + coalesceIntervalNs else {
            return .none
        }
        activeRequestId &+= 1
        isSeekInFlight = true
        lastSeekTimeNs = nowNs
        lastDispatchedPlayerMs = pending
        return .seekCoarse(targetPlayerMs: pending, requestId: activeRequestId)
    }

    mutating func issueExactSeek(playerMs: Int, nowNs: UInt64) -> StudioClipScrubAction {
        isScrubbing = false
        pendingPlayerMs = nil
        activeRequestId &+= 1
        isSeekInFlight = true
        lastSeekTimeNs = nowNs
        lastDispatchedPlayerMs = playerMs
        return .seekExact(targetPlayerMs: playerMs, requestId: activeRequestId)
    }

    mutating func reset() {
        activeRequestId &+= 1
        isScrubbing = false
        isSeekInFlight = false
        pendingPlayerMs = nil
        lastDispatchedPlayerMs = nil
    }
}
