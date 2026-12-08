import AppKit
import AVFoundation
import Combine
import CoreGraphics
import Foundation

struct StudioViewModelDependencies: Sendable {
    var checkPermissions: @Sendable () -> StudioPermissionStatus
    var listWindows: @Sendable () -> [StudioWindowInfo]
    var listDisplays: @Sendable () -> [StudioDisplayInfo]
    var uptime: @Sendable () -> TimeInterval
    var selfPid: @Sendable () -> Int32

    static let live = StudioViewModelDependencies(
        checkPermissions: CaptureBridge.checkPermissions,
        listWindows: CaptureBridge.listWindows,
        listDisplays: CaptureBridge.listDisplays,
        uptime: { ProcessInfo.processInfo.systemUptime },
        selfPid: { ProcessInfo.processInfo.processIdentifier }
    )
}

@MainActor
final class StudioViewModel: ObservableObject {
    @Published var selectedSection: StudioSection = .recorder
    @Published var permissions = StudioPermissionStatus(screenRecording: false, accessibility: false)
    @Published var captureMode: StudioCaptureMode = .window
    @Published var windows: [StudioWindowInfo] = []
    @Published var displays: [StudioDisplayInfo] = []
    @Published var windowSearchText = ""
    @Published var selectedWindowId: UInt32?
    @Published var selectedDisplayId: UInt32?

    @Published private(set) var isAppActive: Bool
    @Published private(set) var isMainWindowVisible: Bool = false
    @Published private(set) var isMenuBarPresented: Bool = false

    @Published var recordingState: StudioRecordingState = .idle
    @Published var elapsedSeconds: TimeInterval = 0
    @Published var focusMarkCount: Int = 0
    @Published var lastErrorMessage: String?
    @Published var statusBannerMessage: String?

    // Recording & Render Presets
    @Published var captureFPS: Int = 60
    @Published var captureSystemCursor: Bool = true
    @Published var recordSystemAudio = false
    @Published var recordMicrophoneID: String?
    @Published var webcamRecordingEnabled = false
    @Published var webcamDevices: [StudioWebcamDevice] = []
    @Published var selectedWebcamDeviceID: String?
    @Published var webcamRecordingLayout = StudioWebcamLayout.standard
    @Published var selectedWebcamLayout = StudioWebcamLayout.standard
    @Published private(set) var selectedSessionHasWebcam = false
    let webcamPreviewFeed = StudioCameraLivePreviewFeed()
    @Published private(set) var interruptedAudio: Set<StudioAudioSource> = []
    let microphoneMeter = StudioMicrophoneMeter()
    @Published var autoFocusOnClick: Bool = true
    @Published var showClickEffects: Bool = true
    @Published var clickEffectStyle: StudioClickEffectStyle = .press
    @Published var autoExportOnStop: Bool = true
    @Published var fastExport: Bool = true
    @Published var resolutionPreset: ExportResolutionPreset = .fhd1080p
    @Published var paddingRatio: Double = 0.04
    @Published var backgroundHex: String = "#111318"
    @Published var maxZoom: Double = 2.2
    @Published var cameraStyle: ExportCameraStyle = .cinematic
    @Published var wallpaper: ExportWallpaperPreset = .none
    @Published var cornerRadiusPx: Double = 0
    @Published var motionBlurStrength: Double = 0
    @Published var autoTrimIdle: Bool = false
    @Published var idleSpeedup: Double = 1.0
    @Published var trimStartMsText: String = ""
    @Published var trimEndMsText: String = ""

    // Session Library & Player
    @Published var sessions: [StudioSessionSummary] = []
    @Published var selectedSessionId: String?
    @Published var previewModeEdited: Bool = true
    @Published var runtimePaths: ResolvedRuntimePaths
    @Published var isExportingSession: Bool = false

    let player = AVPlayer()
    @Published private(set) var reviewMutedAudio: [URL: Set<StudioAudioSource>] = [:]
    private var reviewAudioTrackIDs: [StudioAudioSource: CMPersistentTrackID] = [:]
    private var reviewItemLoad: Task<Void, Never>?

    private final class NotificationObserverBox: @unchecked Sendable {
        let tokens: [NSObjectProtocol]
        init(_ tokens: [NSObjectProtocol]) {
            self.tokens = tokens
        }
    }

    private let dependencies: StudioViewModelDependencies
    private var activeController: ActiveCaptureSessionController?
    private var activeSessionDir: URL?
    private var activeWindowInfo: StudioWindowInfo?
    private let regionPicker = StudioRegionPicker()
    private var activeRegion: CGRect?
    @Published private(set) var unavailableShortcuts: [String] = []
    private var activeDisplayInfo: StudioDisplayInfo?
    private var activeCaptureMode: StudioCaptureMode = .window
    private var recordingStartDate: Date?
    private var elapsedTimer: Timer?
    private var manualMarkSeq = 0
    private var autoClickSeq = 0
    private var appIconsByPid: [Int32: NSImage] = [:]
    private var controlServer: LocalControlServer?
    private var pendingReadyContinuations: [CheckedContinuation<ControlRecordStartResult, Error>] = []
    private var pendingStopContinuations: [CheckedContinuation<ControlRecordStopResult, Error>] = []
    private var programmaticExportOverride: (export: Bool, options: StudioExportOptions?)?
    private var automaticExportTail: Task<Void, Never>?
    private var lastAutomaticExportID: UUID?
    private var exportIdleWaiters: [CheckedContinuation<Void, Never>] = []
    private var sessionRefreshGeneration = 0
    private var lastTargetsRefreshUptime: TimeInterval?
    private var lastSessionsRefreshUptime: TimeInterval?
    private var observerBox: NotificationObserverBox?
    private var webcamLayoutSaveTask: Task<Void, Never>?
    private var unsavedWebcamLayouts: [String: StudioWebcamLayout] = [:]
    private var webcamPreviewWindow: StudioCameraLivePreviewWindow?

    init(
        startControlServer: Bool = true,
        observeAppLifecycle: Bool = true,
        dependencies: StudioViewModelDependencies = .live
    ) {
        self.dependencies = dependencies
        self.runtimePaths = RuntimePathResolver.resolve()
        self.isAppActive = observeAppLifecycle ? (NSApp?.isActive ?? true) : true

        if startControlServer {
            let descriptorPaths = LocalControlServer.defaultDescriptorPaths(sessionsRootURL: runtimePaths.sessionsRootURL)
            let server = LocalControlServer(descriptorPaths: descriptorPaths) { [weak self] request in
                guard let self else {
                    return .error(
                        code: "SHUTDOWN",
                        message: "StudioViewModel released",
                        statusCode: 503,
                        statusText: "Service Unavailable"
                    )
                }
                return await self.handleControlRequest(request)
            }
            self.controlServer = server
            Task {
                await server.start()
            }
        }

        refreshPermissions()

        if observeAppLifecycle {
            installAppLifecycleObservers()
        }
        if startControlServer {
            lastSessionsRefreshUptime = dependencies.uptime()
            Task {
                await refreshSessionsAsync()
            }
        }
    }

    deinit {
        if let tokens = observerBox?.tokens {
            let center = NotificationCenter.default
            for token in tokens {
                center.removeObserver(token)
            }
        }
    }

