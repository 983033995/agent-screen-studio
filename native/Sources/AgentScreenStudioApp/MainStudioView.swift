import AVFoundation
import AVKit
import AppKit
import CoreMedia
import SwiftUI

// MARK: - Scene Focused Actions for Menu Commands

struct StudioFocusedActions: Sendable {
    let toggleClipEditor: @MainActor @Sendable () -> Void
    let toggleSessionsInspector: @MainActor @Sendable () -> Void
    let navigateTo: @MainActor @Sendable (StudioSection) -> Void
    let canToggleClipEditor: Bool
    let isEditingClip: Bool
}

private struct StudioFocusedActionsKey: FocusedValueKey {
    typealias Value = StudioFocusedActions
}

extension FocusedValues {
    var studioActions: StudioFocusedActions? {
        get { self[StudioFocusedActionsKey.self] }
        set { self[StudioFocusedActionsKey.self] = newValue }
    }
}

// MARK: - Session Thumbnail Loader (AVAssetImageGenerator)

@MainActor
final class StudioSessionThumbnailLoader: ObservableObject {
    @Published private(set) var thumbnails: [String: NSImage] = [:]
    private var inFlightTasks: [String: Task<Void, Never>] = [:]

    deinit {
        for task in inFlightTasks.values {
            task.cancel()
        }
    }

    func thumbnail(for session: StudioSessionSummary) -> NSImage? {
        session.blocksUnverifiedPlayback ? nil : thumbnails[session.id]
    }

    func ensureLoaded(for sessions: [StudioSessionSummary]) {
        let validIds = Set(sessions.filter { !$0.blocksUnverifiedPlayback }.map(\.id))
        thumbnails = thumbnails.filter { validIds.contains($0.key) }
        for (id, task) in inFlightTasks where !validIds.contains(id) {
            task.cancel()
            inFlightTasks.removeValue(forKey: id)
        }

        for session in sessions {
            if thumbnails[session.id] != nil || inFlightTasks[session.id] != nil {
                continue
            }
            guard let url = session.preferredPlaybackURL else { continue }
            let sessionId = session.id
            let durationMs = max(0, Int(session.manifest.durationMs))

            inFlightTasks[sessionId] = Task { [weak self] in
                let cgImage = await Self.generateThumbnail(url: url, durationMs: durationMs)
                guard let self, !Task.isCancelled else { return }
                self.inFlightTasks.removeValue(forKey: sessionId)
                if let cgImage { self.cacheThumbnail(cgImage, for: session) }
            }
        }
    }

    func cacheThumbnail(_ image: CGImage, for session: StudioSessionSummary) {
        guard !session.blocksUnverifiedPlayback else { return }
        thumbnails[session.id] = NSImage(cgImage: image, size: NSSize(width: image.width, height: image.height))
    }

    private final class CancellableThumbnailGeneratorBox: @unchecked Sendable {
        let generator: AVAssetImageGenerator

        init(url: URL) {
            let asset = AVURLAsset(url: url)
            let gen = AVAssetImageGenerator(asset: asset)
            gen.appliesPreferredTrackTransform = true
            gen.maximumSize = CGSize(width: 280, height: 180)
            let tolerance = CMTime(value: 350, timescale: 1000)
            gen.requestedTimeToleranceBefore = tolerance
            gen.requestedTimeToleranceAfter = tolerance
            self.generator = gen
        }

        func cancel() {
            generator.cancelAllCGImageGeneration()
        }
    }

    private nonisolated static func generateThumbnail(url: URL, durationMs: Int) async -> CGImage? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let box = CancellableThumbnailGeneratorBox(url: url)
        let sampleMs = durationMs > 400 ? min(durationMs / 4, 1500) : 0
        let sampleTime = CMTime(value: Int64(sampleMs), timescale: 1000)

        return await withTaskCancellationHandler {
            try? await box.generator.image(at: sampleTime).image
        } onCancel: {
            box.cancel()
        }
    }
}

// MARK: - Review Player Time Observer (Design 05)

@MainActor
final class StudioReviewPlayerObserver: ObservableObject {
    @Published private(set) var currentMs: Int = 0
    @Published private(set) var durationMs: Int = 0
    @Published private(set) var isPlaying: Bool = false

    private final class ObserverCleanupBox: @unchecked Sendable {
        weak var player: AVPlayer?
        var periodicObserver: Any?
        var statusObservation: NSKeyValueObservation?

        deinit {
            statusObservation?.invalidate()
            if let player, let periodicObserver {
                player.removeTimeObserver(periodicObserver)
            }
        }
    }

    private var cleanupBox: ObserverCleanupBox?

    func attach(to player: AVPlayer, fallbackDurationMs: Int) {
        durationMs = max(0, fallbackDurationMs)
        guard cleanupBox?.player !== player else {
            syncDuration(player: player, fallback: fallbackDurationMs)
            return
        }
        detach()

        let box = ObserverCleanupBox()
        box.player = player
        box.periodicObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 24),
            queue: .main
        ) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if time.seconds.isFinite {
                    self.currentMs = max(0, Int((time.seconds * 1000.0).rounded()))
                }
                self.syncDuration(player: player, fallback: self.durationMs)
            }
        }
        box.statusObservation = player.observe(\.timeControlStatus, options: [.initial, .new]) { [weak self] p, _ in
            let playing = p.timeControlStatus == .playing
            Task { @MainActor [weak self] in
                self?.isPlaying = playing
            }
        }
        cleanupBox = box
    }

    func detach() {
        if let box = cleanupBox {
            box.statusObservation?.invalidate()
            box.statusObservation = nil
            if let player = box.player, let obs = box.periodicObserver {
                player.removeTimeObserver(obs)
            }
            box.periodicObserver = nil
            box.player = nil
        }
        cleanupBox = nil
        isPlaying = false
    }

    func seek(player: AVPlayer, toMs ms: Int) {
        let clamped = max(0, ms)
        currentMs = clamped
        let cmTime = CMTime(value: Int64(clamped), timescale: 1000)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    private func syncDuration(player: AVPlayer, fallback: Int) {
        if let itemDur = player.currentItem?.duration,
           itemDur.isNumeric,
           itemDur.seconds.isFinite,
           itemDur.seconds > 0 {
            durationMs = max(1, Int((itemDur.seconds * 1000.0).rounded()))
        } else if fallback > 0 {
            durationMs = fallback
        }
    }
}

