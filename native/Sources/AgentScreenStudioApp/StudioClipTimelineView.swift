import AVFoundation
import AppKit
import CoreMedia
import SwiftUI

// MARK: - Adaptive Timeline Palette (Light & Dark Charcoal)

enum StudioClipPalette {
    static let audioBarFill = Color.studioDynamic(light: .init(0.74, 0.87, 0.83), dark: .init(0.14, 0.36, 0.34))
    static let audioBarStroke = StudioTheme.accent
    static let canvasBg = StudioDesign.windowBg
    static let surfaceBg = StudioDesign.panelBg
    static let trackRecessBg = StudioDesign.trackRecess
    static let clipFill = Color.studioDynamic(
        light: StudioColorRGBA(0.867, 0.890, 0.925),
        dark: StudioColorRGBA(0.145, 0.165, 0.192)
    )
    static let clipSelectedFill = Color.studioDynamic(
        light: StudioColorRGBA(0.824, 0.863, 0.914),
        dark: StudioColorRGBA(0.165, 0.188, 0.220)
    )
    static let zoomBlockBg = StudioDesign.zoomBlockBg
    static let hairline = StudioDesign.hairline
    static let textPrimary = StudioDesign.textPrimary
    static let textSecondary = StudioDesign.textSecondary
    static let textMuted = StudioDesign.textMuted
    static let tealAccent = StudioDesign.clipAmber
    static let amberInk = StudioDesign.clipAmber
    static let amberSelection = StudioDesign.clipAmberFill
    static let dangerRed = StudioDesign.destructiveText
    static let actionBlue = StudioDesign.actionBlue
}

// MARK: - Asynchronous Filmstrip Thumbnail Sampler

@MainActor
final class StudioClipFilmstripLoader: ObservableObject {
    @Published private(set) var frames: [NSImage] = []
    private var loadTask: Task<Void, Never>?
    private var loadedKey: String?

    deinit {
        loadTask?.cancel()
    }

    func load(url: URL?, durationMs: Int, sampleCount: Int = 12) {
        guard let url, durationMs > 0 else {
            cancel()
            loadedKey = nil
            frames = []
            return
        }
        let key = "\(url.path)|\(durationMs)|\(sampleCount)"
        if loadedKey == key {
            return
        }
        loadedKey = key
        cancel()

        loadTask = Task { [weak self] in
            let cgImages = await Self.extractSamples(url: url, durationMs: durationMs, count: sampleCount)
            guard !Task.isCancelled, let self, self.loadedKey == key else { return }
            self.frames = cgImages.map { cg in
                NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            }
        }
    }

    func cancel() {
        loadTask?.cancel()
        loadTask = nil
    }

    private final class CancellableImageGeneratorBox: @unchecked Sendable {
        let generator: AVAssetImageGenerator

        init(url: URL) {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 180, height: 108)
            let tolerance = CMTime(value: 250, timescale: 1000)
            gen.requestedTimeToleranceBefore = tolerance
            gen.requestedTimeToleranceAfter = tolerance
            self.generator = gen
        }

        func cancel() {
            generator.cancelAllCGImageGeneration()
        }
    }

    private nonisolated static func extractSamples(url: URL, durationMs: Int, count: Int) async -> [CGImage] {
        guard FileManager.default.fileExists(atPath: url.path), durationMs > 0, count > 0 else {
            return []
        }
        let box = CancellableImageGeneratorBox(url: url)

        return await withTaskCancellationHandler {
            var results: [CGImage] = []
            results.reserveCapacity(count)
            for idx in 0..<count {
                if Task.isCancelled { break }
                let ratio = (Double(idx) + 0.5) / Double(count)
                let ms = max(0, min(durationMs - 1, Int((Double(durationMs) * ratio).rounded())))
                let time = CMTime(value: Int64(ms), timescale: 1000)
                if let sample = try? await box.generator.image(at: time) {
                    results.append(sample.image)
                }
            }
            return results
        } onCancel: {
            box.cancel()
        }
    }
}

// MARK: - Multi-Track Editroom Clip, Audio & Camera Keyframe Timeline

@MainActor
private final class TimelineGestureState: ObservableObject {
    var isTimelineDragging = false
    @Published var isDraggingInHandle = false
    @Published var isDraggingOutHandle = false
    @Published var draggingReorderClipIndex: Int? = nil
    @Published var targetReorderIndex: Int? = nil
    @Published var editingTransitionAfterIndex: Int? = nil
}

struct StudioClipTimelineView: View {
    @ObservedObject var store: StudioClipEditorStore
    var zoomSegments: [StudioZoomSegment] = []
    var rawVideoURL: URL? = nil
    var onSelectZoomSegment: ((StudioZoomSegment) -> Void)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @StateObject private var gestureState = TimelineGestureState()
    @StateObject private var filmstripLoader = StudioClipFilmstripLoader()

    private let labelGutterWidth: CGFloat = 58
    private let horizontalPadding: CGFloat = 12
    private let rulerHeight: CGFloat = 24
    private let videoLaneHeight: CGFloat = 50
    private let laneSpacing: CGFloat = 6
    private let audioLaneHeight: CGFloat = 22
    private let zoomLaneHeight: CGFloat = 30
    private let handleGutterHeight: CGFloat = 16

    private var totalSurfaceHeight: CGFloat {
        rulerHeight + videoLaneHeight + laneSpacing + audioLaneHeight + laneSpacing + zoomLaneHeight + handleGutterHeight
    }

    private var audioRowTopY: CGFloat {
        rulerHeight + videoLaneHeight + laneSpacing
    }

    private var zoomRowTopY: CGFloat {
        audioRowTopY + audioLaneHeight + laneSpacing
    }