    private func installAppLifecycleObservers() {
        let center = NotificationCenter.default
        let becomeActive = center.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppDidBecomeActive()
            }
        }
        let resignActive = center.addObserver(
            forName: NSApplication.didResignActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppDidResignActive()
            }
        }
        let didHide = center.addObserver(
            forName: NSApplication.didHideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppDidResignActive()
            }
        }
        let didUnhide = center.addObserver(
            forName: NSApplication.didUnhideNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAppDidBecomeActive()
            }
        }
        let willTerminate = center.addObserver(
            forName: NSApplication.willTerminateNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in self?.stopWebcamLivePreview() }
        }
        observerBox = NotificationObserverBox([becomeActive, resignActive, didHide, didUnhide, willTerminate])
    }

    var filteredWindows: [StudioWindowInfo] {
        let query = windowSearchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !query.isEmpty else {
            return windows
        }
        return windows.filter { win in
            win.appName.lowercased().contains(query)
                || win.title.lowercased().contains(query)
                || (win.bundleId?.lowercased().contains(query) ?? false)
                || String(win.windowId).contains(query)
        }
    }

    var selectedWindow: StudioWindowInfo? {
        if let selectedWindowId {
            return windows.first(where: { $0.windowId == selectedWindowId })
        }
        let ownPid = dependencies.selfPid()
        return windows.first(where: { $0.pid != ownPid }) ?? windows.first
    }

    var selectedDisplay: StudioDisplayInfo? {
        guard let selectedDisplayId else {
            return displays.first(where: \.isMain) ?? displays.first
        }
        return displays.first(where: { $0.displayId == selectedDisplayId })
    }

    var selectedSession: StudioSessionSummary? {
        guard let selectedSessionId else { return sessions.first }
        return sessions.first(where: { $0.sessionId == selectedSessionId })
    }

    func refreshWebcamDevices() {
        guard let executable = runtimePaths.agentCaptureURL else {
            statusBannerMessage = "未找到摄像头采集组件。"
            webcamDevices = []
            return
        }
        Task {
            do {
                let devices = try await Task.detached(priority: .userInitiated) {
                    try CaptureBridge.listWebcamDevices(agentCaptureURL: executable)
                }.value
                webcamDevices = devices
                if let selectedWebcamDeviceID,
                   !devices.contains(where: { $0.id == selectedWebcamDeviceID }) {
                    self.selectedWebcamDeviceID = nil
                    statusBannerMessage = "所选摄像头已不可用；请选择已连接设备。"
                }
            } catch {
                webcamDevices = []
                statusBannerMessage = "读取摄像头列表失败：\(error.localizedDescription)"
            }
        }
    }

    var isWebcamPreviewWindowVisible: Bool { webcamPreviewWindow?.isVisible == true }
    var isWebcamLivePreviewActive: Bool { webcamPreviewFeed.isActive }
    var canReopenWebcamPreviewWindow: Bool {
        webcamPreviewFeed.isActive && !webcamPreviewFeed.isDisabled && !isWebcamPreviewWindowVisible
    }

    func showWebcamPreviewWindow() {
        guard webcamPreviewFeed.isActive, !webcamPreviewFeed.isDisabled else { return }
        webcamPreviewWindow?.showBeforeCaptureStarts()
    }

    // Used by the recorder and by the no-device app self-test.
    func prepareWebcamLivePreview() throws -> URL {
        let directory = try webcamPreviewFeed.start()
        let window = webcamPreviewWindow ?? StudioCameraLivePreviewWindow(feed: webcamPreviewFeed) { [weak self] in
            self?.webcamRecordingLayout ?? .standard
        }
        webcamPreviewWindow = window
        // The stable-title panel must exist before agent-capture starts so the
        // display capture filter can exclude exactly this preview window.
        window.showBeforeCaptureStarts()
        return directory
    }

    func handleCameraPreviewWarning(_ message: String) {
        webcamPreviewFeed.receivePreviewWarning(message)
        webcamPreviewWindow?.hide()
        statusBannerMessage = message
    }

    func stopWebcamLivePreview() {
        webcamPreviewFeed.stop()
        webcamPreviewWindow?.hide()
    }

    func saveSelectedWebcamLayout() {
        guard selectedSessionHasWebcam, let session = selectedSession else { return }
        let sessionDir = session.sessionDir
        let layout = selectedWebcamLayout
        unsavedWebcamLayouts[session.sessionId] = layout
        webcamLayoutSaveTask?.cancel()
        webcamLayoutSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            do {
                try layout.save(to: sessionDir)
                guard let self else { return }
                if unsavedWebcamLayouts[session.sessionId] == layout {
                    unsavedWebcamLayouts.removeValue(forKey: session.sessionId)
                }
                statusBannerMessage = "已保存摄像头画中画样式。"
            } catch {
                self?.lastErrorMessage = "无法保存摄像头样式：\(error.localizedDescription)"
            }
        }
    }

    func flushSelectedWebcamLayout() throws {
        webcamLayoutSaveTask?.cancel()
        webcamLayoutSaveTask = nil
        guard selectedSessionHasWebcam, let session = selectedSession,
              let changed = unsavedWebcamLayouts[session.sessionId] else { return }
        try changed.save(to: session.sessionDir)
        unsavedWebcamLayouts.removeValue(forKey: session.sessionId)
    }

    private func preserveSelectedWebcamLayoutBeforeSwitch() {
        do { try flushSelectedWebcamLayout() }
        catch { lastErrorMessage = "无法保存当前会话的摄像头样式：\(error.localizedDescription)" }
    }

    private func loadWebcamLayout(for session: StudioSessionSummary?) {
        webcamLayoutSaveTask?.cancel()
        webcamLayoutSaveTask = nil
        guard let session else {
            selectedSessionHasWebcam = false
            return
        }
        let cameraURL = session.sessionDir.appendingPathComponent("media/camera.mov")
        selectedWebcamLayout = unsavedWebcamLayouts[session.sessionId]
            ?? StudioWebcamLayout.load(from: session.sessionDir)
            ?? .standard
        selectedSessionHasWebcam = session.manifest.cameraTrack?.mediaPath == "media/camera.mov"
            && FileManager.default.fileExists(atPath: cameraURL.path)
    }

    var formattedElapsed: String {
        let total = max(0, Int(elapsedSeconds))
        let mins = total / 60
        let secs = total % 60
        return String(format: "%02d:%02d", mins, secs)
    }

    var mcpConfigJSON: String {
        (try? StudioMCPConfiguration.json(for: runtimePaths)) ?? ""
    }

    var mcpConfigIssue: String? {
        do {
            _ = try StudioMCPConfiguration.json(for: runtimePaths)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func icon(for pid: Int32) -> NSImage? {
        if let cached = appIconsByPid[pid] {
            return cached
        }
        if let app = NSRunningApplication(processIdentifier: pid), let icon = app.icon {
            appIconsByPid[pid] = icon
            return icon
        }
        return nil
    }

    // MARK: - Idle Lifecycle & Explicit Target Refresh

    func handleMainWindowAppear() {
        isMainWindowVisible = true
        refreshPermissions()
        if selectedSection == .recorder && permissions.screenRecording && !recordingState.isBusy {
            refreshTargetsIfNeeded(minInterval: 1.5)
        }
        refreshSessionsIfNeeded(minInterval: 2.0)
    }

    func handleMainWindowDisappear() {
        isMainWindowVisible = false
    }

    func handleSectionChanged(to section: StudioSection) {
        if section == .recorder {
            refreshPermissions()
            if permissions.screenRecording && !recordingState.isBusy {
                refreshTargetsIfNeeded(minInterval: 1.5)
            }
        } else if section == .environment {
            runtimePaths = RuntimePathResolver.resolve()
            refreshPermissions()
        }
    }

    func handleAppDidBecomeActive() {
        isAppActive = true
        let hadScreenPermission = permissions.screenRecording
        refreshPermissions()

        guard permissions.screenRecording else {
            if !recordingState.isBusy {
                clearIdleTargets()
            }
            return
        }

        let permissionJustGranted = !hadScreenPermission && permissions.screenRecording
        guard !recordingState.isBusy else { return }

        if permissionJustGranted && ((isMainWindowVisible && selectedSection == .recorder) || isMenuBarPresented) {
            refreshTargetsIfNeeded(minInterval: 0)
        } else if isMainWindowVisible && selectedSection == .recorder {
            refreshTargetsIfNeeded(minInterval: 1.5)
        } else if isMenuBarPresented {
            refreshTargetsIfNeeded(minInterval: 1.5)
        }
    }

    func handleAppDidResignActive() {
        isAppActive = false
    }

    func handleMenuBarAppear() {
        isMenuBarPresented = true
        refreshPermissions()
        if permissions.screenRecording && !recordingState.isBusy {
            refreshTargetsIfNeeded(minInterval: 1.5)
        }
        refreshSessionsIfNeeded(minInterval: 2.0)
    }

    func handleMenuBarDisappear() {
        isMenuBarPresented = false
    }

    func refreshEnvironmentAndPermissions() {
        runtimePaths = RuntimePathResolver.resolve()
        refreshPermissions()
        lastSessionsRefreshUptime = dependencies.uptime()
        Task {
            await refreshSessionsAsync()
        }
    }

    func refreshAll() {
        runtimePaths = RuntimePathResolver.resolve()
        refreshPermissions()
        if permissions.screenRecording {
            refreshWindows()
            refreshDisplays()
        } else if !recordingState.isBusy {
            clearIdleTargets()
        }
        lastSessionsRefreshUptime = dependencies.uptime()
        Task {
            await refreshSessionsAsync()
        }
    }

    func refreshPermissions() {
        permissions = dependencies.checkPermissions()
    }

    func requestScreenRecordingPermission() {
        _ = CaptureBridge.requestScreenRecording()
        refreshPermissions()
        if permissions.screenRecording {
            refreshTargetsIfNeeded(minInterval: 0)
        } else {
            CaptureBridge.openScreenRecordingSettings()
        }
    }

    func requestAccessibilityPermission() {
        _ = CaptureBridge.requestAccessibility()
        refreshPermissions()
        if !permissions.accessibility {
            CaptureBridge.openAccessibilitySettings()
        }
    }

    func openScreenRecordingSettings() {
        CaptureBridge.openScreenRecordingSettings()
    }

    func openAccessibilitySettings() {
        CaptureBridge.openAccessibilitySettings()
    }

    func refreshWindows() {
        let fetched = dependencies.listWindows()
        windows = fetched
        lastTargetsRefreshUptime = dependencies.uptime()
        if let current = selectedWindowId, fetched.contains(where: { $0.windowId == current }) {
            return
        }
        let ownPid = dependencies.selfPid()
        selectedWindowId = fetched.first(where: { $0.pid != ownPid })?.windowId ?? fetched.first?.windowId
    }

    func refreshDisplays() {
        let fetched = dependencies.listDisplays()
        displays = fetched
        lastTargetsRefreshUptime = dependencies.uptime()
        if let current = selectedDisplayId, fetched.contains(where: { $0.displayId == current }) {
            return
        }
        selectedDisplayId = fetched.first(where: \.isMain)?.displayId ?? fetched.first?.displayId
    }

    private func refreshTargetsIfNeeded(minInterval: TimeInterval) {
        let now = dependencies.uptime()
        if minInterval > 0,
           let last = lastTargetsRefreshUptime,
           (now - last) < minInterval {
            return
        }
        refreshWindows()
        refreshDisplays()
    }

    private func refreshSessionsIfNeeded(minInterval: TimeInterval) {
        let now = dependencies.uptime()
        if minInterval > 0,
           let last = lastSessionsRefreshUptime,
           (now - last) < minInterval {
            return
        }
        lastSessionsRefreshUptime = now
        Task {
            await refreshSessionsAsync()
        }
    }

    private func clearIdleTargets() {
        windows = []
        displays = []
        lastTargetsRefreshUptime = nil
    }

    func refreshSessions() {
        Task { await refreshSessionsAsync() }
    }

    func refreshSessionsAsync() async {
        sessionRefreshGeneration += 1
        let generation = sessionRefreshGeneration
        let rootURL = runtimePaths.sessionsRootURL
        let loaded = await Task.detached(priority: .userInitiated) {
            StudioSessionLoader.loadSessions(in: rootURL)
        }.value
        guard generation == sessionRefreshGeneration, rootURL == runtimePaths.sessionsRootURL else { return }
        applyLoadedSessions(loaded)
    }

    private func applyLoadedSessions(_ loaded: [StudioSessionSummary]) {
        preserveSelectedWebcamLayoutBeforeSwitch()
        sessions = loaded
        if let current = selectedSessionId,
           let matched = loaded.first(where: { $0.sessionId == current }) {
            loadPlayer(for: matched)
            loadWebcamLayout(for: matched)
        } else if let first = loaded.first {
            selectedSessionId = first.sessionId
            loadPlayer(for: first)
            loadWebcamLayout(for: first)
        } else {
            selectedSessionId = nil
            loadWebcamLayout(for: nil)
            reviewItemLoad?.cancel()
            player.replaceCurrentItem(with: nil)
        }
    }

    func selectSession(_ session: StudioSessionSummary) {
        preserveSelectedWebcamLayoutBeforeSwitch()
        selectedSessionId = session.sessionId
        previewModeEdited = session.editedVideoURL != nil
        loadWebcamLayout(for: session)
        loadPlayer(for: session)
    }

    func updatePreviewSource(edited: Bool) {
        previewModeEdited = edited
        if let session = selectedSession {
            loadPlayer(for: session)
        }
    }

    private func loadPlayer(for session: StudioSessionSummary) {
        reviewItemLoad?.cancel()
        reviewAudioTrackIDs = [:]
        guard !session.blocksUnverifiedPlayback else {
            player.replaceCurrentItem(with: nil)
            return
        }
        let targetURL: URL?
        if previewModeEdited, let edited = session.editedVideoURL, FileManager.default.fileExists(atPath: edited.path) {
            targetURL = edited
        } else if FileManager.default.fileExists(atPath: session.rawVideoURL.path) {
            targetURL = session.rawVideoURL
        } else {
            targetURL = session.preferredPlaybackURL
        }

        guard let targetURL else {
            player.replaceCurrentItem(with: nil)
            return
        }
        guard targetURL == session.rawVideoURL, let tracks = session.manifest.audioTracks, !tracks.isEmpty else {
            player.replaceCurrentItem(with: AVPlayerItem(url: targetURL))
            return
        }
        player.replaceCurrentItem(with: nil)
        reviewItemLoad = Task { [weak self] in
            do {
                let asset = AVURLAsset(url: targetURL)
                let trackIDs = try await StudioPlaybackAudio.trackIDs(asset: asset, descriptors: tracks)
                guard !Task.isCancelled, let self else { return }
                let item = AVPlayerItem(asset: asset)
                reviewAudioTrackIDs = trackIDs
                item.audioMix = StudioPlaybackAudio.mix(trackIDs, muted: reviewMutedAudio[session.sessionDir] ?? [])
                player.replaceCurrentItem(with: item)
            } catch {
                guard !Task.isCancelled else { return }
                self?.lastErrorMessage = error.localizedDescription
            }
        }
    }

    func setReviewAudioMuted(_ muted: Bool, source: StudioAudioSource, session: StudioSessionSummary) {
        guard selectedSession?.sessionDir == session.sessionDir else { return }
        var sources = reviewMutedAudio[session.sessionDir] ?? []
        if muted { sources.insert(source) } else { sources.remove(source) }
        reviewMutedAudio[session.sessionDir] = sources
        if !reviewAudioTrackIDs.isEmpty {
            player.currentItem?.audioMix = StudioPlaybackAudio.mix(reviewAudioTrackIDs, muted: sources)
        }
    }

    func installRecordingShortcuts() {
        unavailableShortcuts = StudioRecordingShortcuts.shared.install { [weak self] id in
            guard let self, !regionPicker.isPresented else { return }
            if id == 1 {
                if recordingState.isRecording { stopRecording() }
                else if !recordingState.isBusy { startRecording() }
            } else if id == 2 { selectRegionAndRecord() }
        }
    }

    func selectRegionAndRecord() {
        guard !recordingState.isBusy, !regionPicker.isPresented else { return }
        refreshPermissions()
        guard permissions.screenRecording else {
            requestScreenRecordingPermission()
            return
        }
        regionPicker.present { [weak self] displayID, rect in
            guard let self, !recordingState.isBusy else { return }
            refreshDisplays()
            guard let display = displays.first(where: { $0.displayId == displayID }) else {
                lastErrorMessage = "所选显示器已断开，请重新框选。"
                return
            }
            startRecordingWithOptions(excludeSelf: false, extraExcludeBundleIds: [], maxPixelWidth: 3840,
                                      regionDisplay: display, region: rect,
                                      requestedCameraDeviceID: StudioWebcamCaptureSelection.resolve(
                                        isProgrammatic: false, requestedProgrammaticDeviceID: nil,
                                        guiEnabled: webcamRecordingEnabled, guiSelectedDeviceID: selectedWebcamDeviceID),
                                      cameraLayout: webcamRecordingEnabled ? webcamRecordingLayout : nil)
        }
    }

    func startRecording() {
        startRecordingWithOptions(
            excludeSelf: false, extraExcludeBundleIds: [], maxPixelWidth: 3840,
            requestedCameraDeviceID: StudioWebcamCaptureSelection.resolve(
                isProgrammatic: false, requestedProgrammaticDeviceID: nil,
                guiEnabled: webcamRecordingEnabled, guiSelectedDeviceID: selectedWebcamDeviceID),
            cameraLayout: webcamRecordingEnabled ? webcamRecordingLayout : nil
        )
    }

    private func startRecordingWithOptions(
        excludeSelf: Bool,
        extraExcludeBundleIds: [String],
        maxPixelWidth: Int,
        regionDisplay: StudioDisplayInfo? = nil, region: CGRect? = nil,
        requestedAudio: StudioCaptureAudioOptions? = nil,
        requestedCameraDeviceID: String? = nil,
        cameraLayout: StudioWebcamLayout? = nil,
        isProgrammatic: Bool = false
    ) {
        guard !recordingState.isBusy, !regionPicker.isPresented else { return }
        guard !microphoneMeter.isRunning else {
            lastErrorMessage = "请先结束麦克风电平测试，再开始录制。"
            return
        }
        let cameraDeviceID = requestedCameraDeviceID
        if cameraLayout != nil && cameraDeviceID == nil {
            lastErrorMessage = "请先选择摄像头，或关闭摄像头录制。"
            refreshWebcamDevices()
            return
        }
        lastErrorMessage = nil
        statusBannerMessage = nil

        refreshPermissions()
        guard permissions.screenRecording else {
            lastErrorMessage = "请先在「系统设置 → 隐私与安全性 → 屏幕录制」中勾选 Agent Screen Studio，再重新启动录制。"
            _ = CaptureBridge.requestScreenRecording()
            return
        }

        let target: StudioCaptureTarget
        let targetTitle: String
        let mode: StudioCaptureMode = regionDisplay == nil ? captureMode : .display
        switch mode {
        case .window:
            if selectedWindow == nil {
                refreshWindows()
            }
            guard let win = selectedWindow else {
                lastErrorMessage = "请先从左侧列表选择一个需要录制的窗口。"
                return
            }
            target = .window(win)
            targetTitle = win.displayTitle
            activeWindowInfo = win
            activeDisplayInfo = nil

        case .display:
            if selectedDisplay == nil {
                refreshDisplays()
            }
            guard let display = regionDisplay ?? selectedDisplay else {
                lastErrorMessage = "请先选择一个需要录制的全屏显示器。"
                return
            }
            var excluded: [String] = []
            if excludeSelf {
                excluded.append("com.agentscreenstudio.app")
                if let bundleId = Bundle.main.bundleIdentifier,
                   !bundleId.isEmpty,
                   bundleId != "com.agentscreenstudio.app" {
                    excluded.append(bundleId)
                }
            }
            for bid in extraExcludeBundleIds {
                let trimmed = bid.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty, !excluded.contains(trimmed) {
                    excluded.append(trimmed)
                }
            }
            target = .display(display, excludeBundleIds: excluded, maxPixelWidth: maxPixelWidth, region: region)
            targetTitle = region.map { "选区 · \(Int($0.width)) × \(Int($0.height)) pt" } ?? display.displayTitle
            activeWindowInfo = nil
            activeDisplayInfo = display
        }

        guard let agentCaptureURL = runtimePaths.agentCaptureURL else {
            activeWindowInfo = nil
            activeDisplayInfo = nil
            lastErrorMessage = "未找到原生捕获内核 agent-capture，请确认打包完整性或配置路径。"
            return
        }

        let sessionsRoot = runtimePaths.sessionsRootURL
        do {
            try FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)
        } catch {
            activeWindowInfo = nil
            activeDisplayInfo = nil
            lastErrorMessage = "无法创建会话输出目录 \(sessionsRoot.path): \(error.localizedDescription)"
            return
        }

        let stamp = Self.sessionFolderStamp()
        let outDir = sessionsRoot.appendingPathComponent("sess_\(stamp)", isDirectory: true)

        recordingState = .starting
        interruptedAudio = []
        elapsedSeconds = 0
        focusMarkCount = 0
        manualMarkSeq = 0
        autoClickSeq = 0
        activeSessionDir = outDir
        activeCaptureMode = mode
        activeRegion = region

        let cameraPreviewDirectory: URL?
        if cameraDeviceID != nil && !isProgrammatic {
            do {
                cameraPreviewDirectory = try prepareWebcamLivePreview()
            } catch {
                webcamPreviewFeed.stop()
                webcamPreviewWindow?.hide()
                cameraPreviewDirectory = nil
                statusBannerMessage = "实时预览不可用，摄像头与屏幕录制仍将继续：\(error.localizedDescription)"
            }
        } else {
            stopWebcamLivePreview()
            cameraPreviewDirectory = nil
        }

        do {
            let controller = try ActiveCaptureSessionController(
                agentCaptureURL: agentCaptureURL,
                target: target,
                outDir: outDir,
                fps: captureFPS,
                hideCursor: !captureSystemCursor,
                audio: requestedAudio ?? StudioCaptureAudioOptions(system: recordSystemAudio, microphoneID: recordMicrophoneID),
                cameraDeviceID: cameraDeviceID,
                cameraPreviewDirectory: cameraPreviewDirectory,
                onReady: { [weak self] sessionId, _, _ in
                    self?.handleSessionReady(sessionId: sessionId, windowTitle: targetTitle)
                    if cameraDeviceID != nil {
                        do { try cameraLayout?.save(to: outDir) }
                        catch { self?.lastErrorMessage = "录制已开始，但无法保存摄像头样式：\(error.localizedDescription)" }
                    }
                },
                onStopped: { [weak self] _ in
                    self?.handleSessionStopped()
                },
                onFailure: { [weak self] message in
                    self?.handleSessionFailed(message: message)
                },
                onAudioWarning: { [weak self] source, interrupted in
                    guard let self, activeSessionDir == outDir,
                          recordingState.isRecording else { return }
                    if interrupted { interruptedAudio.insert(source) } else { interruptedAudio.remove(source) }
                },
                onCameraWarning: { [weak self] message, interrupted in
                    guard let self, activeSessionDir == outDir else { return }
                    webcamPreviewFeed.receiveCameraWarning(message, interrupted: interrupted)
                    if interrupted {
                        statusBannerMessage = "摄像头中断：\(message)。屏幕录制继续。"
                    } else {
                        statusBannerMessage = message
                    }
                },
                onCameraPreviewWarning: { [weak self] message in
                    guard let self, activeSessionDir == outDir else { return }
                    handleCameraPreviewWarning(message)
                }
            )
            activeController = controller
        } catch {
            stopWebcamLivePreview()
            recordingState = .idle
            activeController = nil
            activeSessionDir = nil
            activeWindowInfo = nil
            activeDisplayInfo = nil
            lastErrorMessage = "启动 agent-capture 失败: \(error.localizedDescription)"
        }
    }

    func stopRecording() {
        guard recordingState.isRecording, let controller = activeController else { return }
        lastErrorMessage = nil
        recordingState = .stopping
        stopTimerAndMonitors(controller: controller)
        controller.sendStop()
    }

    func markQuickFocusAtCenterOrCursor() {
        guard recordingState.isRecording, let controller = activeController else { return }

        manualMarkSeq += 1
        let actionId = "gui_mark_\(manualMarkSeq)"

        switch activeCaptureMode {
        case .window:
            guard let win = activeWindowInfo else { return }
            if let quartzPt = CGEvent(source: nil)?.location,
               let bounds = CaptureBridge.lookupSingleWindowBounds(windowId: win.windowId, targetPid: win.pid) ?? Optional(win.bounds),
               let mapped = ClickFocusMapper.mapClickToFocus(quartzPoint: quartzPt, windowBounds: bounds) {
                controller.sendFocusEvent(
                    actionId: actionId,
                    phase: "mark",
                    bbox: mapped.bbox,
                    cursor: mapped.cursor,
                    click: false,
                    semanticLabel: "焦点定位 #\(manualMarkSeq)",
                    space: "window_norm"
                )
            } else {
                controller.sendFocusEvent(
                    actionId: actionId,
                    phase: "mark",
                    bbox: StudioRectBox(x: 0.30, y: 0.30, w: 0.40, h: 0.40),
                    cursor: StudioPoint2D(x: 0.5, y: 0.5),
                    click: false,
                    semanticLabel: "中心局部焦点 #\(manualMarkSeq)",
                    space: "window_norm"
                )
            }

        case .display:
            guard let display = activeDisplayInfo else { return }
            let bounds = ActiveCaptureSessionController.effectiveCaptureBounds(for: display, region: activeRegion)
            if let quartzPt = CGEvent(source: nil)?.location,
               let mapped = ClickFocusMapper.mapClickToFocus(quartzPoint: quartzPt, windowBounds: bounds) {
                controller.sendFocusEvent(
                    actionId: actionId,
                    phase: "mark",
                    bbox: mapped.bbox,
                    cursor: mapped.cursor,
                    click: false,
                    semanticLabel: "屏幕焦点定位 #\(manualMarkSeq)",
                    space: "display_norm",
                    origin: "agent"
                )
            } else {
                controller.sendFocusEvent(
                    actionId: actionId,
                    phase: "mark",
                    bbox: StudioRectBox(x: 0.30, y: 0.30, w: 0.40, h: 0.40),
                    cursor: StudioPoint2D(x: 0.5, y: 0.5),
                    click: false,
                    semanticLabel: "屏幕中心焦点 #\(manualMarkSeq)",
                    space: "display_norm",
                    origin: "agent"
                )
            }
        }

        focusMarkCount += 1
        statusBannerMessage = "已记录局部放大焦点 #\(manualMarkSeq)"
    }

    func markOverviewReset() {
        guard recordingState.isRecording, let controller = activeController else { return }
        manualMarkSeq += 1
        controller.sendFocusEvent(
            actionId: "gui_overview_\(manualMarkSeq)",
            phase: "overview",
            semanticLabel: "全景视角"
        )
        focusMarkCount += 1
        statusBannerMessage = "已记录切回全景关键点"
    }

    func reexportSelectedSession() {
        guard let session = selectedSession else { return }
        Task {
            do {
                try flushSelectedWebcamLayout()
                let draft = try await StudioClipDraft.loadAsync(from: session.sessionDir, durationMs: Int(clamping: session.manifest.durationMs))
                _ = try await exportEditorDraft(draft, session: session)
            } catch {
                lastErrorMessage = "无法读取剪辑或导出设置：\(error.localizedDescription)"
            }
        }
    }

    func exportEditorDraft(_ draft: StudioClipDraft, session: StudioSessionSummary) async throws -> URL {
        try flushSelectedWebcamLayout()
        let options = try currentExportOptions(sourceRanges: draft.customRanges)
        let result = await runExportReturningResult(for: session.sessionDir, switchToSessionsTab: false,
                                                   optionsOverride: options, draft: draft)
        let response = try result.get()
        guard let path = response.encodedVideoPath else { throw CaptureBridgeError.processFailed("没有生成成片") }
        return URL(fileURLWithPath: path)
    }

    func saveEditedVideoAs(_ session: StudioSessionSummary) {
        guard session.editedCopyURL != nil else {
            lastErrorMessage = "没有可直接另存的成片，请从剪辑器重新导出。"
            return
        }
        let panel = NSSavePanel()
        panel.title = "导出成片副本"
        panel.nameFieldStringValue = "\(session.sessionId)-screen-edited.mp4"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        Task {
            do {
                try await StudioMovieExport.copyExistingEdit(in: session.sessionDir, to: destination)
                statusBannerMessage = "已保存到 \(destination.path)"
            } catch { lastErrorMessage = "保存副本失败：\(error.localizedDescription)" }
        }
    }

    func revealSelectedSessionInFinder() {
        guard let session = selectedSession else { return }
        let target = session.preferredPlaybackURL ?? session.sessionDir
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func revealSessionInFinder(_ session: StudioSessionSummary) {
        let target = session.preferredPlaybackURL ?? session.sessionDir
        NSWorkspace.shared.activateFileViewerSelecting([target])
    }

    func chooseSessionsRootDirectory() {
        let panel = NSOpenPanel()
        panel.title = "选择录屏会话存储目录"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.directoryURL = runtimePaths.sessionsRootURL
        if panel.runModal() == .OK, let chosen = panel.url {
            UserDefaults.standard.set(chosen.path, forKey: RuntimePathResolver.sessionsDirDefaultsKey)
            runtimePaths = RuntimePathResolver.resolve()
            refreshSessions()
            statusBannerMessage = "已切换会话目录到 \(chosen.path)"
        }
    }

    func copyMcpConfigToPasteboard() {
        do {
            let configuration = try StudioMCPConfiguration.json(for: runtimePaths)
            let pasteboard = NSPasteboard.general
            pasteboard.clearContents()
            guard pasteboard.setString(configuration, forType: .string) else {
                lastErrorMessage = "无法写入剪贴板。"
                return
            }
            statusBannerMessage = "已复制本机 MCP 配置到剪贴板"
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    private func handleSessionReady(sessionId: String, windowTitle: String) {
        recordingState = .recording(sessionId: sessionId, windowTitle: windowTitle)
        recordingStartDate = Date()
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.tickElapsed()
            }
        }

        if (autoFocusOnClick || showClickEffects), let controller = activeController {
            controller.installClickObserver(resolveFocusBox: autoFocusOnClick) { [weak self] focus in
                self?.handleObservedDesktopClick(focus)
            }
        }
        statusBannerMessage = autoFocusOnClick
            ? (activeCaptureMode == .display
                ? "多应用录屏已开始：前台应用切换与点击将自动记录焦点"
                : "录制已开始：点击目标窗口将自动记录焦点")
            : (showClickEffects ? "录制已开始：点击位置将用于成片的点击反馈" : "录制已开始：可手动标记焦点")

        let result = ControlRecordStartResult(
            ok: true,
            sessionId: sessionId,
            sessionDir: activeSessionDir?.path ?? "",
            windowId: activeCaptureMode == .window ? (activeWindowInfo?.windowId ?? 0) : 0,
            captureMode: activeCaptureMode.rawValue,
            displayId: activeCaptureMode == .display ? activeDisplayInfo?.displayId : nil
        )
        let continuations = pendingReadyContinuations
        pendingReadyContinuations.removeAll()
        for cont in continuations {
            cont.resume(returning: result)
        }
    }

    private func handleObservedDesktopClick(_ focus: ObservedClickFocus) {
        guard recordingState.isRecording, let controller = activeController else { return }
        autoClickSeq += 1
        controller.sendFocusEvent(
            actionId: "click_\(autoClickSeq)",
            phase: "mark",
            bbox: autoFocusOnClick ? focus.bbox : nil,
            cursor: focus.cursor,
            click: true,
            semanticLabel: "交互点击 #\(autoClickSeq)",
            space: focus.space,
            appBundleId: focus.appBundleId,
            appPid: focus.appPid,
            windowId: focus.windowId,
            origin: activeCaptureMode == .display ? "agent" : nil
        )
        if autoFocusOnClick { focusMarkCount += 1 }
    }

    private func handleSessionStopped() {
        let sessionDir = activeSessionDir
        let override = programmaticExportOverride
        let shouldExport = override?.export ?? autoExportOnStop
        let overrideOptions = override?.options
        programmaticExportOverride = nil
        cleanupActiveSession()

        guard let sessionDir else {
            recordingState = .idle
            refreshSessions()
            resolvePendingStops(throwing: CaptureBridgeError.processFailed("Missing active session directory on stop"))
            return
        }

        // An explicit stop-from-control request must be fulfilled by THIS session,
        // even when the user starts a second recording during the first export.
        let waiters = pendingStopContinuations
        pendingStopContinuations.removeAll()
        let options = Result { try overrideOptions ?? currentExportOptions() }
        recordingState = .stopping
        statusBannerMessage = "录制已停止，正在打开已保存的会话"
        Task {
            let loaded = await Task.detached(priority: .userInitiated) {
                StudioSessionLoader.loadSingleSession(at: sessionDir)
            }.value
            guard let loaded, FileManager.default.fileExists(atPath: loaded.rawVideoURL.path) else {
                recordingState = .idle
                let message = "无法确认原片已保存，请检查会话目录：" + sessionDir.path
                lastErrorMessage = message
                waiters.forEach { $0.resume(throwing: CaptureBridgeError.processFailed(message)) }
                refreshSessions()
                return
            }
            sessionRefreshGeneration += 1
            sessions.removeAll { $0.sessionId == loaded.sessionId }
            sessions.insert(loaded, at: 0)
            selectSession(loaded)
            selectedSection = .sessions
            recordingState = .idle
            statusBannerMessage = shouldExport ? "原片已保存，可继续录制；成片将在后台生成" : "原片已保存，可在会话中生成成片"
            let stopResult: (StudioExportResponse?) -> ControlRecordStopResult = { res in
                ControlRecordStopResult(ok: true, sessionId: loaded.sessionId, sessionDir: sessionDir.path,
                    manifestPath: sessionDir.appendingPathComponent("manifest.json").path,
                    cameraPlanPath: res?.cameraPlanPath, timelineProjectPath: res?.timelineProjectPath,
                    encodedVideoPath: res?.encodedVideoPath, durationMs: loaded.manifest.durationMs,
                    sourceDurationMs: res?.sourceDurationMs, editedDurationMs: res?.editedDurationMs,
                    eventCount: res?.eventCount ?? loaded.eventCount, zoomSegmentCount: res?.zoomSegmentCount ?? loaded.zoomSegmentCount)
            }
            guard shouldExport else {
                waiters.forEach { $0.resume(returning: stopResult(nil)) }
                return
            }
            let previous = automaticExportTail
            let jobID = UUID()
            lastAutomaticExportID = jobID
            automaticExportTail = Task {
                await previous?.value
                defer {
                    if lastAutomaticExportID == jobID { automaticExportTail = nil; lastAutomaticExportID = nil }
                }
                do {
                    let res = try await runExportReturningResult(for: sessionDir, switchToSessionsTab: false,
                        optionsOverride: options.get(), backgroundStop: true).get()
                    waiters.forEach { $0.resume(returning: stopResult(res)) }
                } catch {
                    let message = "原片已保存至 " + sessionDir.path + "。成片导出失败，可在会话中重试：" + error.localizedDescription
                    lastErrorMessage = message
                    waiters.forEach { $0.resume(throwing: CaptureBridgeError.processFailed(message)) }
                }
            }
        }
    }

    private func handleSessionFailed(message: String) {
        cleanupActiveSession()
        programmaticExportOverride = nil
        recordingState = .idle
        lastErrorMessage = message
        refreshSessions()

        let error = CaptureBridgeError.processFailed(message)
        let readyConts = pendingReadyContinuations
        pendingReadyContinuations.removeAll()
        for cont in readyConts {
            cont.resume(throwing: error)
        }
        resolvePendingStops(throwing: error)
    }

    private func resolvePendingStops(throwing error: Error) {
        let continuations = pendingStopContinuations
        pendingStopContinuations.removeAll()
        for cont in continuations {
            cont.resume(throwing: error)
        }
    }

    private func cleanupActiveSession() {
        interruptedAudio = []
        stopWebcamLivePreview()
        if let controller = activeController {
            stopTimerAndMonitors(controller: controller)
        }
        activeController = nil
        activeSessionDir = nil
        activeWindowInfo = nil
        activeDisplayInfo = nil
        recordingStartDate = nil
    }

    private func stopTimerAndMonitors(controller: ActiveCaptureSessionController) {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        controller.removeClickObserver()
    }

    private func tickElapsed() {
        guard let start = recordingStartDate, recordingState.isRecording else { return }
        elapsedSeconds = Date().timeIntervalSince(start)
    }

    func currentExportOptions(sourceRanges: [StudioSourceRange]? = nil) throws -> StudioExportOptions {
        let startTrimmed = sourceRanges == nil ? trimStartMsText.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        let endTrimmed = sourceRanges == nil ? trimEndMsText.trimmingCharacters(in: .whitespacesAndNewlines) : ""

        var parsedStart: Int?
        if !startTrimmed.isEmpty {
            guard let v = Int(startTrimmed), v >= 0 else {
                throw CaptureBridgeError.processFailed("片头裁剪起点 (ms) 必须为非负整数")
            }
            parsedStart = v
        }

        var parsedEnd: Int?
        if !endTrimmed.isEmpty {
            guard let v = Int(endTrimmed), v > 0 else {
                throw CaptureBridgeError.processFailed("片尾裁剪终点 (ms) 必须为正整数")
            }
            parsedEnd = v
        }

        if let s = parsedStart, let e = parsedEnd, e <= s {
            throw CaptureBridgeError.processFailed("片尾裁剪终点 (\(e)ms) 必须大于片头起点 (\(s)ms)")
        }

        return StudioExportOptions(
            resolution: resolutionPreset,
            fps: captureFPS,
            paddingRatio: paddingRatio,
            backgroundHex: backgroundHex,
            maxZoom: maxZoom,
            cameraStyle: cameraStyle,
            wallpaper: wallpaper,
            cornerRadiusPx: min(24.0, max(0.0, cornerRadiusPx)),
            motionBlurStrength: min(0.6, max(0.0, motionBlurStrength)),
            autoTrimIdle: autoTrimIdle,
            idleSpeedup: idleSpeedup,
            trimStartMs: parsedStart,
            trimEndMs: parsedEnd,
            showClickEffects: showClickEffects,
            clickEffectStyle: clickEffectStyle,
            sourceRanges: sourceRanges,
            fastEncode: fastExport
        )
    }

    private func runExportReturningResult(
        for sessionDir: URL,
        switchToSessionsTab: Bool,
        optionsOverride: StudioExportOptions? = nil,
        draft: StudioClipDraft? = nil,
        backgroundStop: Bool = false
    ) async -> Result<StudioExportResponse, Error> {
        // If a manual export was already running when recording stopped, enqueue
        // automatic work without delaying the saved-session UI or the next recording.
        while backgroundStop && isExportingSession {
            await withCheckedContinuation { exportIdleWaiters.append($0) }
        }
        guard !isExportingSession else {
            return .failure(CaptureBridgeError.processFailed("另一个导出任务正在进行中"))
        }
        runtimePaths = RuntimePathResolver.resolve()

        guard let nodeURL = runtimePaths.nodeURL else {
            let msg = "缺少成片导出组件，请重新安装完整应用。"
            lastErrorMessage = msg
            return .failure(CaptureBridgeError.binaryNotFound(msg))
        }
        guard let exportScriptURL = runtimePaths.exportScriptURL, runtimePaths.ffmpegURL != nil else {
            let msg = "成片导出组件不完整，请重新安装完整应用。"
            lastErrorMessage = msg
            return .failure(CaptureBridgeError.binaryNotFound(msg))
        }

        var exportOptions: StudioExportOptions
        do {
            exportOptions = try optionsOverride ?? currentExportOptions()
            exportOptions.mutedAudioSources = reviewMutedAudio[sessionDir.standardizedFileURL] ?? []
        } catch {
            lastErrorMessage = error.localizedDescription
            return .failure(error)
        }

        isExportingSession = true
        lastErrorMessage = nil
        defer {
            isExportingSession = false
            let waiters = exportIdleWaiters
            exportIdleWaiters.removeAll()
            waiters.forEach { $0.resume() }
        }

        do {
            let res = try await StudioMovieExport.render(
                nodeURL: nodeURL,
                exportScriptURL: exportScriptURL,
                ffmpegURL: runtimePaths.ffmpegURL,
                sessionDir: sessionDir,
                options: exportOptions, draft: draft
            )
            await refreshSessionsAsync()
            if let targetId = res.sessionId,
               (!backgroundStop || (selectedSessionId == targetId && !recordingState.isBusy)),
               let summary = sessions.first(where: { $0.sessionId == targetId }) {
                selectSession(summary)
            }
            if switchToSessionsTab {
                selectedSection = .sessions
            }
            let zoomCount = res.zoomSegmentCount ?? 0
            let renderStats: String
            if let planMs = res.planningMs, let encodingMs = res.encodingMs {
                let encoderName = res.encoder == "h264_videotoolbox" ? "Apple 硬件编码" : "兼容编码"
                renderStats = " · 规划 \(planMs) ms · \(encoderName) \(String(format: "%.1f", Double(encodingMs) / 1000)) 秒"
            } else {
                renderStats = ""
            }
            statusBannerMessage = "MP4 已生成 · \(zoomCount) 段焦点运镜\(renderStats)"
            return .success(res)
        } catch {
            lastErrorMessage = error.localizedDescription
            refreshSessions()
            return .failure(error)
        }
    }

    // MARK: - Loopback Control Bridge API

    private func handleControlRequest(_ request: ControlHTTPRequest) async -> ControlHTTPResponse {
        switch (request.method, request.path) {
        case ("GET", "/v1/status"):
            refreshPermissions()
            let stateText: String
            switch recordingState {
            case .idle: stateText = "idle"
            case .starting: stateText = "starting"
            case .recording: stateText = "recording"
            case .stopping: stateText = "stopping"
            case .exporting: stateText = "exporting"
            }
            let payload = ControlStatusResponse(
                ok: true,
                pid: ProcessInfo.processInfo.processIdentifier,
                bundlePath: Bundle.main.bundlePath,
                permissions: permissions,
                recordingState: stateText,
                elapsedSeconds: elapsedSeconds,
                focusMarkCount: focusMarkCount,
                selectedWindowId: selectedWindowId,
                captureMode: captureMode.rawValue,
                selectedDisplayId: selectedDisplayId
            )
            return .json(payload)

        case ("GET", "/v1/windows"):
            refreshWindows()
            refreshDisplays()
            return .json(ControlWindowsResponse(ok: true, windows: windows, displays: displays))

        case ("GET", "/v1/displays"):
            refreshDisplays()
            return .json(ControlDisplaysResponse(ok: true, displays: displays))

        case ("POST", "/v1/permissions/request"):
            let req = (try? JSONDecoder().decode(ControlPermissionRequestBody.self, from: request.body))
                ?? ControlPermissionRequestBody(kind: "screenRecording")
            let kind = req.kind ?? "screenRecording"
            if kind == "accessibility" {
                requestAccessibilityPermission()
            } else if kind == "both" {
                requestScreenRecordingPermission()
                requestAccessibilityPermission()
            } else {
                requestScreenRecordingPermission()
            }
            refreshPermissions()
            return .json(ControlPermissionsResponse(ok: true, permissions: permissions))

        case ("POST", "/v1/window/hide"):
            for win in NSApp.windows where win.level == .normal {
                win.orderOut(nil)
            }
            return .json(ControlSimpleOkResponse(ok: true))

        case ("POST", "/v1/window/show"):
            NSApp.activate(ignoringOtherApps: true)
            for win in NSApp.windows where win.level == .normal {
                win.makeKeyAndOrderFront(nil)
            }
            return .json(ControlSimpleOkResponse(ok: true))

        case ("POST", "/v1/record/start"):
            guard let body = try? JSONDecoder().decode(ControlRecordStartBody.self, from: request.body) else {
                return .error(code: "INVALID_ARGUMENT", message: "Expected JSON body with windowId or displayId")
            }
            do {
                let result = try await startRecordingProgrammatic(body)
                return .json(result)
            } catch let argErr as ControlArgumentError {
                return .error(code: "INVALID_ARGUMENT", message: argErr.message)
            } catch {
                return .error(code: "RECORD_START_FAILED", message: error.localizedDescription, statusCode: 409, statusText: "Conflict")
            }

        case ("POST", "/v1/record/inspect"):
            let body = (try? JSONDecoder().decode(ControlRecordInspectBody.self, from: request.body))
                ?? ControlRecordInspectBody(query: nil, maxDepth: nil, limit: nil)
            guard recordingState.isRecording, let controller = activeController else {
                return .error(code: "INVALID_STATE", message: "No active recording session", statusCode: 409, statusText: "Conflict")
            }
            var cmd: [String: Any] = ["op": "inspect"]
            if let q = body.query { cmd["query"] = q }
            if let d = body.maxDepth { cmd["maxDepth"] = d }
            if let l = body.limit { cmd["limit"] = l }
            do {
                let rawData = try await controller.sendCommandAndAwaitRawResult(cmd, timeoutSeconds: 15.0)
                return ControlHTTPResponse(statusCode: 200, statusText: "OK", body: rawData)
            } catch {
                return .error(code: "INSPECT_FAILED", message: error.localizedDescription, statusCode: 500, statusText: "Internal Server Error")
            }

        case ("POST", "/v1/record/act"):
            guard let body = try? JSONDecoder().decode(ControlRecordActBody.self, from: request.body) else {
                return .error(code: "INVALID_ARGUMENT", message: "Expected JSON act payload with action")
            }
            guard recordingState.isRecording, let controller = activeController else {
                return .error(code: "INVALID_STATE", message: "No active recording session", statusCode: 409, statusText: "Conflict")
            }
            var cmd: [String: Any] = [
                "op": "act",
                "action": body.action
            ]
            if let space = body.space { cmd["space"] = space }
            if let x = body.x { cmd["x"] = x }
            if let y = body.y { cmd["y"] = y }
            if let text = body.text { cmd["text"] = text }
            if let deltaY = body.deltaY { cmd["deltaY"] = deltaY }
            if let durationMs = body.durationMs { cmd["durationMs"] = durationMs }
            if let expectedEpoch = body.expectedGeometryEpoch { cmd["expectedGeometryEpoch"] = expectedEpoch }
            do {
                let rawData = try await controller.sendCommandAndAwaitRawResult(cmd, timeoutSeconds: 20.0)
                return ControlHTTPResponse(statusCode: 200, statusText: "OK", body: rawData)
            } catch {
                return .error(code: "ACT_FAILED", message: error.localizedDescription, statusCode: 500, statusText: "Internal Server Error")
            }

        case ("POST", "/v1/record/focus"):
            guard let body = try? JSONDecoder().decode(ControlRecordFocusBody.self, from: request.body) else {
                return .error(code: "INVALID_ARGUMENT", message: "Expected JSON focus payload with phase")
            }
            guard recordingState.isRecording, let controller = activeController else {
                return .error(code: "INVALID_STATE", message: "No active recording session", statusCode: 409, statusText: "Conflict")
            }
            manualMarkSeq += 1
            let actionId = body.actionId ?? "ctrl_mark_\(manualMarkSeq)"
            controller.sendFocusEvent(
                actionId: actionId,
                phase: body.phase,
                bbox: body.bbox,
                cursor: body.cursor,
                click: body.click,
                semanticLabel: body.semanticLabel,
                space: body.space ?? (activeCaptureMode == .display ? "display_norm" : "window_norm"),
                appBundleId: body.appBundleId,
                appPid: body.appPid,
                windowId: body.windowId,
                origin: body.origin ?? (activeCaptureMode == .display ? "agent" : nil)
            )
            focusMarkCount += 1
            return .json(ControlRecordFocusResult(ok: true, actionId: actionId, focusMarkCount: focusMarkCount))

        case ("POST", "/v1/record/stop"):
            let body: ControlRecordStopBody?
            if request.body.isEmpty {
                body = nil
            } else {
                guard let decoded = try? JSONDecoder().decode(ControlRecordStopBody.self, from: request.body) else {
                    return .error(code: "INVALID_ARGUMENT", message: "Malformed JSON body for /v1/record/stop")
                }
                body = decoded
            }
            do {
                let stopExportOptions = try resolveControlExportOptions(from: body)
                let result = try await stopRecordingProgrammatic(
                    export: body?.export ?? true,
                    options: stopExportOptions
                )
                return .json(result)
            } catch let argErr as ControlArgumentError {
                return .error(code: "INVALID_ARGUMENT", message: argErr.message)
            } catch {
                return .error(code: "RECORD_STOP_FAILED", message: error.localizedDescription, statusCode: 500, statusText: "Internal Server Error")
            }

        default:
            return .error(code: "NOT_FOUND", message: "Unsupported endpoint \(request.method) \(request.path)", statusCode: 404, statusText: "Not Found")
        }
    }

    private func resolveControlExportOptions(from body: ControlRecordStopBody?) throws -> StudioExportOptions? {
        guard let body else { return nil }
        var opts = try currentExportOptions()
        if let rawStyle = body.cameraStyle {
            guard let style = ExportCameraStyle(rawValue: rawStyle) else {
                throw ControlArgumentError(message: "Invalid cameraStyle '\(rawStyle)'")
            }
            opts.cameraStyle = style
            cameraStyle = style
        }
        if let rawWallpaper = body.wallpaper {
            guard let wp = ExportWallpaperPreset(rawValue: rawWallpaper) else {
                throw ControlArgumentError(message: "Invalid wallpaper '\(rawWallpaper)'")
            }
            opts.wallpaper = wp
            wallpaper = wp
        }
        if let radius = body.cornerRadiusPx {
            guard radius.isFinite, radius >= 0, radius <= 24 else {
                throw ControlArgumentError(message: "cornerRadiusPx must be within 0..24")
            }
            opts.cornerRadiusPx = radius
            cornerRadiusPx = radius
        }
        if let blur = body.motionBlurStrength {
            guard blur.isFinite, blur >= 0, blur <= 0.6 else {
                throw ControlArgumentError(message: "motionBlurStrength must be within 0..0.6")
            }
            opts.motionBlurStrength = blur
            motionBlurStrength = blur
        }
        if let autoTrim = body.autoTrimIdle {
            opts.autoTrimIdle = autoTrim
            autoTrimIdle = autoTrim
        }
        if let speedup = body.idleSpeedup {
            guard speedup.isFinite, (speedup == 1.0 || (speedup >= 1.5 && speedup <= 2.5)) else {
                throw ControlArgumentError(message: "idleSpeedup must be 1.0 or within 1.5..2.5")
            }
            opts.idleSpeedup = speedup
            idleSpeedup = speedup
        }
        if let trimStart = body.trimStartMs {
            guard trimStart >= 0 else {
                throw ControlArgumentError(message: "trimStartMs must be >= 0")
            }
            opts.trimStartMs = trimStart
            trimStartMsText = String(trimStart)
        }
        if let trimEnd = body.trimEndMs {
            guard trimEnd > 0 else {
                throw ControlArgumentError(message: "trimEndMs must be > 0")
            }
            opts.trimEndMs = trimEnd
            trimEndMsText = String(trimEnd)
        }
        if let s = opts.trimStartMs, let e = opts.trimEndMs, e <= s {
            throw ControlArgumentError(message: "trimEndMs (\(e)) must be greater than trimStartMs (\(s))")
        }
        return opts
    }

    private func startRecordingProgrammatic(_ body: ControlRecordStartBody) async throws -> ControlRecordStartResult {
        guard !recordingState.isBusy else {
            throw CaptureBridgeError.processFailed("Recorder is already busy (\(recordingState.label))")
        }

        if body.windowId != nil && body.displayId != nil {
            throw ControlArgumentError(message: "windowId and displayId are mutually exclusive")
        }
        if let cameraDeviceID = body.cameraDeviceID, let alias = body.cameraDeviceId,
           cameraDeviceID != alias {
            throw ControlArgumentError(message: "cameraDeviceID and cameraDeviceId disagree")
        }
        let requestedCameraDeviceID = StudioWebcamCaptureSelection.resolve(
            isProgrammatic: true, requestedProgrammaticDeviceID: body.cameraDeviceID ?? body.cameraDeviceId,
            guiEnabled: webcamRecordingEnabled, guiSelectedDeviceID: selectedWebcamDeviceID)
        if requestedCameraDeviceID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            throw ControlArgumentError(message: "cameraDeviceId must not be empty")
        }

        let resolvedMode: StudioCaptureMode
        if let rawMode = body.captureMode {
            guard let parsedMode = StudioCaptureMode(rawValue: rawMode) else {
                throw ControlArgumentError(message: "Unsupported captureMode '\(rawMode)' (expected 'window' or 'display')")
            }
            resolvedMode = parsedMode
        } else if body.displayId != nil && body.windowId == nil {
            resolvedMode = .display
        } else {
            resolvedMode = .window
        }

        if let maxWidth = body.maxPixelWidth, maxWidth < 2 {
            throw ControlArgumentError(message: "maxPixelWidth must be >= 2")
        }

        refreshPermissions()
        guard permissions.screenRecording else {
            throw CaptureBridgeError.processFailed("Screen Recording permission not granted for AgentScreenStudio.app")
        }

        switch resolvedMode {
        case .window:
            guard let wid = body.windowId else {
                throw ControlArgumentError(message: "windowId is required when captureMode is 'window'")
            }
            refreshWindows()
            guard windows.contains(where: { $0.windowId == wid }) else {
                throw CaptureBridgeError.processFailed("Window \(wid) not found among visible on-screen windows")
            }
            captureMode = .window
            selectedWindowId = wid

        case .display:
            refreshDisplays()
            let targetDid: UInt32
            if let explicitDid = body.displayId {
                guard displays.contains(where: { $0.displayId == explicitDid }) else {
                    throw CaptureBridgeError.processFailed("Display \(explicitDid) not found among active displays")
                }
                targetDid = explicitDid
            } else if let mainOrFirst = displays.first(where: \.isMain)?.displayId ?? displays.first?.displayId {
                targetDid = mainOrFirst
            } else {
                throw CaptureBridgeError.processFailed("No active displays available")
            }
            captureMode = .display
            selectedDisplayId = targetDid
        }

        if let fps = body.fps { captureFPS = fps }
        if let captureCursor = body.captureCursor { captureSystemCursor = captureCursor }
        if let autoFocus = body.autoFocusOnClick { autoFocusOnClick = autoFocus }
        if let autoExport = body.autoExportOnStop { autoExportOnStop = autoExport }
        if let maxZoomVal = body.maxZoom { maxZoom = maxZoomVal }
        if let padVal = body.paddingRatio { paddingRatio = padVal }

        return try await withCheckedThrowingContinuation { continuation in
            pendingReadyContinuations.append(continuation)
            startRecordingWithOptions(
                excludeSelf: body.excludeSelf ?? false,
                extraExcludeBundleIds: body.excludeBundleIds ?? [],
                maxPixelWidth: body.maxPixelWidth ?? 3840,
                requestedAudio: StudioCaptureAudioOptions(system: body.systemAudio ?? false, microphoneID: body.microphoneID),
                requestedCameraDeviceID: requestedCameraDeviceID,
                cameraLayout: requestedCameraDeviceID == nil ? nil : .standard,
                isProgrammatic: true
            )
            if case .idle = recordingState, !pendingReadyContinuations.isEmpty {
                let pending = pendingReadyContinuations
                pendingReadyContinuations.removeAll()
                let msg = lastErrorMessage ?? "Failed to start recording"
                for cont in pending {
                    cont.resume(throwing: CaptureBridgeError.processFailed(msg))
                }
            }
        }
    }

    private func stopRecordingProgrammatic(
        export: Bool,
        options: StudioExportOptions? = nil
    ) async throws -> ControlRecordStopResult {
        guard recordingState.isRecording, activeController != nil else {
            throw CaptureBridgeError.processFailed("No active recording to stop")
        }
        programmaticExportOverride = (export: export, options: options)
        return try await withCheckedThrowingContinuation { continuation in
            pendingStopContinuations.append(continuation)
            stopRecording()
        }
    }

    private static func sessionFolderStamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        let suffix = String(UUID().uuidString.prefix(6)).lowercased()
        return "\(formatter.string(from: Date()))_\(suffix)"
    }
}