// MARK: - Main Studio UI State

private enum ReviewPlaybackSource: String, CaseIterable, Identifiable {
    case edited
    case raw

    var id: String { rawValue }
    var title: String {
        switch self {
        case .edited: return "成片"
        case .raw: return "原片"
        }
    }
}

private enum ExportOverlayState: Equatable {
    case none
    case configuring
    case completed
    case failed(String)
}

@MainActor
private final class MainStudioUIState: ObservableObject {
    @Published var editingSessionId: String? = nil
    @Published var closeEditorRequest = 0
    @Published var clipEditorHasUnsavedChanges = false
    @Published var showSessionsInspector: Bool = true
    @Published var lastNonSettingsSection: StudioSection = .recorder
    @Published var recorderInspectorTab: StudioInspectorTab = .canvas
    @Published var editorInspectorTab: StudioInspectorTab = .canvas
    @Published var activeZoomSegment: StudioZoomSegment? = nil
    @Published var exportOverlay: ExportOverlayState = .none
    @Published var wasExporting = false
    @Published var pendingNavigationAction: (@MainActor () -> Void)? = nil
}

// MARK: - Main Studio View

struct MainStudioView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var systemColorScheme
    @ObservedObject var viewModel: StudioViewModel
    @StateObject private var uiState = MainStudioUIState()
    @StateObject private var previewStore = StudioRecordingPreviewStore()
    @StateObject private var thumbnailLoader = StudioSessionThumbnailLoader()
    @StateObject private var reviewObserver = StudioReviewPlayerObserver()

    private var isDarkMode: Bool {
        systemColorScheme == .dark
    }

    private var palette: StudioAdaptivePalette {
        StudioAdaptivePalette(isDark: isDarkMode)
    }

    private var activeEditingSession: StudioSessionSummary? {
        guard viewModel.selectedSection == .sessions,
              let session = viewModel.selectedSession,
              uiState.editingSessionId == session.sessionId else {
            return nil
        }
        return session
    }

    private var canEnterClipEditorForSelectedSession: Bool {
        guard viewModel.selectedSection == .sessions,
              let session = viewModel.selectedSession else {
            return false
        }
        return !viewModel.isExportingSession
            && !viewModel.recordingState.isBusy
            && session.manifest.durationMs > 0
    }

    private var currentPreviewTarget: StudioPreviewTarget {
        switch viewModel.captureMode {
        case .window:
            guard let win = viewModel.selectedWindow else { return .none }
            return .window(
                windowId: win.windowId,
                pid: win.pid,
                appName: win.appName,
                title: win.displayTitle,
                bounds: win.bounds
            )
        case .display:
            guard let display = viewModel.selectedDisplay else { return .none }
            return .display(
                displayId: display.displayId,
                title: display.displayTitle,
                pixelWidth: display.pixelWidth,
                pixelHeight: display.pixelHeight,
                scaleFactor: display.scaleFactor,
                bounds: display.bounds
            )
        }
    }

    private var previewSyncSignature: String {
        "\(viewModel.selectedSection.rawValue)|\(viewModel.permissions.screenRecording)|\(currentPreviewTarget.targetKey)|\(viewModel.captureSystemCursor)|\(viewModel.recordingState.isRecording)|\(viewModel.isAppActive)|\(viewModel.isMainWindowVisible)|\(reduceMotion)"
    }

    var body: some View {
        Group {
            if viewModel.selectedSection == .environment {
                StudioDesignedSettingsView(viewModel: viewModel) {
                    viewModel.selectedSection = uiState.lastNonSettingsSection
                }
            } else {
                mainWorkspaceBody
            }
        }
        .frame(minWidth: 1080, minHeight: 700)
        .focusedSceneValue(
            \.studioActions,
            StudioFocusedActions(
                toggleClipEditor: {
                    guard let session = viewModel.selectedSession else { return }
                    if uiState.editingSessionId == session.sessionId {
                        requestClipEditorClose()
                    } else if canEnterClipEditorForSelectedSession {
                        enterClipEditor(for: session)
                    }
                },
                toggleSessionsInspector: {
                    withAnimation(StudioMotion.panel(reduceMotion)) {
                        uiState.showSessionsInspector.toggle()
                    }
                },
                navigateTo: { targetSection in
                    navigateWithUnsavedGuard(to: targetSection)
                },
                canToggleClipEditor: canEnterClipEditorForSelectedSession,
                isEditingClip: activeEditingSession != nil
            )
        )
        .onAppear {
            viewModel.handleMainWindowAppear()
            if viewModel.selectedSection == .sessions {
                thumbnailLoader.ensureLoaded(for: viewModel.sessions)
            }
            syncPreviewStore()
        }
        .onDisappear {
            viewModel.handleMainWindowDisappear()
            previewStore.stop()
        }
        .onChange(of: previewSyncSignature) { _, _ in
            syncPreviewStore()
        }
        .onChange(of: viewModel.sessions) { _, newSessions in
            if viewModel.selectedSection == .sessions {
                thumbnailLoader.ensureLoaded(for: newSessions)
            }
        }
        .onChange(of: viewModel.selectedSection) { _, newSection in
            if newSection != .environment {
                uiState.lastNonSettingsSection = newSection
            }
            viewModel.handleSectionChanged(to: newSection)
            if newSection != .sessions {
                uiState.editingSessionId = nil
                reviewObserver.detach()
            } else {
                thumbnailLoader.ensureLoaded(for: viewModel.sessions)
                if let session = viewModel.selectedSession, activeEditingSession == nil {
                    reviewObserver.attach(to: viewModel.player, fallbackDurationMs: Int(session.manifest.durationMs))
                }
            }
            syncPreviewStore()
        }
        .onChange(of: viewModel.selectedSessionId) { _, newId in
            if uiState.editingSessionId != newId {
                uiState.editingSessionId = nil
            }
            if viewModel.selectedSection == .sessions, let session = viewModel.selectedSession {
                uiState.activeZoomSegment = session.cameraPlan?.zoomSegments.first
                reviewObserver.attach(to: viewModel.player, fallbackDurationMs: Int(session.manifest.durationMs))
            }
        }
        .onChange(of: viewModel.isExportingSession) { oldVal, newVal in
            if newVal {
                uiState.wasExporting = true
            } else if oldVal && uiState.wasExporting {
                uiState.wasExporting = false
                if viewModel.selectedSection == .sessions && activeEditingSession == nil {
                    if let err = viewModel.lastErrorMessage {
                        uiState.exportOverlay = .failed(err)
                    } else {
                        uiState.exportOverlay = .completed
                    }
                }
            }
        }
    }

    private var mainWorkspaceBody: some View {
        ZStack {
            VStack(spacing: 0) {
                StudioTopBar(
                    selectedMode: viewModel.selectedSection == .sessions ? .editor : .recorder,
                    isDark: isDarkMode,
                    showExportButton: viewModel.selectedSection == .sessions && viewModel.selectedSession != nil && activeEditingSession == nil,
                    isExporting: viewModel.isExportingSession,
                    onSelectMode: { mode in
                        navigateWithUnsavedGuard(to: mode.section)
                    },
                    onOpenSettings: {
                        navigateWithUnsavedGuard(to: .environment)
                    },
                    onOpenExport: { uiState.exportOverlay = .configuring }
                )

                if shouldShowTopToast {
                    if let err = viewModel.lastErrorMessage {
                        StudioToastBanner(text: err, isError: true, isDark: isDarkMode) {
                            viewModel.lastErrorMessage = nil
                        }
                    } else if let info = viewModel.statusBannerMessage {
                        StudioToastBanner(text: info, isError: false, isDark: isDarkMode) {
                            viewModel.statusBannerMessage = nil
                        }
                    }
                }

                if viewModel.selectedSection == .recorder {
                    recorderWorkspace
                } else {
                    editorWorkspace
                }
            }
            .background(palette.windowBackground)

            if uiState.exportOverlay != .none {
                exportOverlayModal
            }
        }
    }

    private var shouldShowTopToast: Bool {
        if case .none = uiState.exportOverlay {
            return viewModel.lastErrorMessage != nil || viewModel.statusBannerMessage != nil
        }
        return false
    }

    // MARK: - 1. Recorder Workspace (Adaptive Light/Dark)

    private var recorderWorkspace: some View {
        HStack(spacing: 12) {
            recorderSourceSidebar
                .frame(width: StudioDesign.leftPanelWidth)

            recorderCenterStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            recorderSettingsSidebar
                .frame(width: StudioDesign.rightPanelWidth)
        }
        .padding(12)
        .background(palette.windowBackground)
    }

    private var recorderSourceSidebar: some View {
        StudioPanelCard(isDark: isDarkMode) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("录制来源")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    Button {
                        viewModel.refreshAll()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("刷新权限与来源列表 (⌘⇧R)")
                    .accessibilityLabel("刷新录制来源")
                }

                StudioSegmentedCapsule(
                    options: StudioCaptureMode.allCases,
                    selection: $viewModel.captureMode,
                    isDark: isDarkMode,
                    compact: true,
                    activeThumbLightInDark: true
                ) { mode in
                    switch mode {
                    case .window: return "窗口"
                    case .display: return "屏幕"
                    }
                }
                .disabled(viewModel.recordingState.isBusy)

                if !viewModel.permissions.screenRecording {
                    Text("授权后显示录制来源")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textMuted)
                        .padding(.top, 4)
                    Spacer()
                } else if viewModel.captureMode == .window {
                    windowSourceList
                } else {
                    displaySourceList
                }

                webcamRecordSetup

                Rectangle()
                    .fill(palette.hairline)
                    .frame(height: 1)

                Button { viewModel.selectRegionAndRecord() } label: {
                    Label("框选并录制…", systemImage: "viewfinder")
                }
                .disabled(viewModel.recordingState.isBusy)
                .help("拖动选择区域，松手开始录制（⌃⌥⌘A）")

                recorderPermissionFooter
            }
            .padding(12)
        }
    }

    private var webcamRecordSetup: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 7) {
                Image(systemName: "video")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.designBlueInk)
                Toggle("摄像头", isOn: $viewModel.webcamRecordingEnabled)
                    .toggleStyle(.switch)
                    .font(.system(size: 11.5, weight: .medium))
                    .disabled(viewModel.recordingState.isBusy)
                Spacer(minLength: 0)
                Button {
                    viewModel.refreshWebcamDevices()
                } label: {
                    Image(systemName: "arrow.clockwise")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                }
                .buttonStyle(.plain)
                .help("刷新摄像头设备")
                .accessibilityLabel("刷新摄像头设备")
            }
            HStack(spacing: 6) {
                Picker("摄像头设备", selection: $viewModel.selectedWebcamDeviceID) {
                    Text("选择摄像头…").tag(Optional<String>.none)
                    ForEach(viewModel.webcamDevices) { device in
                        Text(device.name).tag(Optional(device.id))
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .frame(maxWidth: .infinity, alignment: .leading)
                .disabled(!viewModel.webcamRecordingEnabled || viewModel.recordingState.isBusy)
            }
            if viewModel.webcamDevices.isEmpty {
                Text("未检测到设备；插入后刷新。摄像头默认关闭。")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            } else if viewModel.webcamRecordingEnabled {
                Text("摄像头只在录制开始后启动。样式在右侧「运镜」中调整。")
                    .font(.system(size: 10))
                    .foregroundStyle(palette.textMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.elevatedWell))
        .onAppear { viewModel.refreshWebcamDevices() }
        .onChange(of: viewModel.webcamRecordingEnabled) { _, enabled in
            if enabled && viewModel.webcamDevices.isEmpty { viewModel.refreshWebcamDevices() }
        }
    }

    @ViewBuilder
    private var windowSourceList: some View {
        let selfPid = ProcessInfo.processInfo.processIdentifier

        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(palette.textMuted)
            TextField("筛选应用或窗口", text: $viewModel.windowSearchText)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.textPrimary)
            if !viewModel.windowSearchText.isEmpty {
                Button {
                    viewModel.windowSearchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textMuted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除窗口筛选")
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .background(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(palette.elevatedWell)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .stroke(palette.hairline, lineWidth: 1)
        )

        if viewModel.filteredWindows.isEmpty {
            VStack(spacing: 6) {
                Spacer()
                Text("暂无可用窗口")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                Text("确认目标窗口未最小化后点击右上刷新")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textMuted)
                    .multilineTextAlignment(.center)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(viewModel.filteredWindows) { win in
                        let isSelected = viewModel.selectedWindow?.windowId == win.windowId
                        let isSelfWindow = win.pid == selfPid
                        Button {
                            viewModel.selectedWindowId = win.windowId
                        } label: {
                            HStack(spacing: 9) {
                                if let icon = viewModel.icon(for: win.pid) {
                                    Image(nsImage: icon)
                                        .resizable()
                                        .frame(width: 24, height: 24)
                                        .clipShape(RoundedRectangle(cornerRadius: 5.5, style: .continuous))
                                } else {
                                    RoundedRectangle(cornerRadius: 5.5, style: .continuous)
                                        .fill(palette.segmentTrack)
                                        .frame(width: 24, height: 24)
                                        .overlay(
                                            Image(systemName: "macwindow")
                                                .font(.system(size: 11))
                                                .foregroundStyle(palette.textSecondary)
                                        )
                                }

                                VStack(alignment: .leading, spacing: 1.5) {
                                    HStack(spacing: 4) {
                                        Text(win.appName)
                                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                            .foregroundStyle(palette.textPrimary)
                                            .lineLimit(1)
                                        if isSelfWindow {
                                            Text("本应用")
                                                .font(.system(size: 9, weight: .semibold))
                                                .foregroundStyle(palette.designBlueInk)
                                                .padding(.horizontal, 4)
                                                .padding(.vertical, 1)
                                                .background(
                                                    Capsule().fill(StudioDesign.actionBlue.opacity(isDarkMode ? 0.20 : 0.10))
                                                )
                                        }
                                    }
                                    Text(win.displayTitle)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(palette.textSecondary)
                                        .lineLimit(1)
                                }

                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isSelected ? palette.selectionFill : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(isSelected ? palette.selectionBorder : Color.clear, lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.recordingState.isBusy)
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var displaySourceList: some View {
        if viewModel.displays.isEmpty {
            VStack(spacing: 6) {
                Spacer()
                Text("未检测到显示器")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                Spacer()
            }
            .frame(maxWidth: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 5) {
                    ForEach(viewModel.displays) { display in
                        let isSelected = viewModel.selectedDisplay?.displayId == display.displayId
                        Button {
                            viewModel.selectedDisplayId = display.displayId
                        } label: {
                            HStack(spacing: 9) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(isSelected ? StudioDesign.actionBlue.opacity(0.16) : palette.segmentTrack)
                                        .frame(width: 26, height: 26)
                                    Image(systemName: display.isMain ? "display" : "display.2")
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(isSelected ? palette.designBlueInk : palette.textSecondary)
                                }

                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(display.displayTitle)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                    Text("\(display.pixelWidth) × \(display.pixelHeight)")
                                        .font(.system(size: 10.5, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(palette.textSecondary)
                                }
                                Spacer(minLength: 0)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isSelected ? palette.selectionFill : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(isSelected ? palette.selectionBorder : Color.clear, lineWidth: 1)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .disabled(viewModel.recordingState.isBusy)
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                }
            }
        }
    }

    private var recorderPermissionFooter: some View {
        HStack(spacing: 6) {
            Circle()
                .fill(viewModel.permissions.screenRecording ? StudioDesign.readyGreen : StudioDesign.warningAmber)
                .frame(width: 7, height: 7)
            Text(viewModel.permissions.screenRecording ? "权限就绪" : "等待屏幕录制授权")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(viewModel.permissions.screenRecording ? StudioDesign.readyGreen : StudioDesign.warningAmber)
            Spacer()
            if !viewModel.permissions.accessibility {
                Button("辅助功能") {
                    viewModel.requestAccessibilityPermission()
                }
                .buttonStyle(.borderless)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(palette.designBlueInk)
                .help("授权辅助功能以获取精确 UI 控件焦点定位")
            }
        }
        .padding(.top, 2)
    }

    private var recorderCenterStage: some View {
        VStack(spacing: 12) {
            StudioRecordingPreviewStage(
                previewStore: previewStore,
                target: currentPreviewTarget,
                wallpaper: viewModel.wallpaper,
                backgroundHex: viewModel.backgroundHex,
                paddingRatio: viewModel.paddingRatio,
                cornerRadiusPx: viewModel.cornerRadiusPx,
                isRecording: viewModel.recordingState.isRecording,
                onOpenSystemSettings: {
                    viewModel.requestScreenRecordingPermission()
                },
                onRequestPreview: {
                    previewStore.requestPreview()
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            recordingControlIsland
            StudioAudioInterruptionText(sources: viewModel.interruptedAudio)
        }
    }

    // Floating Glass Recording Control Island
    private var recordingControlIsland: some View {
        let targetMissing = viewModel.captureMode == .window
            ? (viewModel.selectedWindow == nil)
            : (viewModel.selectedDisplay == nil)

        return HStack(spacing: 14) {
            if viewModel.recordingState.isRecording {
                Button {
                    viewModel.stopRecording()
                } label: {
                    HStack(spacing: 7) {
                        ZStack {
                            Circle()
                                .fill(StudioDesign.recordingRed)
                                .frame(width: 18, height: 18)
                            RoundedRectangle(cornerRadius: 2, style: .continuous)
                                .fill(.white)
                                .frame(width: 6.5, height: 6.5)
                        }
                        Text("停止录制")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
                .help("停止录制 (⌘.)")

                Rectangle().fill(palette.pillRecordingDivider).frame(width: 1, height: 16)

                Text(viewModel.formattedElapsed)
                    .font(.system(size: 13, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(StudioDesign.recordingRed)

                Rectangle().fill(palette.pillRecordingDivider).frame(width: 1, height: 16)

                Button("标记焦点") {
                    viewModel.markQuickFocusAtCenterOrCursor()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.textPrimary)
                .help("记录当前局部焦点 (⌘M)")

                Button("恢复全景") {
                    viewModel.markOverviewReset()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .help("切回全景视野 (⌘0)")
            } else if !viewModel.permissions.screenRecording {
                HStack(spacing: 7) {
                    Circle()
                        .fill(palette.textMuted.opacity(0.55))
                        .frame(width: 12, height: 12)
                    Text("等待授权")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.textMuted)
                }

                Rectangle().fill(palette.pillDivider).frame(width: 1, height: 16)

                Text("\(viewModel.captureFPS) FPS")
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)

                Rectangle().fill(palette.pillDivider).frame(width: 1, height: 16)

                HStack(spacing: 6) {
                    Text("自动对焦")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textSecondary)
                    Text(viewModel.autoFocusOnClick ? "已开启" : "已关闭")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.designBlueInk)
                }
            } else {
                Button {
                    viewModel.startRecording()
                } label: {
                    HStack(spacing: 7) {
                        if viewModel.recordingState.isBusy {
                            ProgressView().controlSize(.small)
                        } else {
                            ZStack {
                                Circle()
                                    .fill(palette.recordingPillBg)
                                    .frame(width: 20, height: 20)
                                Circle()
                                    .fill(StudioDesign.recordingRed)
                                    .frame(width: 9, height: 9)
                            }
                        }
                        Text(viewModel.recordingState.isBusy ? viewModel.recordingState.label : "开始录制")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                    }
                    .padding(.horizontal, 4)
                    .padding(.vertical, 2)
                }
                .buttonStyle(.plain)
                .disabled(viewModel.recordingState.isBusy || targetMissing)
                .opacity(targetMissing ? 0.45 : 1.0)
                .help("开始录制所选目标 (⌘R)")

                StudioRecordingAudioControls(viewModel: viewModel)
                    .controlSize(.small)

                Rectangle().fill(palette.pillDivider).frame(width: 1, height: 16)

                Menu {
                    Button("60 FPS") { viewModel.captureFPS = 60 }
                    Button("30 FPS") { viewModel.captureFPS = 30 }
                } label: {
                    HStack(spacing: 4) {
                        Text("\(viewModel.captureFPS) FPS")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9.5, weight: .semibold))
                    }
                    .foregroundStyle(palette.textPrimary)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .disabled(viewModel.recordingState.isBusy)

                Rectangle().fill(palette.pillDivider).frame(width: 1, height: 16)

                HStack(spacing: 7) {
                    Text("自动对焦")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                    Toggle("自动对焦", isOn: $viewModel.autoFocusOnClick)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .tint(StudioDesign.actionBlue)
                        .disabled(viewModel.recordingState.isBusy)
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(StudioGlassCapsuleBackground(isDark: isDarkMode))
    }

    private var recorderSettingsSidebar: some View {
        StudioPanelCard(isDark: isDarkMode) {
            VStack(alignment: .leading, spacing: 12) {
                Text("录制设置")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                StudioSegmentedCapsule(
                    options: StudioInspectorTab.allCases,
                    selection: $uiState.recorderInspectorTab,
                    isDark: isDarkMode,
                    compact: true,
                    activeThumbLightInDark: true
                ) { tab in
                    tab.title
                }

                ScrollView {
                    StudioDesignedInspectorContent(
                        viewModel: viewModel,
                        tab: uiState.recorderInspectorTab,
                        isDarkMode: isDarkMode,
                        isRecorder: true
                    )
                    .padding(.bottom, 8)
                }
            }
            .padding(12)
        }
    }

    // MARK: - 2. Editor / Sessions Workspace (Adaptive Light/Dark)

    private var editorWorkspace: some View {
        HStack(spacing: 12) {
            editorSessionsSidebar
                .frame(width: StudioDesign.leftPanelWidth)

            editorCenterStage
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            if uiState.showSessionsInspector && activeEditingSession == nil && viewModel.selectedSession != nil {
                editorInspectorSidebar
                    .frame(width: StudioDesign.rightPanelWidth)
            }
        }
        .padding(12)
        .background(palette.windowBackground)
    }

    private var editorSessionsSidebar: some View {
        StudioPanelCard(isDark: isDarkMode) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("会话")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    if !viewModel.sessions.isEmpty {
                        Button {
                            navigateWithUnsavedGuard(to: .recorder)
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .help("前往录制新会话")
                        .accessibilityLabel("前往录制新会话")
                    }
                    Button {
                        viewModel.refreshSessions()
                    } label: {
                        Image(systemName: "line.3.horizontal.decrease")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("刷新会话列表")
                    .accessibilityLabel("刷新会话列表")
                }

                if viewModel.sessions.isEmpty {
                    Text("录制完成后会归档到这里")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textMuted)
                        .padding(.top, 2)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 8) {
                            ForEach(viewModel.sessions) { session in
                                sessionThumbnailRow(session)
                            }
                        }
                    }
                }
            }
            .padding(12)
        }
    }

    private func sessionThumbnailRow(_ session: StudioSessionSummary) -> some View {
        let isSelected = viewModel.selectedSession?.sessionId == session.sessionId
        let isEditing = uiState.editingSessionId == session.sessionId
        let durationText = formatSessionDuration(ms: Int(session.manifest.durationMs))

        return Button {
            selectSessionWithUnsavedGuard(session)
        } label: {
            HStack(spacing: 9) {
                ZStack(alignment: .bottomTrailing) {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.codeWell)
                        .frame(width: 72, height: 46)

                    if let thumb = thumbnailLoader.thumbnail(for: session) {
                        Image(nsImage: thumb)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 72, height: 46)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        Image(systemName: session.isDisplayCapture ? "display" : "macwindow")
                            .font(.system(size: 14))
                            .foregroundStyle(palette.textMuted)
                            .frame(width: 72, height: 46)
                    }

                    Text(durationText)
                        .font(.system(size: 9, weight: .semibold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1.5)
                        .background(RoundedRectangle(cornerRadius: 3.5, style: .continuous).fill(Color.black.opacity(0.75)))
                        .padding(3)
                }
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .stroke(palette.hairline, lineWidth: 0.75)
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(session.manifest.window.displayTitle)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        Text(durationText)
                            .font(.system(size: 10.5, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.textSecondary)

                        if isEditing {
                            Text("剪辑中")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(StudioDesign.clipAmber)
                        } else if session.editedVideoURL != nil {
                            Text("成片")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(palette.textMuted)
                        } else {
                            Text("原片")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(palette.textMuted)
                        }
                    }
                }

                Spacer(minLength: 0)
            }
            .padding(7)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(isSelected ? palette.selectionFill : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(isSelected ? palette.selectionBorder : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(session.manifest.window.displayTitle)，时长 \(durationText)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .contextMenu {
            Button("剪辑原片") {
                if viewModel.selectedSession?.sessionId != session.sessionId {
                    selectSessionWithUnsavedGuard(session)
                }
                if !viewModel.isExportingSession && !viewModel.recordingState.isBusy && session.manifest.durationMs > 0 {
                    enterClipEditor(for: session)
                }
            }
            Button("在 Finder 中显示") {
                viewModel.revealSessionInFinder(session)
            }
            Button("另存为 MP4...") {
                viewModel.saveEditedVideoAs(session)
            }
            .disabled(session.editedCopyURL == nil)
        }
    }

    @ViewBuilder
    private var editorCenterStage: some View {
        if viewModel.sessions.isEmpty {
            StudioPanelCard(isDark: isDarkMode) {
                VStack(spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(palette.elevatedWell)
                            .frame(width: 48, height: 48)
                        Image(systemName: "film")
                            .font(.system(size: 20, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                    }

                    VStack(spacing: 5) {
                        Text("还没有录制会话")
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("完成一次录制后，就可以在这里回看和剪辑。")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                    }

                    Button("前往录制") {
                        viewModel.selectedSection = .recorder
                    }
                    .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .primaryBlue, height: 34, horizontalPadding: 20, cornerRadius: 17))
                    .padding(.top, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if let session = viewModel.selectedSession {
            if uiState.editingSessionId == session.sessionId {
                // Designs 04 & 06: In-place Clip Editor (no dual AVPlayers!)
                StudioClipEditorView(
                    session: session,
                    closeRequest: uiState.closeEditorRequest,
                    renderMovie: { try await viewModel.exportEditorDraft($0, session: session) },
                    onSave: {
                        viewModel.refreshSessions()
                        viewModel.statusBannerMessage = "时间轴草稿已保存。点击「导出成片」更新 MP4。"
                    },
                    onClose: {
                        exitClipEditor()
                    },
                    onCancelClose: {
                        uiState.pendingNavigationAction = nil
                    },
                    onUnsavedChangesChanged: { dirty in
                        uiState.clipEditorHasUnsavedChanges = dirty
                    },
                    onActiveZoomSegmentChanged: { seg in
                        uiState.activeZoomSegment = seg
                    },
                    onRevealInFinder: {
                        viewModel.revealSessionInFinder(session)
                    },
                    mutedAudioSources: viewModel.reviewMutedAudio[session.sessionDir] ?? [],
                    audioControls: { StudioReviewAudioControls(viewModel: viewModel, session: session, inEditor: true) }
                )
                .id(session.sessionId)
            } else {
                // Design 05: Session & Finished Video Review Mode
                sessionReviewStage(for: session)
            }
        } else {
            StudioPanelCard(isDark: isDarkMode) {
                ContentUnavailableView(
                    "未选择会话",
                    systemImage: "play.rectangle",
                    description: Text("请从左侧选择一条录制会话。")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    private func sessionReviewStage(for session: StudioSessionSummary) -> some View {
        let playbackSourceBinding = Binding<ReviewPlaybackSource>(
            get: { (viewModel.previewModeEdited && session.editedVideoURL != nil) ? .edited : .raw },
            set: { src in
                viewModel.updatePreviewSource(edited: src == .edited)
                reviewObserver.attach(to: viewModel.player, fallbackDurationMs: Int(session.manifest.durationMs))
            }
        )
        let zoomSegments = session.cameraPlan?.zoomSegments ?? []

        return VStack(spacing: 12) {
            HStack(spacing: 10) {
                Text(session.manifest.window.displayTitle)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)

                Spacer()

                StudioSegmentedCapsule(
                    options: ReviewPlaybackSource.allCases,
                    selection: playbackSourceBinding,
                    isDark: isDarkMode,
                    compact: true,
                    activeThumbLightInDark: true
                ) { option in
                    option.title
                }
                .frame(width: 112)
                .disabled(session.editedVideoURL == nil)
                .opacity(session.editedVideoURL == nil ? 0.55 : 1.0)
            }

            if session.missingRequestedCameraTrack {
                Label("这次录制启用了摄像头，但会话中没有可用的人像轨道。屏幕原片已保留。", systemImage: "video.slash")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.black)

                if session.preferredPlaybackURL != nil {
                    VideoPlayer(player: viewModel.player)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "film.stack")
                            .font(.title2)
                            .foregroundStyle(StudioDesign.darkTextMuted)
                        Text(session.blocksUnverifiedPlayback ? "脱敏保护：进入剪辑检查遮罩或导出成片" : "未找到可播放的视频文件")
                            .font(.system(size: 12.5))
                            .foregroundStyle(StudioDesign.darkTextSecondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 230, maxHeight: .infinity)
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(palette.hairline, lineWidth: 1)
            )
            .onAppear {
                reviewObserver.attach(to: viewModel.player, fallbackDurationMs: Int(session.manifest.durationMs))
            }

            // Floating Glass Playback & Mode Pill
            HStack(spacing: 14) {
                Button {
                    if reviewObserver.isPlaying {
                        viewModel.player.pause()
                    } else {
                        viewModel.player.play()
                    }
                } label: {
                    Image(systemName: reviewObserver.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .disabled(session.preferredPlaybackURL == nil)
                .accessibilityLabel(reviewObserver.isPlaying ? "暂停" : "播放")

                HStack(spacing: 4) {
                    Text(formatTenthTimecode(ms: reviewObserver.currentMs))
                        .foregroundStyle(palette.textPrimary)
                    Text("/")
                        .foregroundStyle(palette.textMuted)
                    Text(formatTenthTimecode(ms: max(reviewObserver.durationMs, Int(session.manifest.durationMs))))
                        .foregroundStyle(palette.textSecondary)
                }
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .monospacedDigit()

                Rectangle().fill(palette.pillDivider).frame(width: 1, height: 14)

                Button(viewModel.previewModeEdited && session.editedVideoURL != nil ? "回看原片" : "查看成片") {
                    let targetEdited = !(viewModel.previewModeEdited && session.editedVideoURL != nil)
                    viewModel.updatePreviewSource(edited: targetEdited)
                    reviewObserver.attach(to: viewModel.player, fallbackDurationMs: Int(session.manifest.durationMs))
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.textPrimary)
                .disabled(session.editedVideoURL == nil)

                StudioReviewAudioControls(viewModel: viewModel, session: session)

                Button("进入剪辑") {
                    enterClipEditor(for: session)
                }
                .buttonStyle(.plain)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
                .disabled(!canEnterClipEditorForSelectedSession)
                .help("打开视频与运镜双轨精剪 (⌘E)")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .background(StudioGlassCapsuleBackground(isDark: isDarkMode))

            StudioReviewZoomTimelineView(
                durationMs: max(1, Int(session.manifest.durationMs)),
                currentMs: reviewObserver.currentMs,
                zoomSegments: zoomSegments,
                onSeekMs: { targetMs in
                    reviewObserver.seek(player: viewModel.player, toMs: targetMs)
                },
                onSelectZoomSegment: { seg in
                    uiState.activeZoomSegment = seg
                }
            )
        }
    }

    private var editorInspectorSidebar: some View {
        let allZooms = viewModel.selectedSession?.cameraPlan?.zoomSegments ?? []

        return StudioPanelCard(isDark: isDarkMode) {
            VStack(alignment: .leading, spacing: 12) {
                Text("下次导出设置")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                Text("这些设置用于重新导出；已生成的影片不会实时改变。")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)

                StudioSegmentedCapsule(
                    options: StudioInspectorTab.allCases,
                    selection: $uiState.editorInspectorTab,
                    isDark: isDarkMode,
                    compact: true,
                    activeThumbLightInDark: true
                ) { tab in
                    tab.title
                }

                if viewModel.selectedSession == nil {
                    Text("选择一个会话后显示属性")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textMuted)
                        .padding(.top, 4)
                    Spacer()
                } else {
                    ScrollView {
                        StudioDesignedInspectorContent(
                            viewModel: viewModel,
                            tab: uiState.editorInspectorTab,
                            isDarkMode: isDarkMode,
                            isRecorder: false,
                            activeZoomSegment: uiState.activeZoomSegment,
                            allZoomSegments: allZooms,
                            onSelectZoomSegment: { seg in
                                uiState.activeZoomSegment = seg
                                if activeEditingSession == nil {
                                    reviewObserver.seek(player: viewModel.player, toMs: seg.startMs)
                                }
                            }
                        )
                        .padding(.bottom, 8)
                    }
                }
            }
            .padding(12)
        }
    }

    // MARK: - Design 11 Export MP4 Modal & Result Cards

    private var exportOverlayModal: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()
                .onTapGesture {
                    uiState.exportOverlay = .none
                }

            switch uiState.exportOverlay {
            case .none:
                EmptyView()

            case .configuring:
                VStack(alignment: .leading, spacing: 16) {
                    Text("导出 MP4")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 5) {
                            Text("分辨率")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textSecondary)
                            Picker("分辨率", selection: $viewModel.resolutionPreset) {
                                ForEach(ExportResolutionPreset.allCases) { preset in
                                    Text(preset.rawValue.uppercased()).tag(preset)
                                }
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.elevatedWell))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(palette.hairline, lineWidth: 1))
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Text("帧率")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textSecondary)
                            Picker("帧率", selection: $viewModel.captureFPS) {
                                Text("60 FPS").tag(60)
                                Text("30 FPS").tag(30)
                            }
                            .pickerStyle(.menu)
                            .labelsHidden()
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(palette.elevatedWell))
                            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).stroke(palette.hairline, lineWidth: 1))
                        }
                    }

                    HStack {
                        Text("保存到：会话文件夹")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        Button("另存副本…") {
                            uiState.exportOverlay = .none
                            if let session = viewModel.selectedSession { viewModel.saveEditedVideoAs(session) }
                        }
                        .buttonStyle(.borderless)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.designBlueInk)
                        .disabled(viewModel.selectedSession?.editedCopyURL == nil)
                    }

                    if uiState.clipEditorHasUnsavedChanges {
                        Text("当前有未保存的剪辑草稿，导出将使用上次已保存版本。")
                            .font(.system(size: 11))
                            .foregroundStyle(StudioDesign.clipAmber)
                    }

                    HStack(spacing: 10) {
                        Button("取消") {
                            uiState.exportOverlay = .none
                        }
                        .buttonStyle(StudioPrimaryActionButtonStyle(tone: isDarkMode ? .secondaryDark : .secondaryLight))
                        .frame(maxWidth: .infinity)

                        Button("开始导出") {
                            uiState.exportOverlay = .none
                            viewModel.reexportSelectedSession()
                        }
                        .buttonStyle(StudioPrimaryActionButtonStyle(tone: .blue))
                        .frame(maxWidth: .infinity)
                        .disabled(viewModel.isExportingSession || viewModel.recordingState.isBusy)
                    }
                }
                .padding(20)
                .frame(width: 340)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.panelCard))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.surfaceBorder, lineWidth: 1))
                .shadow(color: Color.black.opacity(isDarkMode ? 0.55 : 0.24), radius: 24, x: 0, y: 12)

            case .completed:
                VStack(alignment: .leading, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.elevatedWell)
                            .frame(width: 32, height: 32)
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(StudioDesign.readyGreen)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("导出完成")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("成片已保存。原片和草稿仍保留。")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                    }

                    HStack(spacing: 10) {
                        Button("播放成片") {
                            uiState.exportOverlay = .none
                            if uiState.editingSessionId != nil {
                                uiState.editingSessionId = nil
                                uiState.clipEditorHasUnsavedChanges = false
                            }
                            viewModel.updatePreviewSource(edited: true)
                            if let session = viewModel.selectedSession {
                                reviewObserver.attach(to: viewModel.player, fallbackDurationMs: Int(session.manifest.durationMs))
                            }
                            viewModel.player.seek(to: .zero)
                            viewModel.player.play()
                        }
                        .buttonStyle(StudioPrimaryActionButtonStyle(tone: isDarkMode ? .secondaryDark : .secondaryLight))
                        .frame(maxWidth: .infinity)

                        Button("在 Finder 显示") {
                            uiState.exportOverlay = .none
                            viewModel.revealSelectedSessionInFinder()
                        }
                        .buttonStyle(StudioPrimaryActionButtonStyle(tone: .blue))
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(20)
                .frame(width: 340)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.panelCard))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.surfaceBorder, lineWidth: 1))
                .shadow(color: Color.black.opacity(isDarkMode ? 0.55 : 0.24), radius: 24, x: 0, y: 12)

            case .failed(let message):
                VStack(alignment: .leading, spacing: 14) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(palette.elevatedWell)
                            .frame(width: 32, height: 32)
                        Image(systemName: "exclamationmark.triangle")
                            .font(.system(size: 15))
                            .foregroundStyle(StudioDesign.warningAmber)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("导出失败")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text(message)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(3)
                    }

                    HStack(spacing: 10) {
                        Button("关闭") {
                            uiState.exportOverlay = .none
                        }
                        .buttonStyle(StudioPrimaryActionButtonStyle(tone: isDarkMode ? .secondaryDark : .secondaryLight))
                        .frame(maxWidth: .infinity)

                        Button("重试导出") {
                            uiState.exportOverlay = .none
                            viewModel.reexportSelectedSession()
                        }
                        .buttonStyle(StudioPrimaryActionButtonStyle(tone: .retryRust))
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(20)
                .frame(width: 340)
                .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(palette.panelCard))
                .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).stroke(palette.surfaceBorder, lineWidth: 1))
                .shadow(color: Color.black.opacity(isDarkMode ? 0.55 : 0.24), radius: 24, x: 0, y: 12)
            }
        }
    }

    // MARK: - Navigation & Unsaved Draft Guard

    private func syncPreviewStore() {
        previewStore.update(
            target: currentPreviewTarget,
            hasPermission: viewModel.permissions.screenRecording,
            showsCursor: viewModel.captureSystemCursor,
            isActive: viewModel.selectedSection == .recorder
                && viewModel.isAppActive
                && viewModel.isMainWindowVisible,
            isActivelyRecording: viewModel.recordingState.isRecording,
            reduceMotion: reduceMotion
        )
    }

    private func navigateWithUnsavedGuard(to targetSection: StudioSection) {
        guard viewModel.selectedSection != targetSection else { return }
        if activeEditingSession != nil && uiState.clipEditorHasUnsavedChanges {
            uiState.pendingNavigationAction = {
                withAnimation(StudioMotion.panel(reduceMotion)) {
                    viewModel.selectedSection = targetSection
                }
            }
            requestClipEditorClose()
        } else {
            withAnimation(StudioMotion.panel(reduceMotion)) {
                viewModel.selectedSection = targetSection
            }
        }
    }

    private func selectSessionWithUnsavedGuard(_ session: StudioSessionSummary) {
        if activeEditingSession != nil && uiState.clipEditorHasUnsavedChanges && session.sessionId != viewModel.selectedSession?.sessionId {
            uiState.pendingNavigationAction = {
                viewModel.selectSession(session)
            }
            requestClipEditorClose()
        } else {
            viewModel.selectSession(session)
        }
    }

    private func enterClipEditor(for session: StudioSessionSummary) {
        viewModel.player.pause()
        reviewObserver.detach()
        withAnimation(StudioMotion.panel(reduceMotion)) {
            uiState.editingSessionId = session.sessionId
        }
    }

    private func exitClipEditor() {
        withAnimation(StudioMotion.panel(reduceMotion)) {
            uiState.editingSessionId = nil
            uiState.clipEditorHasUnsavedChanges = false
        }
        if let pending = uiState.pendingNavigationAction {
            uiState.pendingNavigationAction = nil
            pending()
        } else if let session = viewModel.selectedSession {
            reviewObserver.attach(to: viewModel.player, fallbackDurationMs: Int(session.manifest.durationMs))
        }
    }

    private func requestClipEditorClose() {
        uiState.closeEditorRequest &+= 1
    }

    private func formatSessionDuration(ms rawMs: Int) -> String {
        let totalSecs = max(0, Int((Double(rawMs) / 1000.0).rounded()))
        let mins = totalSecs / 60
        let secs = totalSecs % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    private func formatTenthTimecode(ms rawMs: Int) -> String {
        let ms = max(0, rawMs)
        let mins = ms / 60_000
        let secs = (ms % 60_000) / 1000
        let tenths = (ms % 1000) / 100
        return String(format: "%02d:%02d.%01d", mins, secs, tenths)
    }
}
