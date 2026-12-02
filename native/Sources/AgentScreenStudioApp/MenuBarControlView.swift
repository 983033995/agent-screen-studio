import AppKit
import SwiftUI

struct MenuBarControlView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openWindow) private var openWindow

    @ObservedObject var viewModel: StudioViewModel

    private var palette: StudioAdaptivePalette {
        StudioAdaptivePalette(colorScheme: colorScheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerBar
            permissionStrip

            hairline

            if viewModel.recordingState.isRecording {
                recordingStateSection
                StudioAudioInterruptionText(sources: viewModel.interruptedAudio)
            } else if isExportingState {
                exportingStateSection
            } else {
                readyToRecordSection
                StudioRecordingAudioControls(viewModel: viewModel)
            }

            if let err = viewModel.lastErrorMessage, !err.isEmpty {
                errorCallout(err)
            }

            if let latest = viewModel.sessions.first {
                hairline
                latestSessionRow(latest)
            }

            hairline
            footerActions
        }
        .padding(16)
        .frame(width: 320)
        .background(palette.panelCard)
        .tint(palette.systemBlueAccent)
        .onAppear {
            viewModel.handleMenuBarAppear()
        }
        .onDisappear {
            viewModel.handleMenuBarDisappear()
        }
    }

    // MARK: - Header & Permissions

    private var headerBar: some View {
        HStack(spacing: 9) {
            StudioSurfaceAppBadge(size: 26)

            Text("Screen Studio")
                .font(.system(size: 14.5, weight: .bold))
                .foregroundStyle(palette.surfaceTextPrimary)

            Spacer()

            Button {
                viewModel.refreshAll()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.surfaceTextSecondary)
                    .frame(width: 24, height: 24)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(palette.elevatedWell)
                    )
            }
            .buttonStyle(.plain)
            .help("刷新权限与录制来源")
            .accessibilityLabel("刷新权限与录制来源")
        }
    }

    private var permissionStrip: some View {
        HStack(spacing: 8) {
            permissionBadge(
                grantedText: "屏幕录制已授权",
                missingText: "屏幕录制未授权",
                granted: viewModel.permissions.screenRecording,
                action: viewModel.requestScreenRecordingPermission
            )

            permissionBadge(
                grantedText: "辅助功能已授权",
                missingText: "辅助功能未授权",
                granted: viewModel.permissions.accessibility,
                action: viewModel.requestAccessibilityPermission
            )

            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func permissionBadge(
        grantedText: String,
        missingText: String,
        granted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        if granted {
            Text(grantedText)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.readyInk)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(palette.readyFill)
                )
        } else {
            Button(action: action) {
                HStack(spacing: 4) {
                    Circle()
                        .fill(palette.warnInk)
                        .frame(width: 5, height: 5)
                    Text(missingText)
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(palette.warnInk)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    Capsule()
                        .fill(palette.warnFill)
                )
            }
            .buttonStyle(.plain)
            .help("点击前往系统设置授权")
        }
    }

    // MARK: - State 1: Ready to Record (Idle / Starting / Stopping)

    private var readyToRecordSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            modeSegmentedControl
                .disabled(viewModel.recordingState.isBusy)

            if !viewModel.permissions.screenRecording {
                Button {
                    viewModel.requestScreenRecordingPermission()
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.warnInk)
                        Text("授权屏幕录制后选择目标")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.surfaceTextSecondary)
                        Spacer(minLength: 4)
                        Text("去授权")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.actionLink)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 38)
                    .background(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(palette.elevatedWell)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .stroke(palette.surfaceBorder, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("授权屏幕录制权限")
            } else {
                sourceSelectorMenu
                    .disabled(viewModel.recordingState.isBusy)
            }

            Button("框选并录制…") { viewModel.selectRegionAndRecord() }
                .disabled(viewModel.recordingState.isBusy)

            let targetMissing = viewModel.captureMode == .window
                ? (viewModel.selectedWindow == nil)
                : (viewModel.selectedDisplay == nil)

            Button {
                viewModel.startRecording()
            } label: {
                HStack(spacing: 7) {
                    if viewModel.recordingState.isBusy {
                        ProgressView()
                            .controlSize(.small)
                            .tint(.white)
                        Text(viewModel.recordingState.label)
                    } else {
                        Circle()
                            .fill(.white)
                            .frame(width: 7.5, height: 7.5)
                        Text("开始录制")
                    }
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .recordRed, height: 38, cornerRadius: 9))
            .disabled(!viewModel.permissions.screenRecording || viewModel.recordingState.isBusy || targetMissing)
        }
    }

    private var modeSegmentedControl: some View {
        HStack(spacing: 2) {
            modeSegmentButton(title: "窗口", mode: .window)
            modeSegmentButton(title: "屏幕", mode: .display)
        }
        .padding(3)
        .background(
            Capsule()
                .fill(palette.segmentTrack)
        )
    }

    private func modeSegmentButton(title: String, mode: StudioCaptureMode) -> some View {
        let isSelected = viewModel.captureMode == mode
        return Button {
            withAnimation(StudioSurfaceMotion.quick(reduceMotion)) {
                viewModel.captureMode = mode
            }
        } label: {
            Text(title)
                .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(
                    isSelected
                        ? palette.surfaceTextPrimary
                        : palette.surfaceTextSecondary
                )
                .frame(maxWidth: .infinity)
                .frame(height: 28)
                .background(
                    Capsule()
                        .fill(isSelected ? palette.segmentThumb : Color.clear)
                        .shadow(
                            color: isSelected ? Color.black.opacity(palette.isDark ? 0.22 : 0.06) : .clear,
                            radius: 2,
                            y: 1
                        )
                )
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var sourceSelectorMenu: some View {
        let selfPid = ProcessInfo.processInfo.processIdentifier
        return Menu {
            if viewModel.captureMode == .window {
                if viewModel.windows.isEmpty {
                    Text("没有可用的屏幕窗口")
                } else {
                    ForEach(viewModel.windows) { win in
                        Button {
                            viewModel.selectedWindowId = win.windowId
                        } label: {
                            HStack {
                                Text(windowMenuTitle(win, selfPid: selfPid))
                                if viewModel.selectedWindow?.windowId == win.windowId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            } else {
                if viewModel.displays.isEmpty {
                    Text("没有可用的显示器")
                } else {
                    ForEach(viewModel.displays) { display in
                        Button {
                            viewModel.selectedDisplayId = display.displayId
                        } label: {
                            HStack {
                                Text("\(display.displayTitle) (\(display.pixelWidth)×\(display.pixelHeight))")
                                if viewModel.selectedDisplay?.displayId == display.displayId {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: viewModel.captureMode == .window ? "macwindow" : "display")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.surfaceTextSecondary)

                Text(selectedSourceLabel)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(
                        hasSelectedSource
                            ? palette.surfaceTextPrimary
                            : palette.surfaceTextMuted
                    )
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                Image(systemName: "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.surfaceTextSecondary)
            }
            .padding(.horizontal, 12)
            .frame(height: 38)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(palette.surfaceCard)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .stroke(palette.surfaceBorder, lineWidth: 1)
            )
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .accessibilityLabel(viewModel.captureMode == .window ? "选择目标窗口" : "选择目标显示器")
    }

    // MARK: - State 2: Recording

    private var recordingStateSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("正在录制 · \(activeRecordingSourceTitle)")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.surfaceTextPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                Text(viewModel.formattedElapsed)
                    .font(.system(size: 15, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(StudioSurfacePalette.recordRed)
            }

            Text("焦点标记 \(viewModel.focusMarkCount)")
                .font(.system(size: 12, weight: .regular))
                .monospacedDigit()
                .foregroundStyle(palette.surfaceTextSecondary)

            if viewModel.isWebcamLivePreviewActive {
                HStack(spacing: 8) {
                    Label(viewModel.webcamPreviewFeed.status, systemImage: "video")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.surfaceTextSecondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 2)
                    if !viewModel.isWebcamPreviewWindowVisible {
                        Button("显示预览") { viewModel.showWebcamPreviewWindow() }
                            .buttonStyle(.plain)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.systemBlueAccent)
                    }
                }
            }

            HStack(spacing: 8) {
                Button {
                    viewModel.markQuickFocusAtCenterOrCursor()
                } label: {
                    Text("标记焦点")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .secondary, height: 34, horizontalPadding: 10))

                Button {
                    viewModel.markOverviewReset()
                } label: {
                    Text("恢复全景")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .secondary, height: 34, horizontalPadding: 10))
            }

            Button {
                viewModel.stopRecording()
            } label: {
                HStack(spacing: 7) {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(.white)
                        .frame(width: 8, height: 8)
                    Text(viewModel.autoExportOnStop ? "停止并生成成片" : "停止录制")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .recordRed, height: 38, cornerRadius: 9))
        }
    }

    // MARK: - State 3: Exporting

    private var exportingStateSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text("正在生成 MP4")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.surfaceTextPrimary)

            Text(exportingTargetTitle)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(palette.surfaceTextSecondary)
                .lineLimit(1)
                .truncationMode(.tail)

            exportProgressTrack
                .padding(.vertical, 2)

            Text("已保存原片，可返回主工作台。")
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(palette.surfaceTextMuted)
        }
        .padding(.vertical, 4)
    }

    private var exportProgressTrack: some View {
        GeometryReader { geo in
            let trackWidth = max(1, geo.size.width)
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.segmentTrack)

                if reduceMotion {
                    Capsule().fill(palette.systemBlueAccent.opacity(0.55))
                } else {
                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: false)) { context in
                        let cycle = context.date.timeIntervalSinceReferenceDate
                            .truncatingRemainder(dividingBy: 1.4) / 1.4
                        let barWidth = trackWidth * 0.36
                        let travel = trackWidth - barWidth
                        let eased = 0.5 - 0.5 * cos(cycle * .pi * 2.0)
                        Capsule()
                            .fill(palette.systemBlueAccent)
                            .frame(width: barWidth)
                            .offset(x: travel * eased)
                    }
                }
            }
        }
        .frame(height: 5)
        .accessibilityLabel("正在导出 MP4")
    }

    // MARK: - Error Callout

    private func errorCallout(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.warnInk)
                .padding(.top, 1)

            Text(message)
                .font(.system(size: 11.5, weight: .regular))
                .foregroundStyle(palette.warnInk)
                .lineLimit(3)
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(palette.warnBannerFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(palette.warnBannerBorder, lineWidth: 1)
        )
    }

    // MARK: - Latest Session & Footer

    private func latestSessionRow(_ latest: StudioSessionSummary) -> some View {
        HStack(spacing: 10) {
            StudioSurfaceThumbnailView(
                url: latest.preferredPlaybackURL,
                width: 52,
                height: 32,
                cornerRadius: 6
            ).id(latest.preferredPlaybackURL)

            VStack(alignment: .leading, spacing: 2) {
                Text("最近会话")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.surfaceTextPrimary)
                Text(latest.manifest.window.displayTitle)
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(palette.surfaceTextSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer(minLength: 6)

            Button("Finder") {
                viewModel.revealSessionInFinder(latest)
            }
            .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .link))
        }
    }

    private var footerActions: some View {
        HStack {
            Button("打开主工作台") {
                openWindow(id: "main-studio")
                NSApp.activate(ignoringOtherApps: true)
            }
            .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .link))

            Spacer()

            Button("退出") {
                NSApp.terminate(nil)
            }
            .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .mutedLink))
        }
    }

    // MARK: - Helpers

    private func windowMenuTitle(_ win: StudioWindowInfo, selfPid: Int32) -> String {
        if win.pid == selfPid {
            return "\(win.appName)（本应用）· \(win.displayTitle)"
        }
        return "\(win.appName) · \(win.displayTitle)"
    }

    private var hairline: some View {
        Rectangle()
            .fill(palette.surfaceHairline)
            .frame(height: 1)
    }

    private var isExportingState: Bool {
        viewModel.recordingState == .exporting || viewModel.isExportingSession
    }

    private var hasSelectedSource: Bool {
        viewModel.captureMode == .window
            ? (viewModel.selectedWindow != nil)
            : (viewModel.selectedDisplay != nil)
    }

    private var selectedSourceLabel: String {
        if viewModel.captureMode == .window {
            guard let win = viewModel.selectedWindow else {
                return "未找到可用窗口"
            }
            return windowMenuTitle(win, selfPid: ProcessInfo.processInfo.processIdentifier)
        } else {
            guard let display = viewModel.selectedDisplay else {
                return "未找到可用显示器"
            }
            return "\(display.displayTitle) (\(display.pixelWidth)×\(display.pixelHeight))"
        }
    }

    private var activeRecordingSourceTitle: String {
        if case .recording(_, let title) = viewModel.recordingState {
            return title
        }
        return selectedSourceLabel
    }

    private var exportingTargetTitle: String {
        viewModel.selectedSession?.manifest.window.displayTitle
            ?? viewModel.sessions.first?.manifest.window.displayTitle
            ?? "当前录制会话"
    }
}