private struct ControlArgumentError: Error {
    let message: String
}

private struct ControlStatusResponse: Encodable {
    let ok: Bool
    let pid: Int32
    let bundlePath: String
    let permissions: StudioPermissionStatus
    let recordingState: String
    let elapsedSeconds: TimeInterval
    let focusMarkCount: Int
    let selectedWindowId: UInt32?
    let captureMode: String
    let selectedDisplayId: UInt32?
}

private struct ControlWindowsResponse: Encodable {
    let ok: Bool
    let windows: [StudioWindowInfo]
    let displays: [StudioDisplayInfo]
}

private struct ControlDisplaysResponse: Encodable {
    let ok: Bool
    let displays: [StudioDisplayInfo]
}

private struct ControlPermissionRequestBody: Decodable {
    let kind: String?
}

private struct ControlPermissionsResponse: Encodable {
    let ok: Bool
    let permissions: StudioPermissionStatus
}

private struct ControlSimpleOkResponse: Encodable {
    let ok: Bool
}

private struct ControlRecordStartBody: Decodable {
    let captureMode: String?
    let windowId: UInt32?
    let displayId: UInt32?
    let excludeSelf: Bool?
    let excludeBundleIds: [String]?
    let maxPixelWidth: Int?
    let fps: Int?
    let captureCursor: Bool?
    let systemAudio: Bool?
    let microphoneID: String?
    let cameraDeviceID: String?
    let cameraDeviceId: String?
    let autoFocusOnClick: Bool?
    let autoExportOnStop: Bool?
    let maxZoom: Double?
    let paddingRatio: Double?
}

