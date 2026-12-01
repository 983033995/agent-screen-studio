import AppKit
import CoreGraphics
import ScreenCaptureKit
import SwiftUI

// MARK: - Target & Preview State Models

enum StudioPreviewTarget: Equatable, Sendable {
    case none
    case window(windowId: UInt32, pid: Int32, appName: String, title: String, bounds: StudioRectBox)
    case display(displayId: UInt32, title: String, pixelWidth: Int, pixelHeight: Int, scaleFactor: Double, bounds: StudioRectBox)

    var targetKey: String {
        switch self {
        case .none:
            return "none"
        case .window(let windowId, _, _, _, _):
            return "window:\(windowId)"
        case .display(let displayId, _, _, _, _, _):
            return "display:\(displayId)"
        }
    }

    var isDisplay: Bool {
        if case .display = self { return true }
        return false
    }

    var displayName: String {
        switch self {
        case .none:
            return "未选择目标"
        case .window(_, _, let appName, let title, _):
            let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? appName : "\(appName) · \(trimmed)"
        case .display(_, let title, _, _, _, _):
            return title
        }
    }

    var detailLabel: String {
        switch self {
        case .none:
            return ""
        case .window(_, _, _, _, let bounds):
            return "\(Int(bounds.w.rounded())) × \(Int(bounds.h.rounded()))"
        case .display(_, _, let pixelWidth, let pixelHeight, _, let bounds):
            if pixelWidth > 1, pixelHeight > 1 {
                return "\(pixelWidth) × \(pixelHeight)"
            }
            return "\(Int(bounds.w.rounded())) × \(Int(bounds.h.rounded()))"
        }
    }

    var aspectRatio: CGFloat {
        switch self {
        case .none:
            return 16.0 / 9.0
        case .window(_, _, _, _, let bounds):
            guard bounds.w > 1, bounds.h > 1 else { return 16.0 / 10.0 }
            return CGFloat(bounds.w / bounds.h)
        case .display(_, _, let pixelWidth, let pixelHeight, _, let bounds):
            if pixelWidth > 1, pixelHeight > 1 {
                return CGFloat(pixelWidth) / CGFloat(pixelHeight)
            }
            guard bounds.w > 1, bounds.h > 1 else { return 16.0 / 10.0 }
            return CGFloat(bounds.w / bounds.h)
        }
    }
}

enum StudioPreviewState: Equatable, Sendable {
    case permissionRequired
    case emptyTarget
    case standby
    case loading
    case ready
    case pausedSelfRecording
    case unavailable(String)
}

// MARK: - Explicit On-Demand One-Shot Preview Store

@MainActor
final class StudioRecordingPreviewStore: ObservableObject {
    typealias SnapshotFetcher = @Sendable (_ target: StudioPreviewTarget, _ showsCursor: Bool) async throws -> CGImage

    @Published private(set) var latestImage: NSImage?
    @Published private(set) var state: StudioPreviewState = .emptyTarget
    @Published private(set) var isPausedForSelfCapture: Bool = false
    @Published private(set) var isRefreshingSnapshot: Bool = false

    private let snapshotFetcher: SnapshotFetcher
    private var refreshTask: Task<Void, Never>?
    private var requestEpoch: UInt64 = 0
    private var activeTarget: StudioPreviewTarget = .none
    private var activeShowsCursor: Bool = true
    private var activeHasPermission: Bool = false
    private var activeIsRecording: Bool = false

    init(snapshotFetcher: @escaping SnapshotFetcher = StudioRecordingPreviewStore.captureSnapshot) {
        self.snapshotFetcher = snapshotFetcher
    }

    deinit {
        refreshTask?.cancel()
    }

