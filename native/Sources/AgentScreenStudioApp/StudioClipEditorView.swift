import AVKit
import AppKit
import SwiftUI

@MainActor
private final class ClipEditorPopoverState: ObservableObject {
    @Published var movieProof: StudioMovieProof?
    @Published var showMoreToolsPopover = false
    @Published var showSpeedPopover = false
    @Published var showPrivacy = false
    @Published var showColorPopover = false
    @Published var showTransitionPopover = false
}

struct StudioClipEditorView: View {
    let session: StudioSessionSummary
    let closeRequest: Int
    let renderMovie: (StudioClipDraft) async throws -> URL
    let onSave: () -> Void
    let onClose: () -> Void
    var onCancelClose: (() -> Void)? = nil
    var onUnsavedChangesChanged: ((Bool) -> Void)? = nil
    var onActiveZoomSegmentChanged: ((StudioZoomSegment?) -> Void)? = nil
    var onRevealInFinder: (() -> Void)? = nil
    var mutedAudioSources: Set<StudioAudioSource>
    var audioControls: (() -> StudioReviewAudioControls)?

    @StateObject private var store = StudioClipEditorStore()
    @StateObject private var cameraEditor: StudioCameraPlanEditorStore
    @StateObject private var popoverState = ClipEditorPopoverState()
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        session: StudioSessionSummary,
        closeRequest: Int = 0,
        renderMovie: @escaping (StudioClipDraft) async throws -> URL,
        onSave: @escaping () -> Void,
        onClose: @escaping () -> Void,
        onCancelClose: (() -> Void)? = nil,
        onUnsavedChangesChanged: ((Bool) -> Void)? = nil,
        onActiveZoomSegmentChanged: ((StudioZoomSegment?) -> Void)? = nil,
        onRevealInFinder: (() -> Void)? = nil,
        mutedAudioSources: Set<StudioAudioSource> = [],
        audioControls: (() -> StudioReviewAudioControls)? = nil
    ) {
        self.session = session
        self.closeRequest = closeRequest
        self.renderMovie = renderMovie
        self.onSave = onSave
        self.onClose = onClose
        self.onCancelClose = onCancelClose
        self.onUnsavedChangesChanged = onUnsavedChangesChanged
        self.onActiveZoomSegmentChanged = onActiveZoomSegmentChanged
        self.onRevealInFinder = onRevealInFinder
        self.mutedAudioSources = mutedAudioSources
        self.audioControls = audioControls
        _cameraEditor = StateObject(wrappedValue: StudioCameraPlanEditorStore(session: session))
    }

    private var sessionTaskKey: String {
        "\(session.sessionId)|\(session.rawVideoURL.path)|\(session.manifest.durationMs)"
    }

    private var zoomSegments: [StudioZoomSegment] {
        cameraEditor.segments
    }

    private var hasUnsavedChanges: Bool { store.hasUnsavedChanges || cameraEditor.isDirty }

    private var cameraSourceMs: Int {
        store.previewStitched
            ? store.draft.mapOutputToSourceMs(Int(store.positionOutputMs.rounded()))
            : Int(store.positionSourceMs.rounded())
    }

    private var cameraSample: StudioCameraSample {
        cameraEditor.cameraSample(at: cameraSourceMs)
    }

    private var currentActiveZoomSegment: StudioZoomSegment? {
        let ms = Int(store.positionSourceMs.rounded())
        return zoomSegments.first(where: { ms >= $0.startMs && ms <= $0.endMs })
    }

    var body: some View {
        ZStack {
            VStack(spacing: 10) {
                stageHeaderBar

                if let draftError = store.draftError {
                    draftErrorBanner(draftError)
                }

                videoStage

                floatingTransportCapsule

                editroomClipInspectorBar

                StudioCameraPlanEditorView(store: cameraEditor, playheadMs: cameraSourceMs, enabled: store.canEditDraft)

                StudioClipTimelineView(
                    store: store,
                    zoomSegments: zoomSegments,
                    rawVideoURL: store.permitsRawFrames && store.session?.id == session.id ? session.rawVideoURL : nil,
                    onSelectZoomSegment: { seg in
                        onActiveZoomSegmentChanged?(seg)
                    }
                )

                if store.actionProblem != nil || store.statusNote != nil {
                    footerFeedbackRow
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(StudioDesign.windowBg)

            if store.showUnsavedCloseAlert {
                unsavedDraftModalOverlay
            }
        }
        .sheet(isPresented: $popoverState.showPrivacy) {
            if let track = store.privacyTrack {
                StudioPrivacyTrackEditor(track: track, duration: Int(session.manifest.durationMs)) { updated in
                    try store.savePrivacy(updated, replacing: track)
                    onSave()
                }
            }
        }
        .task(id: sessionTaskKey) {
            store.loadSession(session, mutedAudioSources: mutedAudioSources)
            onUnsavedChangesChanged?(hasUnsavedChanges)
            onActiveZoomSegmentChanged?(zoomSegments.first)
        }
        .onDisappear {
            store.teardown()
            onUnsavedChangesChanged?(false)
        }
        .sheet(item: $popoverState.movieProof) { proof in
            StudioMovieProofView(proof: proof, sessionDir: session.sessionDir)
        }
        .onChange(of: closeRequest) { _, _ in
            requestClose()
        }
        .onChange(of: mutedAudioSources) { _, muted in
            store.setMutedAudioSources(muted)
        }
        .onChange(of: store.hasUnsavedChanges) { _, _ in
            onUnsavedChangesChanged?(hasUnsavedChanges)
        }
        .onChange(of: cameraEditor.isDirty) { _, _ in
            onUnsavedChangesChanged?(hasUnsavedChanges)
        }
        .onChange(of: store.positionSourceMs) { _, _ in
            onActiveZoomSegmentChanged?(currentActiveZoomSegment ?? zoomSegments.first)
        }
    }

    // MARK: - Stage Header (Design 06)

    private var stageHeaderBar: some View {
        HStack(spacing: 10) {
            Text(session.manifest.window.displayTitle)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(StudioDesign.textPrimary)
                .lineLimit(1)

            if store.hasUnsavedChanges {
                Text("未保存")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(StudioDesign.clipAmber)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(StudioDesign.clipAmberFill.opacity(0.16)))
            }

            if store.draft.hasEditroomV2Edits {
                Text("多段精剪")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(StudioDesign.actionBlue)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(StudioDesign.actionBlue.opacity(0.16)))
            }

            Spacer()

            Button { popoverState.showPrivacy = true } label: { Label("脱敏轨", systemImage: "eye.slash") }
                .disabled(!store.canEditDraft || store.privacyTrack == nil)
            Picker(
                "预览模式",
                selection: Binding(
                    get: { store.previewStitched },
                    set: { store.setPreviewStitched($0) }
                )
            ) {
                Text("原片时间轴").tag(false)
                Text("拼接预览").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 176)
            .disabled(store.loadedMedia == nil || store.isExportingMP4)
            .accessibilityLabel("剪辑预览模式")

            audioControls?()
                .disabled(store.isExportingMP4)

            Button {
                store.exportEditedMP4(render: renderMovieWithCameraEdits, onSaveDraft: onSave, onRendered: { proof in
                    popoverState.movieProof = proof
                })
            } label: {
                if store.isExportingMP4 {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.small)
                        Text("正在导出…")
                            .monospacedDigit()
                    }
                } else {
                    Label("导出并审片", systemImage: "film.stack")
                }
            }
            .buttonStyle(StudioPrimaryActionButtonStyle(tone: .secondaryDark, compact: true))
            .disabled(!store.canEditDraft || store.loadedMedia == nil || store.privacyReadError != nil || store.privacyProblem != nil)
            .help("用当前草稿导出 MP4，直接检查最终画面与声音，可保存完全相同的副本")
            .accessibilityLabel("导出剪辑成片 MP4")

            Button {
                saveAllDrafts()
            } label: {
                if store.isSaving {
                    HStack(spacing: 5) {
                        ProgressView().controlSize(.small)
                        Text("保存中…")
                    }
                } else {
                    Text("保存草稿")
                }
            }
            .buttonStyle(StudioPrimaryActionButtonStyle(tone: hasUnsavedChanges ? .blue : .secondary, compact: true))
            .disabled(!hasUnsavedChanges || !store.canEditDraft)
            .keyboardShortcut("s", modifiers: .command)
            .accessibilityLabel("保存剪辑草稿")
            .help("保存剪辑与运镜修改 (⌘S)")

            Button("完成") {
                requestClose()
            }
            .buttonStyle(StudioPrimaryActionButtonStyle(tone: .secondaryDark, compact: true))
            .disabled(store.isSaving || store.isExportingMP4)
            .keyboardShortcut(.escape, modifiers: [])
            .accessibilityLabel("完成并返回回看")
            .help("退出草稿剪辑并返回回看 (Esc)")
        }
    }

    // MARK: - Video Stage & Design 11 States

    private func requestClose() {
        guard !store.isSaving, !store.isExportingMP4 else { return }
        if hasUnsavedChanges {
            store.showUnsavedCloseAlert = true
        } else {
            onClose()
        }
    }

    private var videoStage: some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(StudioStageColors.videoCanvas)

            if store.permitsRawFrames, store.session?.id == session.id {
                GeometryReader { geometry in
                    let factor = cameraSample.scale
                    let limit = (factor - 1) / 2
                    let dx = min(limit, max(-limit, (0.5 - cameraSample.x) * factor))
                    let dy = min(limit, max(-limit, (0.5 - cameraSample.y) * factor))
                    VideoPlayer(player: store.player)
                        .scaleEffect(factor)
                        .offset(x: dx * geometry.size.width, y: dy * geometry.size.height)
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                        .opacity(store.mediaError == nil ? 1 : 0.18)
                        .simultaneousGesture(DragGesture(minimumDistance: 2).modifiers(.option).onEnded { drag in
                            guard store.canEditDraft, cameraEditor.selectedSegment != nil,
                                  geometry.size.width > 0, geometry.size.height > 0 else { return }
                            let x = 0.5 + (drag.location.x / geometry.size.width - 0.5 - dx) / factor
                            let y = 0.5 + (drag.location.y / geometry.size.height - 0.5 - dy) / factor
                            cameraEditor.setSelectedFocus(x: min(1, max(0, x)), y: min(1, max(0, y)), at: cameraSourceMs)
                        })
                        .help("按住 Option 在画面上拖动，松开时设置所选镜头的焦点")
                }
                .aspectRatio(CGFloat(session.manifest.sourceWidth) / CGFloat(max(1, session.manifest.sourceHeight)), contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            }

            if store.previewStitched, let activeClip = store.activeTargetClip,
               (activeClip.hasSpeedChange || !activeClip.colorGrade.isIdentity) {
                HStack(spacing: 6) {
                    if let idx = store.activeTargetClipIndex {
                        Text("#\(idx + 1)")
                            .fontWeight(.bold)
                    }
                    if activeClip.hasSpeedChange {
                        Text(StudioClipTimeFormatter.speedLabel(activeClip.clampedSpeed))
                            .foregroundStyle(Color(red: 0.48, green: 0.78, blue: 1.0))
                    }
                    if !activeClip.colorGrade.isIdentity {
                        Label(activeClip.colorGrade.matchedPreset?.title ?? "自定义调色", systemImage: "camera.filters")
                            .foregroundStyle(StudioDesign.clipAmber)
                    }
                }
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(.white)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(Capsule().fill(Color.black.opacity(0.62)))
                .padding(10)
                .allowsHitTesting(false)
            }

            if let mediaError = store.mediaError {
                mediaFailureOverlay(mediaError)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if store.isLoadingMedia || store.isPreparingStitchedPreview {
                loadingOverlay
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, minHeight: 210, maxHeight: .infinity)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(StudioDesign.hairline, lineWidth: 1)
        )
    }

    // Design 11: "正在加载原片"
    private var loadingOverlay: some View {
        VStack(alignment: .leading, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(StudioDesign.elevatedBg)
                    .frame(width: 30, height: 30)
                ProgressView()
                    .controlSize(.small)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(store.isPreparingStitchedPreview ? "正在合成序列预览" : "正在加载原片")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(StudioDesign.textPrimary)
                Text("后台应用片段排序、变速、调色与转场；源文件不受影响。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(StudioDesign.textSecondary)
            }

            HStack {
                Spacer()
                Button("返回") {
                    requestClose()
                }
                .buttonStyle(StudioPrimaryActionButtonStyle(tone: .blue, compact: true))
            }
        }
        .padding(18)
        .frame(width: 286)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(StudioDesign.panelBg.opacity(0.96))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(StudioDesign.hairlineStrong, lineWidth: 1)
        )
        .shadow(color: StudioDesign.shadowColor, radius: 18, x: 0, y: 8)
        .animation(StudioMotion.snappy(reduceMotion), value: store.isLoadingMedia)
        .animation(StudioMotion.snappy(reduceMotion), value: store.isPreparingStitchedPreview)
    }

    // Design 11: "无法播放原片"
    private func mediaFailureOverlay(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(StudioDesign.elevatedBg)
                    .frame(width: 30, height: 30)
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(StudioDesign.clipAmber)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("无法播放原片")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(StudioDesign.textPrimary)
                Text(message.isEmpty ? "找不到原始 MOV，或媒体暂时无法读取。" : message)
                    .font(.system(size: 11.5))
                    .foregroundStyle(StudioDesign.textSecondary)
                    .lineLimit(3)
            }

            HStack(spacing: 8) {
                Button("在 Finder 显示") {
                    onRevealInFinder?()
                }
                .buttonStyle(StudioPrimaryActionButtonStyle(tone: .secondary, compact: true))

                Spacer()

                if store.previewStitched {
                    Button("原片模式") {
                        store.setPreviewStitched(false)
                    }
                    .buttonStyle(StudioPrimaryActionButtonStyle(tone: .secondary, compact: true))
                }

                Button("重试") {
                    if store.previewStitched {
                        store.retryStitchedPreview()
                    } else {
                        store.retryMediaLoad()
                    }
                }
                .buttonStyle(StudioPrimaryActionButtonStyle(tone: .retryRust, compact: true))
            }
        }
        .padding(18)
        .frame(width: 300)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(StudioDesign.panelBg.opacity(0.97))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(StudioDesign.hairlineStrong, lineWidth: 1)
        )
        .shadow(color: StudioDesign.shadowColor, radius: 20, x: 0, y: 10)
        .padding(16)
    }

    // Design 11: "草稿尚未保存"
    private var unsavedDraftModalOverlay: some View {
        ZStack {
            StudioDesign.modalBackdrop
                .ignoresSafeArea()
                .onTapGesture {
                    store.showUnsavedCloseAlert = false
                    onCancelClose?()
                }

            VStack(alignment: .leading, spacing: 14) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(StudioDesign.elevatedBg)
                        .frame(width: 30, height: 30)
                    Image(systemName: "doc.badge.ellipsis")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(StudioDesign.textSecondary)
                }

                VStack(alignment: .leading, spacing: 4) {
                    Text("草稿尚未保存")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(StudioDesign.textPrimary)
                    Text("返回前可保存当前保留片段与精剪设置。")
                        .font(.system(size: 12))
                        .foregroundStyle(StudioDesign.textSecondary)
                }

                HStack(spacing: 8) {
                    Button("继续编辑") {
                        store.showUnsavedCloseAlert = false
                        onCancelClose?()
                    }
                    .buttonStyle(StudioPrimaryActionButtonStyle(tone: .secondary, compact: true))

                    Button("放弃更改") {
                        store.showUnsavedCloseAlert = false
                        onClose()
                    }
                    .buttonStyle(StudioPrimaryActionButtonStyle(tone: .destructive, compact: true))

                    Button("保存并返回") {
                        store.showUnsavedCloseAlert = false
                        saveAllDrafts { onClose() }
                    }
                    .buttonStyle(StudioPrimaryActionButtonStyle(tone: .blue, compact: true))
                }
            }
            .padding(20)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(StudioDesign.panelBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(StudioDesign.hairlineStrong, lineWidth: 1)
            )
            .shadow(color: StudioDesign.shadowColor, radius: 24, x: 0, y: 12)
        }
    }

    private func draftErrorBanner(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(StudioClipPalette.amberInk)
            Text(message)
                .font(.caption)
                .foregroundStyle(StudioClipPalette.textPrimary)
                .lineLimit(2)
            Spacer()
            Button("重试读取") {
                store.retryDraftLoad()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Button("重置为空白草稿") {
                store.resetCorruptDraft()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(StudioClipPalette.amberSelection.opacity(0.14))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .stroke(StudioClipPalette.amberSelection.opacity(0.38), lineWidth: 1)
                )
        )
    }

    // MARK: - Floating Frosted Glass Pill (Designs 04 & 06)

    private var floatingTransportCapsule: some View {
        HStack(spacing: 10) {
            Button {
                store.togglePlayback()
            } label: {
                Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(StudioDesign.textPrimary)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(store.loadedMedia == nil || store.mediaError != nil || store.isExportingMP4)
            .accessibilityLabel(store.isPlaying ? "暂停播放" : "播放视频")

            HStack(spacing: 4) {
                let currentMs = store.previewStitched ? store.currentOutputMs : Int(store.positionSourceMs.rounded())
                let totalMs = store.previewStitched ? store.draft.keptDurationMs : store.draft.durationMs
                Text(compactTenthTimecode(ms: currentMs))
                    .foregroundStyle(StudioDesign.textPrimary)
                Text("/")
                    .foregroundStyle(StudioDesign.textMuted)
                Text(compactTenthTimecode(ms: totalMs))
                    .foregroundStyle(StudioDesign.textSecondary)
            }
            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
            .monospacedDigit()

            Rectangle()
                .fill(StudioDesign.hairlineStrong)
                .frame(width: 1, height: 15)

            Group {
                pillActionButton(title: "分割", icon: "scissors", disabled: !store.canSplitAtPlayhead) {
                    store.splitAtPlayhead()
                }
                .keyboardShortcut("k", modifiers: .command)
                .help("在播放头处分割片段 (⌘K)")

                pillActionButton(title: "复制", icon: "doc.on.doc", disabled: !store.canDuplicateActiveClip) {
                    store.duplicateSelectedClip()
                }
                .keyboardShortcut("d", modifiers: .command)
                .help("复制当前片段到序列下一位 (⌘D)")

                pillActionButton(
                    title: store.inPointMs.map { "入点 \(StudioClipTimeFormatter.compactSeconds(ms: $0))" } ?? "入点",
                    icon: nil,
                    isActive: store.inPointMs != nil,
                    disabled: store.draft.durationMs <= 0
                ) {
                    store.setInPointAtPlayhead()
                }
                .keyboardShortcut("i", modifiers: .command)
                .help("标记原片区间入点 (⌘I)")

                pillActionButton(
                    title: store.outPointMs.map { "出点 \(StudioClipTimeFormatter.compactSeconds(ms: $0))" } ?? "出点",
                    icon: nil,
                    isActive: store.outPointMs != nil,
                    disabled: store.draft.durationMs <= 0
                ) {
                    store.setOutPointAtPlayhead()
                }
                .keyboardShortcut("o", modifiers: .command)
                .help("标记原片区间出点 (⌘O)")

                if store.selectionRange != nil {
                    pillActionButton(title: "删区间", icon: "trash", isDestructive: true, disabled: false) {
                        store.removeInOutSelection()
                    }
                    .help("删除入点至出点区间")
                } else if let selectedIdx = store.selectedClipIndex,
                          store.draft.clips.indices.contains(selectedIdx),
                          store.draft.clips.count > 1 {
                    pillActionButton(title: "删片段", icon: "trash", isDestructive: true, disabled: false) {
                        store.removeSelectedClip()
                    }
                    .help("删除选中片段 #\(selectedIdx + 1)")
                }

                pillActionButton(title: "撤销", icon: "arrow.uturn.backward", disabled: !store.canUndo) {
                    store.undo()
                }
                .keyboardShortcut("z", modifiers: .command)
                .help("撤销 (⌘Z)")

                pillActionButton(title: "重做", icon: "arrow.uturn.forward", disabled: !store.canRedo) {
                    store.redo()
                }
                .keyboardShortcut("z", modifiers: [.command, .shift])
                .help("重做 (⇧⌘Z)")
            }
            .disabled(!store.canEditDraft)

            Button {
                popoverState.showMoreToolsPopover.toggle()
            } label: {
                Image(systemName: "ellipsis.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(StudioDesign.textSecondary)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 3)
            }
            .buttonStyle(.plain)
            .help("逐帧微调与更多剪辑工具")
            .accessibilityLabel("更多剪辑工具")
            .popover(isPresented: $popoverState.showMoreToolsPopover, arrowEdge: .top) {
                moreToolsPopoverContent
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(StudioGlassCapsuleBackground())
    }

    // MARK: - Editroom Clip Inspector Strip (Order, Speed, Color, Transition)

    private var editroomClipInspectorBar: some View {
        let activeIdx = store.activeTargetClipIndex
        let activeClip = store.activeTargetClip
        let hasNextClip = activeIdx.map { $0 + 1 < store.draft.clips.count } ?? false

        return HStack(spacing: 8) {
            if let activeIdx, let activeClip {
                HStack(spacing: 5) {
                    Text("片段 #\(activeIdx + 1)")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(StudioDesign.textPrimary)
                    Text("(\(StudioClipTimeFormatter.compactSeconds(ms: activeClip.sourceDurationMs)))")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(StudioDesign.textSecondary)
                }
            } else {
                Text("未选择片段")
                    .font(.system(size: 11))
                    .foregroundStyle(StudioDesign.textMuted)
            }

            Rectangle()
                .fill(StudioDesign.hairline)
                .frame(width: 1, height: 14)

            HStack(spacing: 4) {
                inspectorChipButton(
                    title: "前移",
                    icon: "arrow.left",
                    disabled: !store.canMoveActiveClipLeft
                ) {
                    store.moveActiveClip(by: -1)
                }
                .help("将当前片段向前移动一位")

                inspectorChipButton(
                    title: "后移",
                    icon: "arrow.right",
                    disabled: !store.canMoveActiveClipRight
                ) {
                    store.moveActiveClip(by: 1)
                }
                .help("将当前片段向后移动一位")
            }

            let currentSpeed = activeClip?.clampedSpeed ?? 1.0
            inspectorChipButton(
                title: "倍速 \(StudioClipTimeFormatter.speedLabel(currentSpeed))",
                icon: "gauge.with.needle",
                isActive: activeClip?.hasSpeedChange == true,
                disabled: !store.canEditDraft || activeClip == nil
            ) {
                popoverState.showSpeedPopover.toggle()
            }
            .popover(isPresented: $popoverState.showSpeedPopover, arrowEdge: .top) {
                speedPopoverContent
            }
            .help("调节片段播放速度（音轨同步变速）")

            let isGraded = activeClip.map { !$0.colorGrade.isIdentity } ?? false
            inspectorChipButton(
                title: activeClip?.colorGrade.matchedPreset.flatMap { $0 == .none ? nil : "调色·\($0.title)" } ?? (isGraded ? "调色·已改" : "调色"),
                icon: "camera.filters",
                isActive: isGraded,
                disabled: !store.canEditDraft || activeClip == nil
            ) {
                popoverState.showColorPopover.toggle()
            }
            .popover(isPresented: $popoverState.showColorPopover, arrowEdge: .top) {
                colorPopoverContent
            }
            .help("调整片段曝光、亮度、对比度、饱和度与色温")

            if hasNextClip, let idx = activeIdx, let clip = activeClip {
                let trans = clip.transitionOut
                let isTransActive = !trans.isNone && store.draft.effectiveTransitionMs(at: idx) > 0
                inspectorChipButton(
                    title: isTransActive ? "转场·\(trans.kind.title)" : "转场",
                    icon: "square.on.square.intersection.dashed",
                    isActive: isTransActive,
                    disabled: !store.canEditDraft
                ) {
                    popoverState.showTransitionPopover.toggle()
                }
                .popover(isPresented: $popoverState.showTransitionPopover, arrowEdge: .top) {
                    if let currentIdx = store.activeTargetClipIndex, currentIdx + 1 < store.draft.clips.count {
                        inlineTransitionPopoverContent(afterIndex: currentIdx)
                    }
                }
                .help("设置当前片段与下一片段之间的画面与音频转场")
            }

            Spacer()

            if store.loadedMedia?.hasAudio == true {
                Label("音轨同步", systemImage: "waveform")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(StudioClipPalette.audioBarStroke)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(StudioDesign.panelBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(StudioDesign.hairline, lineWidth: 1)
        )
    }

    private func inspectorChipButton(
        title: String,
        icon: String,
        isActive: Bool = false,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10.5, weight: .medium))
                Text(title)
                    .font(.system(size: 11, weight: isActive ? .semibold : .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(
                disabled
                    ? StudioDesign.textMuted
                    : (isActive ? .white : StudioDesign.textPrimary)
            )
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(isActive && !disabled ? StudioDesign.actionBlue.opacity(0.82) : StudioDesign.elevatedBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .stroke(isActive && !disabled ? StudioDesign.actionBlue : StudioDesign.hairlineStrong, lineWidth: 0.8)
            )
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    // MARK: - Popover Editors (Speed, Color Grading, Transitions, More)

    private var speedPopoverContent: some View {
        let idx = store.activeTargetClipIndex ?? 0
        let clip = store.draft.clips.indices.contains(idx) ? store.draft.clips[idx] : nil
        let speed = clip?.clampedSpeed ?? 1.0

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("片段 #\(idx + 1) 倍速")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StudioDesign.textPrimary)
                Spacer()
                Text(StudioClipTimeFormatter.speedLabel(speed))
                    .font(.system(size: 12, weight: .bold, design: .monospaced))
                    .foregroundStyle(StudioDesign.actionBlue)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 48), spacing: 6)], spacing: 6) {
                ForEach(StudioClipItem.speedPresets, id: \.self) { preset in
                    let isSelected = abs(speed - preset) < 0.02
                    Button {
                        store.setClipSpeed(preset, forClipAt: idx)
                    } label: {
                        Text(StudioClipTimeFormatter.speedLabel(preset))
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium, design: .monospaced))
                            .foregroundStyle(isSelected ? .white : StudioDesign.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? StudioDesign.actionBlue : StudioDesign.elevatedBg)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Slider(
                value: Binding(
                    get: { speed },
                    set: { store.setClipSpeed($0, forClipAt: idx, coalesce: true) }
                ),
                in: StudioClipItem.minSpeed...StudioClipItem.maxSpeed,
                step: 0.05
            )

            if let clip {
                Text("原时长 \(StudioClipTimeFormatter.compactSeconds(ms: clip.sourceDurationMs)) → 输出 \(StudioClipTimeFormatter.compactSeconds(ms: clip.outputDurationMs))")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(StudioDesign.textSecondary)
            }
        }
        .padding(12)
        .frame(width: 246)
        .background(StudioDesign.panelBg)
    }

    private var colorPopoverContent: some View {
        let idx = store.activeTargetClipIndex ?? 0
        let grade = store.draft.clips.indices.contains(idx) ? store.draft.clips[idx].colorGrade : .identity

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("片段 #\(idx + 1) 调色")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(StudioDesign.textPrimary)
                Spacer()
                Button("重置") {
                    store.setClipColorGrade(.identity, forClipAt: idx)
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .disabled(grade.isIdentity)
            }

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 64), spacing: 6)], spacing: 6) {
                ForEach(StudioColorPreset.allCases) { preset in
                    let isSelected = grade.approxEquals(preset.defaultGrade)
                    Button {
                        store.setClipColorGrade(preset.defaultGrade, forClipAt: idx)
                    } label: {
                        Text(preset.title)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? .white : StudioDesign.textPrimary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? StudioDesign.actionBlue : StudioDesign.elevatedBg)
                            )
                    }
                    .buttonStyle(.plain)
                }
            }

            Divider()

            colorSliderRow(
                title: "曝光",
                valueText: String(format: "%+.2f", grade.exposureEV),
                value: Binding(
                    get: { grade.exposureEV },
                    set: { val in
                        var next = grade
                        next.exposureEV = val
                        store.setClipColorGrade(next, forClipAt: idx, coalesce: true)
                    }
                ),
                range: StudioClipColorGrade.exposureRange
            )

            colorSliderRow(
                title: "亮度",
                valueText: String(format: "%+.2f", grade.brightness),
                value: Binding(
                    get: { grade.brightness },
                    set: { val in
                        var next = grade
                        next.brightness = val
                        store.setClipColorGrade(next, forClipAt: idx, coalesce: true)
                    }
                ),
                range: StudioClipColorGrade.brightnessRange
            )

            colorSliderRow(
                title: "对比度",
                valueText: String(format: "%.2f", grade.contrast),
                value: Binding(
                    get: { grade.contrast },
                    set: { val in
                        var next = grade
                        next.contrast = val
                        store.setClipColorGrade(next, forClipAt: idx, coalesce: true)
                    }
                ),
                range: StudioClipColorGrade.contrastRange
            )

            colorSliderRow(
                title: "饱和度",
                valueText: String(format: "%.2f", grade.saturation),
                value: Binding(
                    get: { grade.saturation },
                    set: { val in
                        var next = grade
                        next.saturation = val
                        store.setClipColorGrade(next, forClipAt: idx, coalesce: true)
                    }
                ),
                range: StudioClipColorGrade.saturationRange
            )

            colorSliderRow(
                title: "色温",
                valueText: String(format: "%+.2f", grade.warmth),
                value: Binding(
                    get: { grade.warmth },
                    set: { val in
                        var next = grade
                        next.warmth = val
                        store.setClipColorGrade(next, forClipAt: idx, coalesce: true)
                    }
                ),
                range: StudioClipColorGrade.warmthRange
            )

            if store.draft.clips.count > 1 {
                Button("将当前调色应用到全部 \(store.draft.clips.count) 个片段") {
                    store.applyColorGradeToAll(grade)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(maxWidth: .infinity)
            }
        }
        .padding(12)
        .frame(width: 268)
        .background(StudioDesign.panelBg)
    }

    private func colorSliderRow(
        title: String,
        valueText: String,
        value: Binding<Double>,
        range: ClosedRange<Double>
    ) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                    .font(.system(size: 10.5))
                    .foregroundStyle(StudioDesign.textSecondary)
                Spacer()
                Text(valueText)
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(StudioDesign.textPrimary)
            }
            Slider(value: value, in: range)
                .controlSize(.mini)
        }
    }

    private func inlineTransitionPopoverContent(afterIndex idx: Int) -> some View {
        let current = store.draft.clips[idx].transitionOut
        let maxCap = store.draft.maxTransitionDurationMs(at: idx)

        return VStack(alignment: .leading, spacing: 10) {
            Text("片段 #\(idx + 1) → #\(idx + 2) 转场")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(StudioDesign.textPrimary)

            HStack(spacing: 6) {
                ForEach(StudioClipTransitionKind.allCases) { kind in
                    let isSelected = current.kind == kind
                    Button {
                        let dur = kind == .none
                            ? 0
                            : max(
                                StudioClipTransition.minDurationMs,
                                current.isNone ? StudioClipTransition.defaultDurationMs : current.durationMs
                            )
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
                        Text("转场时长")
                            .font(.system(size: 10.5))
                            .foregroundStyle(StudioDesign.textSecondary)
                        Spacer()
                        Text(effective < current.durationMs ? "\(effective) ms（自动限幅）" : "\(current.durationMs) ms")
                            .font(.system(size: 10.5, design: .monospaced))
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
                        in: Double(StudioClipTransition.minDurationMs)...Double(StudioClipTransition.maxDurationMs),
                        step: 50
                    )
                    if maxCap == 0 {
                        Text("相邻片段过短，转场暂不生效。")
                            .font(.system(size: 10))
                            .foregroundStyle(StudioClipPalette.amberSelection)
                    }
                }
            }
        }
        .padding(12)
        .frame(width: 248)
        .background(StudioDesign.panelBg)
    }

    private func pillActionButton(
        title: String,
        icon: String?,
        isActive: Bool = false,
        isDestructive: Bool = false,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .medium))
                    .monospacedDigit()
            }
            .foregroundStyle(
                disabled
                    ? StudioDesign.textMuted
                    : (isDestructive ? StudioDesign.destructiveText : (isActive ? StudioDesign.clipAmber : StudioDesign.textPrimary))
            )
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
    }

    private var moreToolsPopoverContent: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("帧微调与选区操作")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(StudioDesign.textSecondary)

            HStack(spacing: 6) {
                Button("-1s") { store.stepSeconds(-1.0) }
                    .disabled(store.draft.durationMs <= 0)
                Button("-1帧") { store.stepFrames(-1) }
                    .keyboardShortcut(.leftArrow, modifiers: .option)
                    .disabled(store.draft.durationMs <= 0)
                Button("+1帧") { store.stepFrames(1) }
                    .keyboardShortcut(.rightArrow, modifiers: .option)
                    .disabled(store.draft.durationMs <= 0)
                Button("+1s") { store.stepSeconds(1.0) }
                    .disabled(store.draft.durationMs <= 0)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            HStack(spacing: 6) {
                Button("上个切点") { store.jumpToPreviousBoundary() }
                    .disabled(!store.hasPreviousBoundary)
                Button("下个切点") { store.jumpToNextBoundary() }
                    .disabled(!store.hasNextBoundary)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Divider()

            VStack(alignment: .leading, spacing: 6) {
                if store.selectionRange != nil {
                    Button("仅保留入出点区间") {
                        store.keepOnlyInOutSelection()
                        popoverState.showMoreToolsPopover = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                if store.inPointMs != nil || store.outPointMs != nil {
                    Button("清除入出点标记") {
                        store.clearSelection()
                        popoverState.showMoreToolsPopover = false
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Button("导出 MP4 副本到…") {
                    popoverState.showMoreToolsPopover = false
                    chooseCustomExportDestination()
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!store.canEditDraft || store.loadedMedia == nil || store.privacyReadError != nil || store.privacyProblem != nil)

                Button("还原全部原片") {
                    store.resetToFullSource()
                    popoverState.showMoreToolsPopover = false
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!store.draft.isModified)
            }
        }
        .padding(12)
        .frame(width: 252)
        .background(StudioDesign.panelBg)
    }

    private func chooseCustomExportDestination() {
        let panel = NSSavePanel()
        panel.title = "导出剪辑成片副本"
        panel.nameFieldStringValue = "\(session.sessionId)-clip-edited.mp4"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            store.exportEditedMP4(to: url, render: renderMovieWithCameraEdits, onSaveDraft: onSave)
        }
    }

    private func renderMovieWithCameraEdits(_ draft: StudioClipDraft) async throws -> URL {
        try cameraEditor.save()
        return try await renderMovie(draft)
    }

    private func saveAllDrafts(onSaved: @escaping () -> Void = {}) {
        do {
            try cameraEditor.save()
        } catch {
            cameraEditor.errorMessage = "保存运镜失败：\(error.localizedDescription)"
            return
        }
        if store.hasUnsavedChanges {
            store.saveDraft {
                onSave()
                onSaved()
            }
        } else {
            onSave()
            onSaved()
        }
    }

    private var footerFeedbackRow: some View {
        HStack(spacing: 8) {
            if let problem = store.actionProblem {
                Label(problem, systemImage: "exclamationmark.circle.fill")
                    .font(.caption)
                    .foregroundStyle(StudioClipPalette.dangerRed)
                    .lineLimit(2)
            } else if let note = store.statusNote {
                Label(note, systemImage: "checkmark.circle")
                    .font(.caption)
                    .foregroundStyle(StudioDesign.clipAmber)
                    .lineLimit(1)
            }
            Spacer()
            if let exportedURL = store.lastExportedURL, !store.isExportingMP4 {
                Button("在 Finder 显示成片") {
                    NSWorkspace.shared.activateFileViewerSelecting([exportedURL])
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }
        }
    }

    private func compactTenthTimecode(ms rawMs: Int) -> String {
        let ms = max(0, rawMs)
        let mins = ms / 60_000
        let secs = (ms % 60_000) / 1000
        let tenths = (ms % 1000) / 100
        return String(format: "%02d:%02d.%01d", mins, secs, tenths)
    }
}