    private var activeTimelineDurationMs: Int {
        store.previewStitched ? max(1, store.draft.keptDurationMs) : store.draft.durationMs
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            headerBar

            HStack(alignment: .top, spacing: 8) {
                trackLabelGutter

                GeometryReader { outerGeo in
                    let viewportWidth = max(240, outerGeo.size.width)
                    let baseTrackWidth = max(120, viewportWidth - horizontalPadding * 2)
                    let trackWidth = baseTrackWidth * store.timelineZoom
                    let totalCanvasWidth = trackWidth + horizontalPadding * 2

                    ScrollView(.horizontal, showsIndicators: store.timelineZoom > 1.01) {
                        ZStack(alignment: .topLeading) {
                            timelineSurface(trackWidth: trackWidth)
                                .frame(width: totalCanvasWidth, height: totalSurfaceHeight)

                            if store.draft.durationMs > 0 {
                                if !store.previewStitched {
                                    inOutMarkerHandles(trackWidth: trackWidth)
                                }
                                if store.previewStitched {
                                    reorderDropIndicator(trackWidth: trackWidth)
                                }
                                playheadOverlay(trackWidth: trackWidth)
                            }
                        }
                        .frame(width: totalCanvasWidth, height: totalSurfaceHeight)
                        .contentShape(Rectangle())
                        .gesture(timelineScrubGesture(trackWidth: trackWidth))
                    }
                }
                .frame(height: totalSurfaceHeight + (store.timelineZoom > 1.01 ? 10 : 0))
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("视频、音轨与运镜多轨时间轴")
                .accessibilityValue(accessibilitySummary)
                .accessibilityAdjustableAction { direction in
                    switch direction {
                    case .increment:
                        store.stepFrames(5)
                    case .decrement:
                        store.stepFrames(-5)
                    @unknown default:
                        break
                    }
                }
            }

            if store.draft.clips.count > 1 || store.draft.hasEditroomV2Edits {
                clipSegmentChips
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(StudioClipPalette.surfaceBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(StudioClipPalette.hairline, lineWidth: 1)
        )
        .task(id: "\(rawVideoURL?.path ?? "")|\(store.draft.durationMs)") {
            filmstripLoader.load(url: rawVideoURL, durationMs: store.draft.durationMs, sampleCount: 14)
        }
        .onDisappear {
            filmstripLoader.cancel()
        }
    }

    private var trackLabelGutter: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear
                .frame(height: rulerHeight)

            HStack(spacing: 5) {
                Image(systemName: "film")
                    .font(.system(size: 11, weight: .medium))
                Text("视频")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(StudioClipPalette.textSecondary)
            .frame(height: videoLaneHeight, alignment: .center)

            Color.clear
                .frame(height: laneSpacing)

            HStack(spacing: 5) {
                Image(systemName: store.loadedMedia?.hasAudio == true ? "waveform" : "speaker.slash")
                    .font(.system(size: 10.5, weight: .medium))
                Text("音频")
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(store.loadedMedia?.hasAudio == true ? StudioClipPalette.audioBarStroke : StudioDesign.textMuted)
            .frame(height: audioLaneHeight, alignment: .center)

            Color.clear
                .frame(height: laneSpacing)

            HStack(spacing: 5) {
                Image(systemName: "video")
                    .font(.system(size: 11, weight: .medium))
                Text("运镜")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(StudioClipPalette.textSecondary)
            .frame(height: zoomLaneHeight, alignment: .center)
        }
        .frame(width: labelGutterWidth, alignment: .leading)
    }

    private var headerBar: some View {
        HStack(spacing: 8) {
            Text(store.previewStitched ? "序列成片" : "原片时间轴")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(store.previewStitched ? StudioDesign.actionBlue : StudioClipPalette.textSecondary)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(
                        store.previewStitched
                            ? StudioDesign.actionBlue.opacity(0.16)
                            : Color.white.opacity(0.07)
                    )
                )

            Text("\(store.draft.clips.count) 段 · \(StudioClipTimeFormatter.compactSeconds(ms: store.draft.keptDurationMs))")
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .monospacedDigit()
                .foregroundStyle(StudioClipPalette.textSecondary)

            if store.draft.cutDurationMs > 0 {
                Text("已删 \(StudioClipTimeFormatter.compactSeconds(ms: store.draft.cutDurationMs))")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(StudioClipPalette.amberInk)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(StudioClipPalette.amberSelection.opacity(0.16)))
            }

            if let idx = store.selectedClipIndex, store.draft.clips.indices.contains(idx) {
                let clip = store.draft.clips[idx]
                Button {
                    store.selectClip(at: nil)
                } label: {
                    HStack(spacing: 4) {
                        Text("已选 #\(idx + 1) (\(StudioClipTimeFormatter.compactSeconds(ms: clip.outputDurationMs)))")
                        if clip.hasSpeedChange {
                            Text(StudioClipTimeFormatter.speedLabel(clip.clampedSpeed))
                                .foregroundStyle(StudioDesign.actionBlue)
                        }
                        Image(systemName: "xmark")
                            .font(.system(size: 9))
                    }
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(StudioClipPalette.amberInk)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(StudioClipPalette.amberSelection.opacity(0.16)))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("取消选中片段 #\(idx + 1)")
                .help("点击取消选择该片段")
            }

            Spacer()

            HStack(spacing: 4) {
                Button {
                    store.adjustZoom(by: 0.5)
                } label: {
                    Image(systemName: "minus.magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(store.timelineZoom <= 1.01)
                .accessibilityLabel("缩小时间轴")
                .help("缩小时间轴刻度")

                Button {
                    store.resetZoom()
                } label: {
                    Text(store.timelineZoom <= 1.01 ? "适配" : "\(Int(store.timelineZoom))×")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .frame(minWidth: 30)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(store.timelineZoom <= 1.01)
                .accessibilityLabel("重置时间轴缩放")
                .help("重置为完整视图")

                Button {
                    store.adjustZoom(by: 2.0)
                } label: {
                    Image(systemName: "plus.magnifyingglass")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(store.timelineZoom >= 8.0)
                .accessibilityLabel("放大时间轴")
                .help("放大时间轴以精细定位")
            }
        }
    }

    @ViewBuilder
    private func timelineSurface(trackWidth: CGFloat) -> some View {
        let sourceDurationMs = store.draft.durationMs
        if sourceDurationMs <= 0 {
            Text("暂无可用的视频时长")
                .font(.caption)
                .foregroundStyle(StudioClipPalette.textSecondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if store.previewStitched {
            sequenceTimelineSurface(trackWidth: trackWidth)
        } else {
            sourceTimelineSurface(trackWidth: trackWidth, durationMs: sourceDurationMs)
        }
    }

    @ViewBuilder
    private func sourceTimelineSurface(trackWidth: CGFloat, durationMs: Int) -> some View {
        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                drawRuler(in: &context, size: size, trackWidth: trackWidth, durationMs: durationMs)
                drawCutHatchBackground(in: &context, trackWidth: trackWidth)
                drawAudioLaneBackground(in: &context, trackWidth: trackWidth)
                drawZoomLaneBackground(in: &context, trackWidth: trackWidth)
            }
            .allowsHitTesting(false)

            ForEach(Array(store.draft.clips.enumerated()), id: \.element.id) { index, clip in
                sourceClipBlock(index: index, clip: clip, trackWidth: trackWidth, durationMs: durationMs)
            }

            if store.loadedMedia?.hasAudio == true {
                ForEach(Array(store.draft.clips.enumerated()), id: \.element.id) { index, clip in
                    sourceAudioClipBar(index: index, clip: clip, trackWidth: trackWidth, durationMs: durationMs)
                }
            } else {
                noAudioLaneHint(trackWidth: trackWidth)
            }

            if let range = store.selectionRange {
                let startX = horizontalPadding + xOffset(forMs: range.lowerBound, trackWidth: trackWidth, durationMs: durationMs)
                let endX = horizontalPadding + xOffset(forMs: range.upperBound, trackWidth: trackWidth, durationMs: durationMs)
                let width = max(2, endX - startX)
                Rectangle()
                    .fill(StudioClipPalette.amberSelection.opacity(0.20))
                    .overlay(alignment: .top) {
                        Rectangle().fill(StudioClipPalette.amberSelection).frame(height: 2)
                    }
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(StudioClipPalette.amberSelection).frame(height: 2)
                    }
                    .frame(width: width, height: videoLaneHeight)
                    .offset(x: startX, y: rulerHeight)
                    .allowsHitTesting(false)
            }

            if zoomSegments.isEmpty {
                noZoomLaneHint(trackWidth: trackWidth)
            } else {
                ForEach(zoomSegments) { seg in
                    zoomSegmentBlock(
                        id: seg.id,
                        startMs: seg.startMs,
                        endMs: seg.endMs,
                        peakScale: seg.peakScale,
                        reason: seg.reason,
                        points: seg.points,
                        trackWidth: trackWidth,
                        axisDurationMs: durationMs,
                        seekAction: {
                            store.seekExact(toSourceMs: Double(seg.startMs))
                            onSelectZoomSegment?(seg)
                        }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private func sequenceTimelineSurface(trackWidth: CGFloat) -> some View {
        let placements = store.draft.timelinePlacements()
        let totalOutMs = max(1, placements.last?.outputEndMs ?? store.draft.keptDurationMs)

        ZStack(alignment: .topLeading) {
            Canvas { context, size in
                drawRuler(in: &context, size: size, trackWidth: trackWidth, durationMs: totalOutMs)
                drawSequenceLaneBackground(in: &context, trackWidth: trackWidth)
                drawAudioLaneBackground(in: &context, trackWidth: trackWidth)
                drawZoomLaneBackground(in: &context, trackWidth: trackWidth)
            }
            .allowsHitTesting(false)

            ForEach(placements) { placement in
                sequenceClipBlock(
                    placement: placement,
                    allPlacements: placements,
                    trackWidth: trackWidth,
                    totalOutMs: totalOutMs
                )
            }

            if store.loadedMedia?.hasAudio == true {
                ForEach(placements) { placement in
                    sequenceAudioClipBar(
                        placement: placement,
                        trackWidth: trackWidth,
                        totalOutMs: totalOutMs
                    )
                }
            } else {
                noAudioLaneHint(trackWidth: trackWidth)
            }

            // Transition boundary badges between adjacent clips
            ForEach(0..<max(0, placements.count - 1), id: \.self) { idx in
                let cur = placements[idx]
                let next = placements[idx + 1]
                let boundaryOutMs = cur.overlapOutMs > 0
                    ? (next.outputStartMs + cur.outputEndMs) / 2
                    : cur.outputEndMs
                transitionBoundaryPill(
                    afterIndex: idx,
                    boundaryOutputMs: boundaryOutMs,
                    trackWidth: trackWidth,
                    totalOutMs: totalOutMs
                )
            }

            // Zoom segments remapped onto the edited output timeline
            if zoomSegments.isEmpty {
                noZoomLaneHint(trackWidth: trackWidth)
            } else {
                ForEach(zoomSegments) { seg in
                    let spans = store.draft.mapSourceSpanToOutputSpans(startMs: seg.startMs, endMs: seg.endMs)
                    ForEach(Array(spans.enumerated()), id: \.offset) { spanIdx, span in
                        zoomSegmentBlock(
                            id: "\(seg.id)_\(spanIdx)",
                            startMs: span.startOutputMs,
                            endMs: span.endOutputMs,
                            peakScale: seg.peakScale,
                            reason: seg.reason,
                            points: [],
                            trackWidth: trackWidth,
                            axisDurationMs: totalOutMs,
                            seekAction: {
                                store.seekExact(toOutputMs: Double(span.startOutputMs))
                                onSelectZoomSegment?(seg)
                            }
                        )
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func sourceClipBlock(index: Int, clip: StudioClipItem, trackWidth: CGFloat, durationMs: Int) -> some View {
        let startX = horizontalPadding + xOffset(forMs: clip.startMs, trackWidth: trackWidth, durationMs: durationMs)
        let endX = horizontalPadding + xOffset(forMs: clip.endMs, trackWidth: trackWidth, durationMs: durationMs)
        let width = max(6, endX - startX)
        let isSelected = store.selectedClipIndex == index
        let isContiguousRight = index + 1 < store.draft.clips.count && store.draft.clips[index + 1].startMs == clip.endMs
        let blockWidth = max(4, width - (isContiguousRight ? 2 : 0))
        let unselectedStroke = colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.16)

        clipVisualBlock(
            index: index,
            clip: clip,
            displayDurationMs: clip.sourceDurationMs,
            blockWidth: blockWidth,
            isSelected: isSelected,
            showReorderGrip: false,
            onReorderDragChanged: nil,
            onReorderDragEnded: nil
        )
        .offset(x: startX, y: rulerHeight + 2)
        .zIndex(isSelected ? 2 : Double(index) * 0.01)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func sequenceClipBlock(
        placement: StudioClipPlacement,
        allPlacements: [StudioClipPlacement],
        trackWidth: CGFloat,
        totalOutMs: Int
    ) -> some View {
        let idx = placement.clipIndex
        let clip = placement.clip
        let startX = horizontalPadding + xOffset(forMs: placement.outputStartMs, trackWidth: trackWidth, durationMs: totalOutMs)
        let endX = horizontalPadding + xOffset(forMs: placement.outputEndMs, trackWidth: trackWidth, durationMs: totalOutMs)
        let rawWidth = max(12, endX - startX)
        let hasGapRight = idx + 1 < allPlacements.count && placement.overlapOutMs == 0
        let blockWidth = max(8, rawWidth - (hasGapRight ? 2 : 0))
        let isSelected = store.selectedClipIndex == idx
        let isDraggingThis = gestureState.draggingReorderClipIndex == idx

        clipVisualBlock(
            index: idx,
            clip: clip,
            displayDurationMs: placement.outputDurationMs,
            blockWidth: blockWidth,
            isSelected: isSelected,
            showReorderGrip: isSelected && allPlacements.count > 1 && blockWidth >= 42,
            onReorderDragChanged: { translationX in
                gestureState.draggingReorderClipIndex = idx
                let draggedMidX = (startX + blockWidth / 2) + translationX
                let draggedOutMs = msForX(draggedMidX, trackWidth: trackWidth, durationMs: totalOutMs)
                gestureState.targetReorderIndex = targetDropIndex(forOutputMs: draggedOutMs, placements: allPlacements)
            },
            onReorderDragEnded: {
                let targetIdx = gestureState.targetReorderIndex
                gestureState.draggingReorderClipIndex = nil
                gestureState.targetReorderIndex = nil
                if let targetIdx, targetIdx != idx {
                    store.moveClip(from: idx, to: targetIdx)
                }
            }
        )
        .opacity(isDraggingThis ? 0.72 : 1.0)
        .offset(x: startX, y: rulerHeight + 2)
    }

    @ViewBuilder
    private func clipVisualBlock(
        index: Int,
        clip: StudioClipItem,
        displayDurationMs: Int,
        blockWidth: CGFloat,
        isSelected: Bool,
        showReorderGrip: Bool,
        onReorderDragChanged: ((CGFloat) -> Void)?,
        onReorderDragEnded: (() -> Void)?
    ) -> some View {
        ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isSelected ? StudioClipPalette.clipSelectedFill : StudioClipPalette.clipFill)

            if rawVideoURL != nil && !filmstripLoader.frames.isEmpty {
                filmstripSlice(clip: clip, durationMs: max(1, store.draft.durationMs), blockWidth: blockWidth)
                    .frame(width: blockWidth, height: videoLaneHeight - 4)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .opacity(isSelected ? 0.96 : 0.84)
            }

            // Subtle color-grade indicator tint along top edge when graded
            if !clip.colorGrade.isIdentity {
                Rectangle()
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.96, green: 0.65, blue: 0.28), Color(red: 0.30, green: 0.72, blue: 0.98)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(4, blockWidth - 8), height: 2.5)
                    .clipShape(Capsule())
                    .padding(.horizontal, 4)
                    .padding(.top, 2)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }

            if blockWidth >= 56 {
                HStack(spacing: 4) {
                    Text("#\(index + 1)")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    if blockWidth >= 96 {
                        Text(StudioClipTimeFormatter.compactSeconds(ms: displayDurationMs))
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    }
                    if clip.hasSpeedChange && blockWidth >= 120 {
                        Text(StudioClipTimeFormatter.speedLabel(clip.clampedSpeed))
                            .font(.system(size: 9, weight: .bold, design: .monospaced))
                            .foregroundStyle(Color(red: 0.48, green: 0.78, blue: 1.0))
                    }
                    if !clip.colorGrade.isIdentity && blockWidth >= 145 {
                        Image(systemName: "camera.filters")
                            .font(.system(size: 8.5, weight: .semibold))
                            .foregroundStyle(StudioClipPalette.amberSelection)
                    }
                }
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Capsule().fill(Color.black.opacity(0.58)))
                .padding(.leading, isSelected ? 13 : 6)
                .padding(.top, 6)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .allowsHitTesting(false)
            }

            if showReorderGrip, let onReorderDragChanged, let onReorderDragEnded {
                Image(systemName: "line.3.horizontal")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color.black.opacity(0.65)))
                    .padding(.trailing, 12)
                    .padding(.bottom, 4)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .contentShape(Rectangle())
                    .gesture(
                        DragGesture(minimumDistance: 4)
                            .onChanged { value in
                                onReorderDragChanged(value.translation.width)
                            }
                            .onEnded { _ in
                                onReorderDragEnded()
                            }
                    )
                    .help("左右拖动以调整片段顺序")
            }

            if isSelected {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(StudioClipPalette.amberSelection, lineWidth: 2)
                    .allowsHitTesting(false)

                HStack {
                    clipHandleGrip
                    Spacer()
                    clipHandleGrip
                }
                .frame(height: videoLaneHeight - 4)
                .allowsHitTesting(false)
            } else {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(Color.white.opacity(0.14), lineWidth: 1)
                    .allowsHitTesting(false)
            }
        }
        .frame(width: blockWidth, height: videoLaneHeight - 4)
    }

    @ViewBuilder
    private func transitionBoundaryPill(
        afterIndex idx: Int,
        boundaryOutputMs: Int,
        trackWidth: CGFloat,
        totalOutMs: Int
    ) -> some View {
        let clip = store.draft.clips[idx]
        let trans = clip.transitionOut
        let effectiveMs = store.draft.effectiveTransitionMs(at: idx)
        let hasTransition = !trans.isNone && effectiveMs > 0
        let x = horizontalPadding + xOffset(forMs: boundaryOutputMs, trackWidth: trackWidth, durationMs: totalOutMs)

        Button {
            gestureState.editingTransitionAfterIndex = idx
        } label: {
            ZStack {
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(hasTransition ? StudioDesign.actionBlue : StudioDesign.elevatedBg)
                    .frame(width: hasTransition ? 22 : 16, height: 18)
                    .overlay(
                        RoundedRectangle(cornerRadius: 4, style: .continuous)
                            .stroke(Color.white.opacity(hasTransition ? 0.5 : 0.22), lineWidth: 1)
                    )

                if hasTransition {
                    Text(trans.kind.shortLabel)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                } else {
                    Image(systemName: "plus")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(StudioClipPalette.textSecondary)
                }
            }
        }
        .buttonStyle(.plain)
        .position(x: x, y: rulerHeight + videoLaneHeight - 10)
        .help(
            hasTransition
                ? "\(trans.kind.title) · \(effectiveMs)ms（点击调整）"
                : "在片段 #\(idx + 1) 与 #\(idx + 2) 之间添加转场"
        )
        .popover(
            isPresented: Binding(
                get: { gestureState.editingTransitionAfterIndex == idx },
                set: { open in
                    if !open && gestureState.editingTransitionAfterIndex == idx {
                        gestureState.editingTransitionAfterIndex = nil
                    }
                }
            ),
            arrowEdge: .top
        ) {
            transitionPopoverContent(afterIndex: idx)
        }
    }

    private func transitionPopoverContent(afterIndex idx: Int) -> some View {
        let current = store.draft.clips.indices.contains(idx) ? store.draft.clips[idx].transitionOut : .none
        let maxCap = store.draft.maxTransitionDurationMs(at: idx)

        return VStack(alignment: .leading, spacing: 10) {
            Text("片段 #\(idx + 1) → #\(idx + 2) 转场")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(StudioDesign.textPrimary)

            HStack(spacing: 6) {
                ForEach(StudioClipTransitionKind.allCases) { kind in
                    let isSelected = current.kind == kind
                    Button {
                        let dur = kind == .none ? 0 : max(StudioClipTransition.minDurationMs, current.isNone ? StudioClipTransition.defaultDurationMs : current.durationMs)
                        store.setTransition(StudioClipTransition(kind: kind, durationMs: dur), afterClipAt: idx)
                    } label: {
                        Text(kind.title)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .white : StudioDesign.textSecondary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? StudioDesign.actionBlue : StudioDesign.elevatedBg)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            if current.kind != .none {
                let effective = store.draft.effectiveTransitionMs(at: idx)
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("时长")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioDesign.textSecondary)
                        Spacer()
                        Text(effective < current.durationMs ? "\(effective) ms（已按片段长度自动适配）" : "\(current.durationMs) ms")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(StudioDesign.textPrimary)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(current.durationMs) },
                            set: { val in
                                store.setTransition(
                                    StudioClipTransition(kind: current.kind, durationMs: Int(val.rounded())),
                                    afterClipAt: idx,
                                    coalesce: true
                                )
                            }
                        ),
                        in: Double(StudioClipTransition.minDurationMs)...Double(max(StudioClipTransition.minDurationMs, maxCap == 0 ? StudioClipTransition.maxDurationMs : StudioClipTransition.maxDurationMs)),
                        step: 50
                    )
                }
                if maxCap == 0 {
                    Text("相邻片段过短，无法应用转场。")
                        .font(.system(size: 10.5))
                        .foregroundStyle(StudioClipPalette.amberSelection)
                }
            }
        }
        .padding(12)
        .frame(width: 248)
        .background(StudioDesign.panelBg)
    }

    @ViewBuilder
    private func sourceAudioClipBar(index: Int, clip: StudioClipItem, trackWidth: CGFloat, durationMs: Int) -> some View {
        let startX = horizontalPadding + xOffset(forMs: clip.startMs, trackWidth: trackWidth, durationMs: durationMs)
        let endX = horizontalPadding + xOffset(forMs: clip.endMs, trackWidth: trackWidth, durationMs: durationMs)
        let width = max(4, endX - startX - 1)
        audioClipShape(width: width, speed: clip.clampedSpeed, fadeIn: false, fadeOut: false, isSelected: store.selectedClipIndex == index)
            .offset(x: startX, y: audioRowTopY + 2)
            .allowsHitTesting(false)
    }

    @ViewBuilder
    private func sequenceAudioClipBar(placement: StudioClipPlacement, trackWidth: CGFloat, totalOutMs: Int) -> some View {
        let startX = horizontalPadding + xOffset(forMs: placement.outputStartMs, trackWidth: trackWidth, durationMs: totalOutMs)
        let endX = horizontalPadding + xOffset(forMs: placement.outputEndMs, trackWidth: trackWidth, durationMs: totalOutMs)
        let width = max(4, endX - startX - (placement.overlapOutMs == 0 ? 1 : 0))
        let hasFadeIn = placement.overlapInMs > 0 || placement.fadeInMs > 0
        let hasFadeOut = placement.overlapOutMs > 0 || placement.fadeOutMs > 0

        audioClipShape(
            width: width,
            speed: placement.clip.clampedSpeed,
            fadeIn: hasFadeIn,
            fadeOut: hasFadeOut,
            isSelected: store.selectedClipIndex == placement.clipIndex
        )
        .offset(x: startX, y: audioRowTopY + 2)
        .allowsHitTesting(false)
    }

    private func audioClipShape(width: CGFloat, speed: Double, fadeIn: Bool, fadeOut: Bool, isSelected: Bool) -> some View {
        let h = audioLaneHeight - 4
        return ZStack(alignment: .leading) {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(StudioClipPalette.audioBarFill.opacity(isSelected ? 0.95 : 0.75))
                .overlay(
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .stroke(
                            isSelected ? StudioClipPalette.amberSelection.opacity(0.8) : StudioClipPalette.audioBarStroke.opacity(0.45),
                            lineWidth: 1
                        )
                )

            if fadeIn {
                HStack {
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.leading, 3)
                    Spacer()
                }
            }
            if fadeOut {
                HStack {
                    Spacer()
                    Image(systemName: "arrow.down.right")
                        .font(.system(size: 7.5, weight: .bold))
                        .foregroundStyle(.white.opacity(0.8))
                        .padding(.trailing, 3)
                }
            }
            if abs(speed - 1.0) >= 0.001 && width >= 44 {
                Text(StudioClipTimeFormatter.speedLabel(speed))
                    .font(.system(size: 8.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.white.opacity(0.9))
                    .padding(.horizontal, 4)
                    .background(Capsule().fill(Color.black.opacity(0.45)))
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        }
        .frame(width: width, height: h)
    }

    private func noAudioLaneHint(trackWidth: CGFloat) -> some View {
        Text("原片无音频轨")
            .font(.system(size: 9.5))
            .foregroundStyle(StudioDesign.textMuted)
            .frame(width: trackWidth, height: audioLaneHeight, alignment: .leading)
            .padding(.horizontal, 10)
            .offset(x: horizontalPadding, y: audioRowTopY)
            .allowsHitTesting(false)
    }

    private func noZoomLaneHint(trackWidth: CGFloat) -> some View {
        Text("无运镜分段（导出时按默认参数规划）")
            .font(.system(size: 10.5))
            .foregroundStyle(StudioDesign.textMuted)
            .frame(width: trackWidth, height: zoomLaneHeight, alignment: .leading)
            .padding(.horizontal, 10)
            .offset(x: horizontalPadding, y: zoomRowTopY)
            .allowsHitTesting(false)
    }

    private var clipHandleGrip: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .fill(StudioClipPalette.amberSelection)
                .frame(width: 8, height: videoLaneHeight - 4)
            HStack(spacing: 1.5) {
                Rectangle().fill(Color.black.opacity(0.65)).frame(width: 1, height: 12)
                Rectangle().fill(Color.black.opacity(0.65)).frame(width: 1, height: 12)
            }
        }
    }

    @ViewBuilder
    private func filmstripSlice(clip: StudioClipItem, durationMs: Int, blockWidth: CGFloat) -> some View {
        let frames = filmstripLoader.frames
        let tileCount = max(1, Int(ceil(blockWidth / 54.0)))
        HStack(spacing: 0) {
            ForEach(0..<tileCount, id: \.self) { tileIdx in
                let localRatio = (Double(tileIdx) + 0.5) / Double(tileCount)
                let ms = Double(clip.startMs) + Double(clip.sourceDurationMs) * localRatio
                let globalRatio = max(0.0, min(0.999, ms / Double(max(1, durationMs))))
                let frameIdx = min(frames.count - 1, max(0, Int(floor(globalRatio * Double(frames.count)))))
                Image(nsImage: frames[frameIdx])
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: blockWidth / CGFloat(tileCount), height: videoLaneHeight - 4)
                    .clipped()
            }
        }
    }

    @ViewBuilder
    private func zoomSegmentBlock(
        id: String,
        startMs: Int,
        endMs: Int,
        peakScale: Double,
        reason: String?,
        points: [StudioZoomPoint],
        trackWidth: CGFloat,
        axisDurationMs: Int,
        seekAction: @escaping () -> Void
    ) -> some View {
        let clampedStart = max(0, min(axisDurationMs, startMs))
        let clampedEnd = max(clampedStart, min(axisDurationMs, endMs))
        let startX = horizontalPadding + xOffset(forMs: clampedStart, trackWidth: trackWidth, durationMs: axisDurationMs)
        let endX = horizontalPadding + xOffset(forMs: clampedEnd, trackWidth: trackWidth, durationMs: axisDurationMs)
        let width = max(14, endX - startX)
        let playheadMs = store.previewStitched ? Int(store.positionOutputMs.rounded()) : Int(store.positionSourceMs.rounded())
        let isActive = playheadMs >= startMs && playheadMs <= endMs
        let blockFill = StudioDesign.zoomBlockBg
        let blockBorder = isActive ? StudioDesign.actionBlue.opacity(0.65) : StudioDesign.hairlineStrong

        return Button(action: seekAction) {
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(blockFill)
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .stroke(blockBorder, lineWidth: 1)
                    )

                if width >= 40 {
                    Text(String(format: "%.1f×", peakScale))
                        .font(.system(size: 10, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(StudioClipPalette.textPrimary)
                        .padding(.leading, 8)
                }

                ForEach(Array(points.enumerated()), id: \.offset) { _, pt in
                    let ptMs = max(clampedStart, min(clampedEnd, pt.tMs))
                    let ptGlobalX = horizontalPadding + xOffset(forMs: ptMs, trackWidth: trackWidth, durationMs: axisDurationMs)
                    let localX = max(8, min(width - 8, ptGlobalX - startX))
                    Image(systemName: "diamond")
                        .font(.system(size: 8, weight: .semibold))
                        .foregroundStyle(StudioClipPalette.textSecondary)
                        .position(x: localX, y: (zoomLaneHeight - 4) / 2)
                }
            }
            .frame(width: width, height: zoomLaneHeight - 4)
            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .offset(x: startX, y: zoomRowTopY + 2)
        .help("\(reason ?? "运镜段") · \(String(format: "%.1f×", peakScale))")
        .accessibilityLabel("运镜段 \(String(format: "%.1f", peakScale)) 倍")
    }

    @ViewBuilder
    private func reorderDropIndicator(trackWidth: CGFloat) -> some View {
        if let targetIdx = gestureState.targetReorderIndex,
           let draggingIdx = gestureState.draggingReorderClipIndex,
           targetIdx != draggingIdx {
            let placements = store.draft.timelinePlacements()
            let totalOutMs = max(1, placements.last?.outputEndMs ?? store.draft.keptDurationMs)
            if placements.indices.contains(targetIdx) {
                let targetMs = targetIdx > draggingIdx
                    ? placements[targetIdx].outputEndMs
                    : placements[targetIdx].outputStartMs
                let x = horizontalPadding + xOffset(forMs: targetMs, trackWidth: trackWidth, durationMs: totalOutMs)
                Rectangle()
                    .fill(StudioDesign.actionBlue)
                    .frame(width: 2.5, height: videoLaneHeight + 4)
                    .offset(x: x - 1.25, y: rulerHeight)
                    .allowsHitTesting(false)
            }
        }
    }

    @ViewBuilder
    private func inOutMarkerHandles(trackWidth: CGFloat) -> some View {
        let durationMs = max(1, store.draft.durationMs)
        let gutterY = zoomRowTopY + zoomLaneHeight + 1

        if let inPt = store.inPointMs {
            let x = horizontalPadding + xOffset(forMs: inPt, trackWidth: trackWidth, durationMs: durationMs)
            Group {
                Rectangle()
                    .fill(StudioClipPalette.amberSelection)
                    .frame(width: 1.5, height: videoLaneHeight)
                    .offset(x: x - 0.75, y: rulerHeight)
                    .allowsHitTesting(false)

                markerBadge(title: "入", isDragging: gestureState.isDraggingInHandle)
                    .position(x: x, y: gutterY + 7)
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                gestureState.isDraggingInHandle = true
                                let targetMs = msForX(value.location.x, trackWidth: trackWidth, durationMs: durationMs)
                                let maxIn = (store.outPointMs ?? durationMs) - 1
                                store.setInPoint(min(max(0, Int(targetMs.rounded())), max(0, maxIn)))
                            }
                            .onEnded { _ in
                                gestureState.isDraggingInHandle = false
                            }
                    )
                    .help("拖动调整选区入点 (\(StudioClipTimeFormatter.timecode(ms: inPt)))")
            }
        }

        if let outPt = store.outPointMs {
            let x = horizontalPadding + xOffset(forMs: outPt, trackWidth: trackWidth, durationMs: durationMs)
            Group {
                Rectangle()
                    .fill(StudioClipPalette.amberSelection)
                    .frame(width: 1.5, height: videoLaneHeight)
                    .offset(x: x - 0.75, y: rulerHeight)
                    .allowsHitTesting(false)

                markerBadge(title: "出", isDragging: gestureState.isDraggingOutHandle)
                    .position(x: x, y: gutterY + 7)
                    .gesture(
                        DragGesture(minimumDistance: 1)
                            .onChanged { value in
                                gestureState.isDraggingOutHandle = true
                                let targetMs = msForX(value.location.x, trackWidth: trackWidth, durationMs: durationMs)
                                let minOut = (store.inPointMs ?? 0) + 1
                                store.setOutPoint(min(durationMs, max(minOut, Int(targetMs.rounded()))))
                            }
                            .onEnded { _ in
                                gestureState.isDraggingOutHandle = false
                            }
                    )
                    .help("拖动调整选区出点 (\(StudioClipTimeFormatter.timecode(ms: outPt)))")
            }
        }
    }