    func update(
        target: StudioPreviewTarget,
        hasPermission: Bool,
        showsCursor: Bool,
        isActive: Bool,
        isActivelyRecording: Bool,
        reduceMotion: Bool
    ) {
        _ = reduceMotion
        guard isActive else {
            stop()
            return
        }

        if !hasPermission {
            cancelTask()
            requestEpoch &+= 1
            activeTarget = target
            activeShowsCursor = showsCursor
            activeHasPermission = false
            activeIsRecording = isActivelyRecording
            isPausedForSelfCapture = false
            latestImage = nil
            state = .permissionRequired
            return
        }

        if case .none = target {
            cancelTask()
            requestEpoch &+= 1
            activeTarget = .none
            activeShowsCursor = showsCursor
            activeHasPermission = true
            activeIsRecording = isActivelyRecording
            isPausedForSelfCapture = false
            latestImage = nil
            state = .emptyTarget
            return
        }

        let targetIdentityChanged = activeTarget.targetKey != target.targetKey
        if targetIdentityChanged {
            cancelTask()
            requestEpoch &+= 1
            latestImage = nil
        }

        activeTarget = target
        activeShowsCursor = showsCursor
        activeHasPermission = true
        activeIsRecording = isActivelyRecording

        // Avoid recursive infinity-mirror snapshots while actively recording our own window/display.
        if isActivelyRecording && Self.isSelfCaptureTarget(target) {
            cancelTask()
            requestEpoch &+= 1
            isPausedForSelfCapture = true
            state = .pausedSelfRecording
            return
        }

        isPausedForSelfCapture = false

        // Idle optimization: never auto-capture on launch, tab switch, foreground return,
        // or target selection. Stay in .standby until the user explicitly requests a preview.
        if targetIdentityChanged {
            state = .standby
        } else if state == .permissionRequired || state == .emptyTarget || state == .pausedSelfRecording {
            state = (latestImage != nil) ? .ready : .standby
        }
    }

    func requestPreview() {
        guard activeHasPermission else {
            state = .permissionRequired
            return
        }
        guard case .none = activeTarget else {
            if activeIsRecording && Self.isSelfCaptureTarget(activeTarget) {
                cancelTask()
                requestEpoch &+= 1
                isPausedForSelfCapture = true
                state = .pausedSelfRecording
                return
            }
            captureSingleSnapshot(for: activeTarget, showsCursor: activeShowsCursor)
            return
        }
        state = .emptyTarget
    }

    func retry() {
        requestPreview()
    }

    func stop() {
        cancelTask()
        requestEpoch &+= 1
        isPausedForSelfCapture = false
        if state == .loading {
            state = (latestImage != nil) ? .ready : .standby
        }
    }

    private func cancelTask() {
        refreshTask?.cancel()
        refreshTask = nil
        isRefreshingSnapshot = false
    }

    private func captureSingleSnapshot(
        for target: StudioPreviewTarget,
        showsCursor: Bool
    ) {
        cancelTask()
        requestEpoch &+= 1
        let epoch = requestEpoch

        let isSelfTarget = Self.isSelfCaptureTarget(target)
        if isSelfTarget {
            // Clear previous self-preview before capturing a single snapshot to avoid nested previews.
            latestImage = nil
        }

        isRefreshingSnapshot = true
        if latestImage == nil {
            state = .loading
        }

        let fetcher = snapshotFetcher
        refreshTask = Task { [weak self] in
            if isSelfTarget {
                try? await Task.sleep(for: .milliseconds(120))
            }
            do {
                try Task.checkCancellation()
                let cgImage = try await fetcher(target, showsCursor)
                try Task.checkCancellation()
                guard let self, self.requestEpoch == epoch else { return }

                let size = NSSize(width: cgImage.width, height: cgImage.height)
                self.latestImage = NSImage(cgImage: cgImage, size: size)
                self.state = .ready
                self.isRefreshingSnapshot = false
                self.refreshTask = nil
            } catch is CancellationError {
                guard let self, self.requestEpoch == epoch else { return }
                self.isRefreshingSnapshot = false
                self.refreshTask = nil
                if self.state == .loading {
                    self.state = (self.latestImage != nil) ? .ready : .standby
                }
            } catch {
                guard let self, self.requestEpoch == epoch else { return }
                self.isRefreshingSnapshot = false
                self.refreshTask = nil
                if self.latestImage == nil || Self.isMissingTargetError(error) {
                    self.latestImage = nil
                    self.state = .unavailable(Self.friendlyMessage(for: error, target: target))
                }
            }
        }
    }

