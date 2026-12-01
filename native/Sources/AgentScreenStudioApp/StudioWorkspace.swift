import SwiftUI

// MARK: - Top-Level Navigation & Inspector Tabs (Designs 01–07)

enum StudioModeTab: String, CaseIterable, Identifiable, Sendable {
    case recorder
    case editor

    var id: String { rawValue }

    var title: String {
        switch self {
        case .recorder: return "录制"
        case .editor: return "剪辑"
        }
    }

    var section: StudioSection {
        switch self {
        case .recorder: return .recorder
        case .editor: return .sessions
        }
    }
}

enum StudioInspectorTab: String, CaseIterable, Identifiable, Sendable {
    case canvas
    case camera
    case mouse

    var id: String { rawValue }

    var title: String {
        switch self {
        case .canvas: return "画布"
        case .camera: return "运镜"
        case .mouse: return "鼠标"
        }
    }
}

// MARK: - Top Navigation Bar (Designs 01–07)

struct StudioTopBar: View {
    @Environment(\.colorScheme) private var colorScheme

    let selectedMode: StudioModeTab
    var isDark: Bool? = nil
    let showExportButton: Bool
    let isExporting: Bool
    let onSelectMode: (StudioModeTab) -> Void
    let onOpenSettings: () -> Void
    let onOpenExport: () -> Void

    private var effectiveIsDark: Bool {
        isDark ?? (colorScheme == .dark)
    }

    var body: some View {
        ZStack {
            HStack(spacing: 10) {
                brandBadge
                Spacer()
                rightControls
            }

            StudioSegmentedCapsule(
                options: StudioModeTab.allCases,
                selection: Binding(
                    get: { selectedMode },
                    set: { newMode in
                        if newMode != selectedMode {
                            onSelectMode(newMode)
                        }
                    }
                ),
                isDark: effectiveIsDark,
                compact: false,
                activeThumbLightInDark: true
            ) { mode in
                mode.title
            }
            .frame(width: 172)
            .accessibilityLabel("工作模式切换")
        }
        .padding(.horizontal, 16)
        .frame(height: StudioDesign.topBarHeight)
        .background(effectiveIsDark ? StudioDesign.darkPanelBg : StudioDesign.lightCardBg)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(effectiveIsDark ? StudioDesign.darkHairline : Color.black.opacity(0.065))
                .frame(height: 1)
        }
    }

    private var brandBadge: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 6.5, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.25, green: 0.52, blue: 1.0),
                                StudioDesign.brandBlue
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    )
                    .frame(width: 24, height: 24)
                Image(systemName: "display")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }
            .accessibilityHidden(true)

            Text("Agent Screen Studio")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(effectiveIsDark ? StudioDesign.darkTextPrimary : StudioDesign.lightTextPrimary)
                .lineLimit(1)
        }
    }

    private var rightControls: some View {
        HStack(spacing: 8) {
            Button {
                onOpenSettings()
            } label: {
                Label("设置", systemImage: "gearshape")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(effectiveIsDark ? StudioDesign.darkTextSecondary : StudioDesign.lightTextSecondary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 5)
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .help("环境检查与 MCP 设置 (⌘,)")
            .accessibilityLabel("打开设置")

            if showExportButton {
                Button {
                    onOpenExport()
                } label: {
                    if isExporting {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                            Text("导出中…")
                        }
                    } else {
                        Label("导出 MP4", systemImage: "square.and.arrow.up")
                    }
                }
                .buttonStyle(StudioPrimaryActionButtonStyle(tone: .blue, compact: true))
                .disabled(isExporting)
                .help("导出当前会话的 MP4 成片")
                .accessibilityLabel("导出 MP4")
            }
        }
    }
}

// MARK: - Panel Container Card (Adaptive Light & Dark Charcoal)

struct StudioPanelCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    var isDark: Bool? = nil
    var cornerRadius: CGFloat = StudioDesign.cardCornerRadius
    @ViewBuilder let content: () -> Content

    private var effectiveIsDark: Bool {
        isDark ?? (colorScheme == .dark)
    }

    var body: some View {
        content()
            .background(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(effectiveIsDark ? StudioDesign.darkPanelBg : StudioDesign.lightCardBg)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .stroke(effectiveIsDark ? StudioDesign.darkHairline : StudioDesign.lightCardBorder, lineWidth: 1)
            )
            .shadow(
                color: effectiveIsDark ? .clear : Color.black.opacity(0.035),
                radius: effectiveIsDark ? 0 : 8,
                x: 0,
                y: effectiveIsDark ? 0 : 2
            )
    }
}