    private func markerBadge(title: String, isDragging: Bool) -> some View {
        let dragFill: Color = colorScheme == .dark ? .white : StudioDesign.actionBlue
        let textInk: Color = (isDragging && colorScheme != .dark) ? .white : Color.black
        return Text(title)
            .font(.system(size: 9.5, weight: .bold))
            .foregroundStyle(textInk)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(
                Capsule()
                    .fill(isDragging ? dragFill : StudioClipPalette.amberSelection)
            )
    }

    private func playheadOverlay(trackWidth: CGFloat) -> some View {
        let axisMs = max(1, activeTimelineDurationMs)
        let currentPos = store.previewStitched ? store.positionOutputMs : store.positionSourceMs
        let x = horizontalPadding + xOffset(forDoubleMs: currentPos, trackWidth: trackWidth, durationMs: axisMs)
        let needleHeight = rulerHeight + videoLaneHeight + laneSpacing + audioLaneHeight + laneSpacing + zoomLaneHeight + 2
        let activeColor = store.isScrubbing ? StudioDesign.actionBlue : StudioDesign.textPrimary
        let needleShadow = colorScheme == .dark ? Color.black.opacity(0.55) : Color.white.opacity(0.75)

        return ZStack(alignment: .top) {
            Rectangle()
                .fill(activeColor)
                .frame(width: 1.5, height: needleHeight)
                .shadow(color: needleShadow, radius: 1, x: 0, y: 0)

            Circle()
                .fill(activeColor)
                .frame(width: 9, height: 9)
                .shadow(color: needleShadow, radius: 2, x: 0, y: 1)
                .offset(y: rulerHeight - 5)
        }
        .frame(width: 12, height: needleHeight)
        .position(x: x, y: needleHeight / 2)
        .allowsHitTesting(false)
        .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: store.isScrubbing)
    }

    private var clipSegmentChips: some View {
        let chipInactiveFill = StudioDesign.hairline
        let placements = store.draft.timelinePlacements()
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                ForEach(Array(store.draft.clips.enumerated()), id: \.element.id) { index, clip in
                    let isSelected = store.selectedClipIndex == index
                    let placement = placements.indices.contains(index) ? placements[index] : nil
                    Button {
                        store.selectClip(at: isSelected ? nil : index, seekToStart: !isSelected)
                    } label: {
                        HStack(spacing: 4) {
                            Text("#\(index + 1)")
                                .fontWeight(.bold)
                            Text(
                                store.previewStitched && placement != nil
                                    ? StudioClipTimeFormatter.compactSeconds(ms: placement!.outputDurationMs)
                                    : "\(StudioClipTimeFormatter.compactSeconds(ms: clip.startMs))–\(StudioClipTimeFormatter.compactSeconds(ms: clip.endMs))"
                            )
                            .monospacedDigit()
                            if clip.hasSpeedChange {
                                Text(StudioClipTimeFormatter.speedLabel(clip.clampedSpeed))
                                    .fontWeight(.semibold)
                                    .foregroundStyle(isSelected ? Color.black : Color(red: 0.48, green: 0.78, blue: 1.0))
                            }
                            if !clip.colorGrade.isIdentity {
                                Image(systemName: "camera.filters")
                                    .font(.system(size: 8.5))
                            }
                        }
                        .font(.caption2)
                        .foregroundStyle(isSelected ? Color.black : StudioClipPalette.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3.5)
                        .background(
                            RoundedRectangle(cornerRadius: 5, style: .continuous)
                                .fill(isSelected ? StudioClipPalette.amberSelection : chipInactiveFill)
                        )
                    }
                    .buttonStyle(.plain)
                    .contextMenu {
                        Button("选择并跳转至片段起点") {
                            store.selectClip(at: index, seekToStart: true)
                        }
                        Button("复制片段") {
                            store.selectClip(at: index)
                            store.duplicateSelectedClip()
                        }
                        .disabled(!store.canDuplicateActiveClip)
                        if index > 0 {
                            Button("向左前移") {
                                store.moveClip(from: index, to: index - 1)
                            }
                        }
                        if index + 1 < store.draft.clips.count {
                            Button("向右后移") {
                                store.moveClip(from: index, to: index + 1)
                            }
                        }
                        if clip.hasSpeedChange {
                            Button("恢复 1.0× 常速") {
                                store.setClipSpeed(1.0, forClipAt: index)
                            }
                        }
                        if !clip.colorGrade.isIdentity {
                            Button("重置调色") {
                                store.setClipColorGrade(.identity, forClipAt: index)
                            }
                        }
                        if store.draft.clips.count > 1 {
                            Divider()
                            Button("删除片段", role: .destructive) {
                                store.selectClip(at: index)
                                store.removeSelectedClip()
                            }
                        }
                    }
                    .accessibilityLabel("片段 \(index + 1)，源区间 \(StudioClipTimeFormatter.timecode(ms: clip.startMs)) 到 \(StudioClipTimeFormatter.timecode(ms: clip.endMs))")
                }
            }
        }
    }

    private func timelineScrubGesture(trackWidth: CGFloat) -> some Gesture {
        DragGesture(minimumDistance: 0)
            .onChanged { value in
                guard store.draft.durationMs > 0 else { return }
                let axisMs = activeTimelineDurationMs
                let ms = msForX(value.location.x, trackWidth: trackWidth, durationMs: axisMs)
                if !gestureState.isTimelineDragging && abs(value.translation.width) > 3 {
                    gestureState.isTimelineDragging = true
                    store.beginScrub()
                }
                if gestureState.isTimelineDragging {
                    if store.previewStitched {
                        store.scrub(toOutputMs: ms)
                    } else {
                        store.scrub(toSourceMs: ms)
                    }
                }
            }
            .onEnded { value in
                defer { gestureState.isTimelineDragging = false }
                guard store.draft.durationMs > 0 else { return }
                let axisMs = activeTimelineDurationMs
                let ms = msForX(value.location.x, trackWidth: trackWidth, durationMs: axisMs)
                if gestureState.isTimelineDragging {
                    if store.previewStitched {
                        store.endScrub(atOutputMs: ms)
                    } else {
                        store.endScrub(atSourceMs: ms)
                    }
                } else {
                    if value.location.y >= rulerHeight && value.location.y <= rulerHeight + videoLaneHeight {
                        if store.previewStitched {
                            let loc = store.draft.location(atOutputMs: Int(ms.rounded()))
                            store.selectClip(at: loc.clipIndex)
                        } else {
                            let idx = store.draft.clipIndex(atSourceMs: Int(ms.rounded()))
                            store.selectClip(at: idx)
                        }
                    }
                    if store.previewStitched {
                        store.seekExact(toOutputMs: ms)
                    } else {
                        store.seekExact(toSourceMs: ms)
                    }
                }
            }
    }

    private func targetDropIndex(forOutputMs ms: Double, placements: [StudioClipPlacement]) -> Int? {
        guard !placements.isEmpty else { return nil }
        for p in placements {
            let mid = Double(p.outputStartMs + p.outputEndMs) / 2.0
            if ms < mid {
                return p.clipIndex
            }
        }
        return placements.count - 1
    }

    private func drawRuler(
        in context: inout GraphicsContext,
        size: CGSize,
        trackWidth: CGFloat,
        durationMs: Int
    ) {
        let majorColor = colorScheme == .dark ? Color.white.opacity(0.32) : Color.black.opacity(0.28)
        let minorColor = colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.13)
        let labelColor = colorScheme == .dark ? StudioDesign.textSecondary : StudioDesign.lightTextSecondary
        let ticks = StudioClipRulerLayout.ticks(durationMs: durationMs, totalWidth: trackWidth)
        for tick in ticks {
            let x = horizontalPadding + xOffset(forMs: tick.ms, trackWidth: trackWidth, durationMs: durationMs)
            let tickHeight: CGFloat = tick.isMajor ? 7 : 4
            var path = Path()
            path.move(to: CGPoint(x: x, y: rulerHeight - tickHeight - 1))
            path.addLine(to: CGPoint(x: x, y: rulerHeight - 1))
            context.stroke(
                path,
                with: .color(tick.isMajor ? majorColor : minorColor),
                lineWidth: 1
            )

            if let label = tick.label {
                let text = Text(label)
                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                    .foregroundStyle(labelColor)
                let labelX = min(size.width - 22, max(horizontalPadding + 14, x))
                context.draw(text, at: CGPoint(x: labelX, y: 7), anchor: .center)
            }
        }
    }

    private func drawCutHatchBackground(in context: inout GraphicsContext, trackWidth: CGFloat) {
        let recessColor = colorScheme == .dark ? StudioDesign.trackRecess : StudioDesign.lightTrackRecess
        let hatchColor = colorScheme == .dark ? Color.white.opacity(0.04) : Color.black.opacity(0.055)
        let laneRect = CGRect(x: horizontalPadding, y: rulerHeight + 2, width: trackWidth, height: videoLaneHeight - 4)
        context.fill(Path(roundedRect: laneRect, cornerRadius: 6), with: .color(recessColor))
        context.drawLayer { layer in
            layer.clip(to: Path(roundedRect: laneRect, cornerRadius: 6))
            var hatch = Path()
            let spacing: CGFloat = 10
            var x = laneRect.minX - laneRect.height
            while x < laneRect.maxX {
                hatch.move(to: CGPoint(x: x, y: laneRect.maxY))
                hatch.addLine(to: CGPoint(x: x + laneRect.height, y: laneRect.minY))
                x += spacing
            }
            layer.stroke(hatch, with: .color(hatchColor), lineWidth: 1)
        }
    }

    private func drawSequenceLaneBackground(in context: inout GraphicsContext, trackWidth: CGFloat) {
        let laneRect = CGRect(x: horizontalPadding, y: rulerHeight + 2, width: trackWidth, height: videoLaneHeight - 4)
        context.fill(Path(roundedRect: laneRect, cornerRadius: 6), with: .color(StudioClipPalette.trackRecessBg))
    }

    private func drawAudioLaneBackground(in context: inout GraphicsContext, trackWidth: CGFloat) {
        let laneRect = CGRect(x: horizontalPadding, y: audioRowTopY + 2, width: trackWidth, height: audioLaneHeight - 4)
        context.fill(Path(roundedRect: laneRect, cornerRadius: 4), with: .color(StudioClipPalette.trackRecessBg))
    }

    private func drawZoomLaneBackground(in context: inout GraphicsContext, trackWidth: CGFloat) {
        let recessColor = colorScheme == .dark ? StudioDesign.trackRecess : StudioDesign.lightTrackRecess
        let laneRect = CGRect(x: horizontalPadding, y: zoomRowTopY + 2, width: trackWidth, height: zoomLaneHeight - 4)
        context.fill(Path(roundedRect: laneRect, cornerRadius: 6), with: .color(recessColor))
    }

    private func xOffset(forMs ms: Int, trackWidth: CGFloat, durationMs: Int) -> CGFloat {
        xOffset(forDoubleMs: Double(ms), trackWidth: trackWidth, durationMs: durationMs)
    }

    private func xOffset(forDoubleMs ms: Double, trackWidth: CGFloat, durationMs: Int) -> CGFloat {
        guard durationMs > 0 else { return 0 }
        let ratio = min(1.0, max(0.0, ms / Double(durationMs)))
        return CGFloat(ratio) * trackWidth
    }

    private func msForX(_ x: CGFloat, trackWidth: CGFloat, durationMs: Int) -> Double {
        guard trackWidth > 0, durationMs > 0 else { return 0 }
        let ratio = min(1.0, max(0.0, (x - horizontalPadding) / trackWidth))
        return Double(ratio) * Double(durationMs)
    }

    private var accessibilitySummary: String {
        let timeText = store.previewStitched
            ? StudioClipTimeFormatter.timecode(ms: Int(store.positionOutputMs.rounded()))
            : StudioClipTimeFormatter.timecode(ms: Int(store.positionSourceMs.rounded()))
        return "当前位于 \(timeText)，共 \(store.draft.clips.count) 个片段，成片时长 \(StudioClipTimeFormatter.compactSeconds(ms: store.draft.keptDurationMs))，运镜 \(zoomSegments.count) 段"
    }
}