    private static func isSelfCaptureTarget(_ target: StudioPreviewTarget) -> Bool {
        switch target {
        case .none:
            return false
        case .window(_, let pid, _, _, _):
            return pid == ProcessInfo.processInfo.processIdentifier
        case .display(let displayId, _, _, _, _, _):
            let appScreens = (NSApp?.windows ?? [])
                .filter { $0.isVisible && $0.level == .normal }
                .compactMap(\.screen)
            let candidateScreens = appScreens.isEmpty ? [NSScreen.main].compactMap { $0 } : appScreens
            return candidateScreens.contains { screen in
                (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayId
            }
        }
    }

    private static func isMissingTargetError(_ error: Error) -> Bool {
        if case PreviewSnapshotError.targetUnavailable = error {
            return true
        }
        return false
    }

    private static func friendlyMessage(for error: Error, target: StudioPreviewTarget) -> String {
        if case PreviewSnapshotError.targetUnavailable(let reason) = error {
            return reason
        }
        switch target {
        case .window(_, _, let appName, _, _):
            return "无法获取「\(appName)」窗口画面，目标可能已最小化或关闭。"
        case .display(_, let title, _, _, _, _):
            return "无法获取「\(title)」画面：\(error.localizedDescription)"
        case .none:
            return "请选择录制目标。"
        }
    }

    private enum PreviewSnapshotError: Error {
        case targetUnavailable(String)
    }

    nonisolated static func captureSnapshot(
        target: StudioPreviewTarget,
        showsCursor: Bool
    ) async throws -> CGImage {
        try Task.checkCancellation()

        switch target {
        case .none:
            throw PreviewSnapshotError.targetUnavailable("尚未选择录制目标。")

        case .window(let windowId, _, let appName, _, let bounds):
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            guard let scWindow = content.windows.first(where: { $0.windowID == windowId }) else {
                throw PreviewSnapshotError.targetUnavailable("未找到目标窗口「\(appName)」，可能已被关闭或移出屏幕。")
            }

            // Do not exclude our own app from SCContentFilter so self-recording preview works.
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            let config = SCStreamConfiguration()
            let rect = filter.contentRect.width > 1 && filter.contentRect.height > 1 ? filter.contentRect : scWindow.frame
            let fallbackW = max(2.0, rect.width > 1 ? rect.width : bounds.w)
            let fallbackH = max(2.0, rect.height > 1 ? rect.height : bounds.h)
            let dims = scaledSnapshotDimensions(width: fallbackW, height: fallbackH, maxWidth: 1280)
            config.width = dims.width
            config.height = dims.height
            config.showsCursor = showsCursor
            config.scalesToFit = true

            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)

        case .display(let displayId, let title, let pixelWidth, let pixelHeight, _, let bounds):
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
            try Task.checkCancellation()
            guard let scDisplay = content.displays.first(where: { $0.displayID == displayId }) else {
                throw PreviewSnapshotError.targetUnavailable("未找到显示器「\(title)」。")
            }

            // Keep all windows visible in the preview filter (do not exclude ourselves).
            let filter = SCContentFilter(display: scDisplay, excludingWindows: [])
            let config = SCStreamConfiguration()
            let sourceW = pixelWidth > 1 ? Double(pixelWidth) : max(2.0, bounds.w)
            let sourceH = pixelHeight > 1 ? Double(pixelHeight) : max(2.0, bounds.h)
            let dims = scaledSnapshotDimensions(width: sourceW, height: sourceH, maxWidth: 1280)
            config.width = dims.width
            config.height = dims.height
            config.showsCursor = showsCursor
            config.scalesToFit = true

            return try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        }
    }

    private nonisolated static func scaledSnapshotDimensions(
        width: Double,
        height: Double,
        maxWidth: Double
    ) -> (width: Int, height: Int) {
        let safeW = max(2.0, width)
        let safeH = max(2.0, height)
        let scale = min(1.0, maxWidth / safeW)
        let outW = max(2, (Int((safeW * scale).rounded()) / 2) * 2)
        let outH = max(2, (Int((safeH * scale).rounded()) / 2) * 2)
        return (outW, outH)
    }
}

// MARK: - Recording Center Preview Stage (Adaptive Light/Dark + On-Demand Preview)

struct StudioRecordingPreviewStage: View {
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var previewStore: StudioRecordingPreviewStore

    let target: StudioPreviewTarget
    let wallpaper: ExportWallpaperPreset
    let backgroundHex: String
    let paddingRatio: Double
    let cornerRadiusPx: Double
    let isRecording: Bool
    let onOpenSystemSettings: () -> Void
    let onRequestPreview: () -> Void