private struct ControlRecordStartResult: Encodable {
    let ok: Bool
    let sessionId: String
    let sessionDir: String
    let windowId: UInt32
    let captureMode: String
    let displayId: UInt32?
}

private struct ControlRecordFocusBody: Decodable {
    let actionId: String?
    let phase: String
    let bbox: StudioRectBox?
    let cursor: StudioPoint2D?
    let click: Bool?
    let semanticLabel: String?
    let space: String?
    let appBundleId: String?
    let appPid: Int32?
    let windowId: UInt32?
    let origin: String?
}

private struct ControlRecordFocusResult: Encodable {
    let ok: Bool
    let actionId: String
    let focusMarkCount: Int
}

private struct ControlRecordStopBody: Decodable {
    let export: Bool?
    let cameraStyle: String?
    let wallpaper: String?
    let cornerRadiusPx: Double?
    let motionBlurStrength: Double?
    let autoTrimIdle: Bool?
    let idleSpeedup: Double?
    let trimStartMs: Int?
    let trimEndMs: Int?
}

private struct ControlRecordInspectBody: Decodable {
    let query: String?
    let maxDepth: Int?
    let limit: Int?
}

private struct ControlRecordActBody: Decodable {
    let action: String
    let space: String?
    let x: Double?
    let y: Double?
    let text: String?
    let deltaY: Int32?
    let durationMs: Int?
    let expectedGeometryEpoch: Int?
}

private struct ControlRecordStopResult: Encodable {
    let ok: Bool
    let sessionId: String
    let sessionDir: String
    let manifestPath: String
    let cameraPlanPath: String?
    let timelineProjectPath: String?
    let encodedVideoPath: String?
    let durationMs: Int64
    let sourceDurationMs: Int64?
    let editedDurationMs: Int64?
    let eventCount: Int
    let zoomSegmentCount: Int
}