// MARK: - Legacy 4-Zone Shell & Rail (Preserved for Compatibility)

struct StudioWorkspaceShell<
    Rail: View,
    Canvas: View,
    Inspector: View,
    Transport: View
>: View {
    let showInspector: Bool
    @ViewBuilder let rail: () -> Rail
    @ViewBuilder let canvas: () -> Canvas
    @ViewBuilder let inspector: () -> Inspector
    @ViewBuilder let transport: () -> Transport

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                rail()
                    .frame(width: StudioTheme.railWidth)
                    .background(StudioTheme.slatePanel)

                StudioHairlineDivider(vertical: true)

                canvas()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(StudioTheme.graphiteDeck)

                if showInspector {
                    StudioHairlineDivider(vertical: true)

                    inspector()
                        .frame(width: StudioTheme.inspectorWidth)
                        .background(StudioTheme.slatePanel)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            StudioHairlineDivider()

            transport()
                .frame(height: StudioTheme.transportHeight)
                .background(StudioTheme.slatePanel)
        }
        .background(StudioTheme.obsidianCanvas)
    }
}

struct StudioChapterRail: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ObservedObject var viewModel: StudioViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            brandHeader
            StudioHairlineDivider()

            VStack(alignment: .leading, spacing: 4) {
                Text("WORKFLOW")
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .tracking(1.1)
                    .foregroundStyle(StudioTheme.textMuted)
                    .padding(.horizontal, 12)
                    .padding(.bottom, 4)

                ForEach(Array(StudioSection.allCases.enumerated()), id: \.element.id) { index, section in
                    StudioChapterNavRow(
                        section: section,
                        shortcutLabel: "⌘\(index + 1)",
                        badgeText: badge(for: section),
                        isSelected: viewModel.selectedSection == section
                    ) {
                        withAnimation(StudioMotion.snappy(reduceMotion)) {
                            viewModel.selectedSection = section
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 14)

            Spacer()

            if viewModel.recordingState.isRecording {
                liveRecordingRailCard
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            }

            StudioHairlineDivider()
            railTelemetryFooter
        }
    }

    private var brandHeader: some View {
        HStack(spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(StudioTheme.obsidianCanvas)
                    .frame(width: 30, height: 30)
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(
                                viewModel.recordingState.isRecording
                                    ? StudioTheme.recordingRed.opacity(0.65)
                                    : StudioTheme.accent.opacity(0.45),
                                lineWidth: 1
                            )
                    )
                Circle()
                    .stroke(StudioTheme.accent.opacity(0.85), lineWidth: 1.6)
                    .frame(width: 15, height: 15)
                Circle()
                    .fill(viewModel.recordingState.isRecording ? StudioTheme.recordingRed : StudioTheme.accent)
                    .frame(width: 6, height: 6)
            }

            VStack(alignment: .leading, spacing: 1) {
                Text("Screen Studio")
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
                    .lineLimit(1)
                Text("MASTERING DESK")
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .tracking(0.9)
                    .foregroundStyle(StudioTheme.textMuted)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
    }

    private func badge(for section: StudioSection) -> String? {
        switch section {
        case .recorder:
            return viewModel.recordingState.isRecording ? "REC" : nil
        case .sessions:
            return viewModel.sessions.isEmpty ? nil : "\(viewModel.sessions.count)"
        case .environment:
            return readyDependencyCount < 4 ? "!" : nil
        }
    }

    private var readyDependencyCount: Int {
        [
            viewModel.runtimePaths.agentCaptureURL != nil,
            viewModel.runtimePaths.exportScriptURL != nil,
            viewModel.runtimePaths.nodeURL != nil,
            viewModel.runtimePaths.ffmpegURL != nil
        ]
        .filter { $0 }
        .count
    }

    private var liveRecordingRailCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                StudioStatusBeacon(isRecording: true, isBusy: true, size: 7)
                Text("正在录制")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(StudioTheme.recordingRed)
                Spacer()
                Text(viewModel.formattedElapsed)
                    .font(.system(size: 11, weight: .bold, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(StudioTheme.textPrimary)
            }
            Text("焦点标记 \(viewModel.focusMarkCount) 个")
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(StudioTheme.textSecondary)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                .fill(StudioTheme.recordingRed.opacity(0.12))
        )
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                .stroke(StudioTheme.recordingRed.opacity(0.35), lineWidth: 1)
        )
    }

    private var railTelemetryFooter: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 7) {
                StudioStatusBeacon(
                    isRecording: viewModel.recordingState.isRecording,
                    isBusy: viewModel.recordingState.isBusy,
                    size: 7
                )
                Text(viewModel.recordingState.isRecording ? "录制激活中" : "工作台就绪")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(StudioTheme.textSecondary)
                    .lineLimit(1)
                Spacer()
            }

            HStack(spacing: 6) {
                Text("依赖 \(readyDependencyCount)/4")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(readyDependencyCount == 4 ? StudioTheme.accent : StudioTheme.warningAmber)
                Text("·")
                    .foregroundStyle(StudioTheme.textMuted)
                Text("会话 \(viewModel.sessions.count)")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(StudioTheme.textMuted)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
    }
}