    private var palette: StudioAdaptivePalette {
        StudioAdaptivePalette(colorScheme: colorScheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            stageHeader

            ZStack {
                stageContent
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipShape(RoundedRectangle(cornerRadius: StudioDesign.stageCornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: StudioDesign.stageCornerRadius, style: .continuous)
                    .stroke(
                        isRecording ? StudioDesign.recordingRed.opacity(0.45) : palette.stageBorder,
                        lineWidth: isRecording ? 1.5 : 1
                    )
            )
        }
    }

    private var stageHeader: some View {
        HStack(spacing: 8) {
            Image(systemName: target.isDisplay ? "display" : "macwindow")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.textSecondary)

            Text(target.isDisplay ? "屏幕预览" : "目标窗口预览")
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.textPrimary)

            Spacer()

            if isRecording {
                HStack(spacing: 5) {
                    Circle()
                        .fill(StudioDesign.recordingRed)
                        .frame(width: 6, height: 6)
                    Text("正在录制")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(StudioDesign.recordingRed)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 3.5)
                .background(Capsule().fill(palette.recordingPillBg))
            }

            if previewStore.isPausedForSelfCapture {
                Text("已暂停本窗口实时更新")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(palette.segmentTrack))
            } else if previewStore.isRefreshingSnapshot {
                ProgressView()
                    .controlSize(.mini)
                    .accessibilityLabel("正在获取目标快照")
            } else if !isRecording {
                if case .ready = previewStore.state {
                    Button {
                        onRequestPreview()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(5)
                    }
                    .buttonStyle(.plain)
                    .help("刷新单次目标快照")
                    .accessibilityLabel("刷新目标快照")
                } else if case .standby = previewStore.state {
                    Button("获取单次预览") {
                        onRequestPreview()
                    }
                    .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .link))
                    .help("按需截取一次目标画面快照")
                    .accessibilityLabel("获取目标单次预览快照")
                }
            }
        }
    }

    @ViewBuilder
    private var stageContent: some View {
        switch previewStore.state {
        case .permissionRequired:
            permissionCardStage
        case .emptyTarget:
            emptyTargetStage
        case .standby:
            if isRecording {
                recordingSilentStage
            } else {
                standbyStage
            }
        case .loading:
            if let image = previewStore.latestImage {
                wallpaperFramedPreview(image: image)
            } else {
                loadingStage
            }
        case .ready:
            if let image = previewStore.latestImage {
                wallpaperFramedPreview(image: image)
            } else if isRecording {
                recordingSilentStage
            } else {
                standbyStage
            }
        case .pausedSelfRecording:
            if let image = previewStore.latestImage {
                wallpaperFramedPreview(image: image)
            } else {
                pausedSelfRecordingStage
            }
        case .unavailable(let message):
            unavailableStage(message: message)
        }
    }

    private func wallpaperFramedPreview(image: NSImage) -> some View {
        ZStack(alignment: .bottomLeading) {
            Rectangle()
                .fill(StudioAppearancePalette.backdropShapeStyle(wallpaper: wallpaper, solidHex: backgroundHex))
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            GeometryReader { geo in
                let minDim = min(geo.size.width, geo.size.height)
                let pad = max(10, minDim * CGFloat(paddingRatio))
                let corner = CGFloat(min(22, max(0, cornerRadiusPx * 0.72)))
                let imgSize = image.size
                let ratio = imgSize.width > 1 && imgSize.height > 1
                    ? imgSize.width / imgSize.height
                    : max(0.4, target.aspectRatio)
                let availW = max(40, geo.size.width - pad * 2)
                let availH = max(40, geo.size.height - pad * 2)
                let fittedW = min(availW, availH * ratio)
                let fittedH = fittedW / ratio

                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(width: fittedW, height: fittedH)
                    .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: corner, style: .continuous)
                            .stroke(Color.white.opacity(0.28), lineWidth: 0.75)
                    )
                    .shadow(color: Color.black.opacity(0.26), radius: 18, x: 0, y: 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }

            if case .display(_, let title, let pxW, let pxH, _, _) = target {
                Text("\(title) · \(pxW) × \(pxH)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.94))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.black.opacity(0.62))
                    )
                    .padding(14)
            }
        }
    }

    private var permissionCardStage: some View {
        ZStack {
            subtleGridCanvas

            VStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.elevatedWell)
                        .frame(width: 44, height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(palette.cardStroke, lineWidth: 1)
                        )
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                }

                VStack(spacing: 5) {
                    Text("允许屏幕录制")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("授权后可选择窗口或屏幕，按需预览或直接录制。")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textSecondary)
                        .multilineTextAlignment(.center)
                }

                Button("打开系统设置") {
                    onOpenSystemSettings()
                }
                .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .primaryBlue))
                .accessibilityLabel("打开系统设置以允许屏幕录制")
            }
            .padding(.horizontal, 34)
            .padding(.vertical, 28)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(palette.panelCard)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(palette.cardStroke, lineWidth: 1)
            )
            .shadow(color: palette.cardShadow, radius: 22, x: 0, y: 10)
            .padding(24)
        }
    }

    private var standbyStage: some View {
        ZStack {
            subtleGridCanvas

            VStack(spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(palette.elevatedWell)
                        .frame(width: 44, height: 44)
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .stroke(palette.cardStroke, lineWidth: 1)
                        )
                    Image(systemName: target.isDisplay ? "display" : "macwindow")
                        .font(.system(size: 18, weight: .medium))
                        .foregroundStyle(palette.designBlueInk)
                }

                VStack(spacing: 4) {
                    Text(target.displayName)
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)

                    if !target.detailLabel.isEmpty {
                        Text(target.detailLabel)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(palette.textMuted)
                    }

                    Text("录制前默认不采屏，按需获取单次画面预览。")
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textSecondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 2)
                }

                Button {
                    onRequestPreview()
                } label: {
                    Label("获取预览快照", systemImage: "camera.viewfinder")
                }
                .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .primaryBlue))
                .accessibilityLabel("获取所选目标的单次预览快照")

                Text("也可直接点击下方「开始录制」")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textMuted)
            }
            .padding(.horizontal, 30)
            .padding(.vertical, 24)
            .frame(maxWidth: 360)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(palette.panelCard.opacity(0.96))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .stroke(palette.cardStroke, lineWidth: 1)
            )
            .shadow(color: palette.cardShadow, radius: 18, x: 0, y: 8)
            .padding(24)
        }
    }

    private var recordingSilentStage: some View {
        ZStack {
            subtleGridCanvas

            VStack(spacing: 10) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(StudioDesign.recordingRed)
                        .frame(width: 8, height: 8)
                    Text("正在录制目标画面")
                        .font(.system(size: 14.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                }

                Text(target.displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)

                Text("未开启实时轮询预览，避免额外采屏开销。")
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textMuted)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.panelCard.opacity(0.96))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(palette.cardStroke, lineWidth: 1)
            )
            .shadow(color: palette.cardShadow, radius: 14, x: 0, y: 6)
            .padding(24)
        }
    }

    private var pausedSelfRecordingStage: some View {
        ZStack {
            subtleGridCanvas

            VStack(spacing: 10) {
                Image(systemName: "rectangle.inset.filled.and.person.filled")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(palette.designBlueInk)
                Text("正在录制本窗口所在画面")
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("录制期间已暂停实时预览，避免画面套娃。")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .padding(24)
            .frame(maxWidth: 340)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.panelCard.opacity(0.96))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(palette.cardStroke, lineWidth: 1)
            )
            .shadow(color: palette.cardShadow, radius: 14, x: 0, y: 6)
            .padding(24)
        }
    }

    private var loadingStage: some View {
        ZStack {
            subtleGridCanvas
            VStack(spacing: 10) {
                ProgressView()
                    .controlSize(.regular)
                Text("正在截取目标单次预览…")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.panelCard.opacity(0.95))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(palette.cardStroke, lineWidth: 1)
            )
            .shadow(color: palette.cardShadow, radius: 14, x: 0, y: 6)
        }
    }

    private var emptyTargetStage: some View {
        ZStack {
            subtleGridCanvas
            VStack(spacing: 8) {
                Image(systemName: target.isDisplay ? "display" : "macwindow.badge.plus")
                    .font(.system(size: 24, weight: .regular))
                    .foregroundStyle(palette.textMuted)
                Text("请选择录制来源")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("在左侧选择应用窗口或显示器后，可按需获取单次预览或直接开始录制。")
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 290)
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.panelCard.opacity(0.92))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(palette.cardStroke, lineWidth: 1)
            )
            .shadow(color: palette.cardShadow, radius: 12, x: 0, y: 5)
        }
    }

    private func unavailableStage(message: String) -> some View {
        ZStack {
            subtleGridCanvas
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 22, weight: .medium))
                    .foregroundStyle(StudioDesign.warningAmber)
                Text("目标预览暂不可用")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(message)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 320)
                Button("重新获取") {
                    onRequestPreview()
                }
                .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .primaryBlue, height: 30))
            }
            .padding(24)
            .background(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.panelCard)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .stroke(palette.cardStroke, lineWidth: 1)
            )
            .shadow(color: palette.cardShadow, radius: 16, x: 0, y: 8)
            .padding(24)
        }
    }

    private var subtleGridCanvas: some View {
        let gridBg = palette.stageGridBg
        let gridLine = palette.stageGridLine
        return Canvas { context, size in
            context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(gridBg))
            var grid = Path()
            let step: CGFloat = 28
            var x: CGFloat = 0
            while x <= size.width {
                grid.move(to: CGPoint(x: x, y: 0))
                grid.addLine(to: CGPoint(x: x, y: size.height))
                x += step
            }
            var y: CGFloat = 0
            while y <= size.height {
                grid.move(to: CGPoint(x: 0, y: y))
                grid.addLine(to: CGPoint(x: size.width, y: y))
                y += step
            }
            context.stroke(grid, with: .color(gridLine), lineWidth: 0.75)
        }
        .allowsHitTesting(false)
    }
}