// MARK: - Playback Review Zoom Timeline (Design 05)

struct StudioReviewZoomTimelineView: View {
    @Environment(\.colorScheme) private var colorScheme

    let durationMs: Int
    let currentMs: Int
    let zoomSegments: [StudioZoomSegment]
    let onSeekMs: (Int) -> Void
    var onSelectZoomSegment: ((StudioZoomSegment) -> Void)? = nil

    private let labelGutterWidth: CGFloat = 46
    private let horizontalPadding: CGFloat = 10
    private let rulerHeight: CGFloat = 24
    private let zoomLaneHeight: CGFloat = 34

    var body: some View {
        let majorTickColor = colorScheme == .dark ? Color.white.opacity(0.30) : Color.black.opacity(0.26)
        let minorTickColor = colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12)
        let rulerLabelColor = colorScheme == .dark ? StudioDesign.textSecondary : StudioDesign.lightTextSecondary
        let recessColor = colorScheme == .dark ? StudioDesign.trackRecess : StudioDesign.lightTrackRecess
        let zoomBlockColor = colorScheme == .dark ? StudioDesign.zoomBlockBg : StudioDesign.lightZoomBlockBg
        let playheadColor = colorScheme == .dark ? Color.white : StudioDesign.lightTextPrimary

        return HStack(alignment: .top, spacing: 8) {
            VStack(spacing: 0) {
                Color.clear.frame(height: rulerHeight)
                Text("运镜")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(StudioDesign.textSecondary)
                    .frame(height: zoomLaneHeight, alignment: .center)
            }
            .frame(width: labelGutterWidth, alignment: .leading)

            GeometryReader { geo in
                let totalW = max(160, geo.size.width)
                let trackW = max(120, totalW - horizontalPadding * 2)
                let safeDuration = max(1, durationMs)
                let playheadX = horizontalPadding + trackW * CGFloat(min(1.0, max(0.0, Double(currentMs) / Double(safeDuration))))

                ZStack(alignment: .topLeading) {
                    Canvas { context, size in
                        let ticks = StudioClipRulerLayout.ticks(durationMs: safeDuration, totalWidth: trackW)
                        for tick in ticks {
                            let x = horizontalPadding + trackW * CGFloat(Double(tick.ms) / Double(safeDuration))
                            let h: CGFloat = tick.isMajor ? 7 : 4
                            var p = Path()
                            p.move(to: CGPoint(x: x, y: rulerHeight - h - 1))
                            p.addLine(to: CGPoint(x: x, y: rulerHeight - 1))
                            context.stroke(
                                p,
                                with: .color(tick.isMajor ? majorTickColor : minorTickColor),
                                lineWidth: 1
                            )
                            if let label = tick.label {
                                let txt = Text(label)
                                    .font(.system(size: 10, weight: .medium).monospacedDigit())
                                    .foregroundStyle(rulerLabelColor)
                                let lx = min(size.width - 20, max(horizontalPadding + 14, x))
                                context.draw(txt, at: CGPoint(x: lx, y: 7), anchor: .center)
                            }
                        }

                        let laneRect = CGRect(x: horizontalPadding, y: rulerHeight + 2, width: trackW, height: zoomLaneHeight - 4)
                        context.fill(Path(roundedRect: laneRect, cornerRadius: 6), with: .color(recessColor))
                    }
                    .allowsHitTesting(false)

                    if zoomSegments.isEmpty {
                        Text("未检测到自动运镜分段")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioDesign.textMuted)
                            .frame(width: trackW, height: zoomLaneHeight, alignment: .leading)
                            .padding(.horizontal, 10)
                            .offset(x: horizontalPadding, y: rulerHeight)
                            .allowsHitTesting(false)
                    } else {
                        ForEach(zoomSegments) { seg in
                            let s = max(0, min(safeDuration, seg.startMs))
                            let e = max(s, min(safeDuration, seg.endMs))
                            let sx = horizontalPadding + trackW * CGFloat(Double(s) / Double(safeDuration))
                            let ex = horizontalPadding + trackW * CGFloat(Double(e) / Double(safeDuration))
                            let w = max(16, ex - sx)
                            let isActive = currentMs >= seg.startMs && currentMs <= seg.endMs
                            let blockBorder: Color = {
                                if isActive {
                                    return colorScheme == .dark ? Color.white.opacity(0.32) : StudioDesign.actionBlue.opacity(0.65)
                                }
                                return colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.12)
                            }()

                            Button {
                                onSeekMs(seg.startMs)
                                onSelectZoomSegment?(seg)
                            } label: {
                                ZStack(alignment: .leading) {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(zoomBlockColor)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                                .stroke(blockBorder, lineWidth: 1)
                                        )

                                    if w >= 42 {
                                        Text(String(format: "%.1f×", seg.peakScale))
                                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                            .monospacedDigit()
                                            .foregroundStyle(StudioDesign.textPrimary)
                                            .padding(.leading, 8)
                                    }

                                    ForEach(Array(seg.points.enumerated()), id: \.offset) { _, pt in
                                        let ptMs = max(s, min(e, pt.tMs))
                                        let gx = horizontalPadding + trackW * CGFloat(Double(ptMs) / Double(safeDuration))
                                        let lx = max(8, min(w - 8, gx - sx))
                                        Image(systemName: "diamond")
                                            .font(.system(size: 8.5, weight: .semibold))
                                            .foregroundStyle(StudioDesign.textSecondary)
                                            .position(x: lx, y: (zoomLaneHeight - 4) / 2)
                                    }
                                }
                                .frame(width: w, height: zoomLaneHeight - 4)
                            }
                            .buttonStyle(.plain)
                            .offset(x: sx, y: rulerHeight + 2)
                            .help("\(seg.reason ?? "运镜段") · \(String(format: "%.1f×", seg.peakScale))")
                        }
                    }

                    // Playhead
                    ZStack(alignment: .top) {
                        Rectangle()
                            .fill(playheadColor)
                            .frame(width: 1.5, height: rulerHeight + zoomLaneHeight)
                        Circle()
                            .fill(playheadColor)
                            .frame(width: 8.5, height: 8.5)
                            .offset(y: rulerHeight - 4.5)
                    }
                    .frame(width: 10, height: rulerHeight + zoomLaneHeight)
                    .position(x: playheadX, y: (rulerHeight + zoomLaneHeight) / 2)
                    .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            let ratio = min(1.0, max(0.0, (value.location.x - horizontalPadding) / trackW))
                            onSeekMs(Int((Double(safeDuration) * ratio).rounded()))
                        }
                )
            }
            .frame(height: rulerHeight + zoomLaneHeight)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(StudioDesign.panelBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(StudioDesign.hairline, lineWidth: 1)
        )
    }
}