private struct StudioChapterNavRow: View {
    let section: StudioSection
    let shortcutLabel: String
    let badgeText: String?
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(isSelected ? StudioTheme.accent : Color.clear)
                    .frame(width: 2.5, height: 18)

                Image(systemName: section.systemImage)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? StudioTheme.accent : StudioTheme.textSecondary)
                    .frame(width: 18)

                Text(section.title)
                    .font(.callout.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let badgeText {
                    let isAlert = badgeText == "REC" || badgeText == "!"
                    let badgeColor: Color = badgeText == "REC"
                        ? StudioTheme.recordingRed
                        : (badgeText == "!" ? StudioTheme.warningAmber : StudioTheme.textSecondary)
                    Text(badgeText)
                        .font(.system(size: 10, weight: .bold, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(isAlert ? badgeColor : StudioTheme.textSecondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 1.5)
                        .background(
                            Capsule().fill(isAlert ? badgeColor.opacity(0.16) : StudioTheme.controlWell)
                        )
                } else {
                    StudioKeycap(keys: shortcutLabel)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                    .fill(isSelected ? StudioTheme.controlWell : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                    .stroke(isSelected ? StudioTheme.hairlineStrong : Color.clear, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(section.title)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
        .help("\(section.title) (\(shortcutLabel))")
    }
}

struct StudioPermissionStrip: View {
    @ObservedObject var viewModel: StudioViewModel

    var body: some View {
        HStack(spacing: 10) {
            permissionPill(
                title: "屏幕录制",
                granted: viewModel.permissions.screenRecording,
                actionLabel: "授权",
                action: { viewModel.requestScreenRecordingPermission() }
            )

            permissionPill(
                title: "辅助功能（点击定位）",
                granted: viewModel.permissions.accessibility,
                actionLabel: "授权",
                action: { viewModel.requestAccessibilityPermission() }
            )

            Spacer()

            if viewModel.captureMode == .display {
                StudioTagPill(text: "已自动排除录屏器窗口", tone: StudioTheme.textSecondary)
            }

            Button {
                viewModel.refreshAll()
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
            .buttonStyle(StudioTactileButtonStyle(tone: .secondary, compact: true))
            .help("刷新权限、窗口与显示器列表 (⌘⇧R)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(StudioTheme.slatePanel.opacity(0.65))
        .overlay(alignment: .bottom) {
            StudioHairlineDivider()
        }
    }

    private func permissionPill(
        title: String,
        granted: Bool,
        actionLabel: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 7) {
            Circle()
                .fill(granted ? StudioTheme.readyGreen : StudioTheme.warningAmber)
                .frame(width: 6.5, height: 6.5)

            Text(title)
                .font(.caption.weight(.medium))
                .foregroundStyle(StudioTheme.textPrimary)

            Text(granted ? "已授权" : "未授权")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(granted ? StudioTheme.readyGreen : StudioTheme.warningAmber)

            if !granted {
                Button(actionLabel, action: action)
                    .buttonStyle(StudioTactileButtonStyle(tone: .accent, compact: true))
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 4.5)
        .background(
            RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                .fill(StudioTheme.controlWell)
        )
        .overlay(
            RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                .stroke(granted ? StudioTheme.hairline : StudioTheme.warningAmber.opacity(0.42), lineWidth: 1)
        )
    }
}
