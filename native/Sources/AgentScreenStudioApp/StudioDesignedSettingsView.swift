import Foundation
import SwiftUI

struct StudioDesignedSettingsView: View {
    private enum SettingsSection: String, CaseIterable, Identifiable {
        case environment
        case mcp

        var id: String { rawValue }

        var title: String {
            switch self {
            case .environment: return "录制与导出"
            case .mcp: return "MCP 接入"
            }
        }

        var systemImage: String {
            switch self {
            case .environment: return "internaldrive"
            case .mcp: return "terminal"
            }
        }

        var anchorId: String {
            switch self {
            case .environment: return "settings-env-card"
            case .mcp: return "settings-mcp-card"
            }
        }
    }

    private struct DependencyItem: Identifiable {
        let id: String
        let label: String
        let url: URL?
        let missingText: String
    }

    @MainActor
    private final class UIState: ObservableObject {
        @Published var selectedSection: SettingsSection = .environment
        @Published var copiedFeedback = false
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @ObservedObject var viewModel: StudioViewModel
    private let onClose: (() -> Void)?

    @StateObject private var uiState = UIState()

    init(viewModel: StudioViewModel, onClose: (() -> Void)? = nil) {
        self.viewModel = viewModel
        self.onClose = onClose
    }

    private var palette: StudioAdaptivePalette {
        StudioAdaptivePalette(colorScheme: colorScheme)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Rectangle()
                .fill(palette.surfaceHairline)
                .frame(height: 1)

            HStack(spacing: 0) {
                sidebar
                Rectangle()
                    .fill(palette.surfaceHairline)
                    .frame(width: 1)
                detailPane
            }
        }
        .background(palette.settingsCanvas)
        .tint(palette.systemBlueAccent)
    }

    // MARK: - Top Header Bar

    private var topBar: some View {
        ZStack {
            HStack(spacing: 10) {
                StudioSurfaceAppBadge(size: 22)
                Text("Agent Screen Studio")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.surfaceTextPrimary)

                Spacer()

                Button {
                    closeSettings()
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                        Text("关闭")
                            .font(.system(size: 12.5, weight: .medium))
                    }
                    .foregroundStyle(palette.surfaceTextSecondary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("关闭设置")
            }
            .padding(.horizontal, 18)

            Text("设置")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(palette.surfaceTextPrimary)
                .allowsHitTesting(false)
        }
        .frame(height: 48)
        .background(palette.settingsHeaderBar)
    }

    // MARK: - Left Sidebar

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("设置")
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(palette.surfaceTextPrimary)
                .padding(.horizontal, 10)
                .padding(.bottom, 6)

            ForEach(SettingsSection.allCases) { section in
                let isSelected = uiState.selectedSection == section
                Button {
                    withAnimation(StudioSurfaceMotion.quick(reduceMotion)) {
                        uiState.selectedSection = section
                    }
                } label: {
                    HStack(spacing: 9) {
                        Image(systemName: section.systemImage)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(
                                isSelected
                                    ? palette.sidebarSelectionInk
                                    : palette.surfaceTextSecondary
                            )
                            .frame(width: 16)

                        Text(section.title)
                            .font(.system(size: 13, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(palette.surfaceTextPrimary)

                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(isSelected ? palette.sidebarSelectionFill : Color.clear)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }

            Spacer()

            Text("Agent Screen Studio")
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(palette.surfaceTextMuted)
                .padding(.horizontal, 10)
                .padding(.bottom, 4)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 16)
        .frame(width: 196)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .background(palette.settingsSidebar)
    }

    // MARK: - Right Detail Pane

    private var detailPane: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    pageHeader
                    dependenciesCard
                        .id(SettingsSection.environment.anchorId)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("全局快捷键").font(.headline)
                        Text("开始或停止录制　⌃⌥⌘R")
                        Text("框选并录制　　　⌃⌥⌘A")
                        if !viewModel.unavailableShortcuts.isEmpty {
                            Text("快捷键未能注册：" + viewModel.unavailableShortcuts.joined(separator: "、") + "。仍可使用录制按钮。")
                                .foregroundStyle(palette.warnInk)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    mcpConfigCard
                        .id(SettingsSection.mcp.anchorId)
                }
                .padding(.horizontal, 26)
                .padding(.vertical, 22)
                .frame(maxWidth: 960, alignment: .leading)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(palette.settingsCanvas)
            .onChange(of: uiState.selectedSection) { _, next in
                if reduceMotion {
                    proxy.scrollTo(next.anchorId, anchor: .top)
                } else {
                    withAnimation(.easeOut(duration: 0.18)) {
                        proxy.scrollTo(next.anchorId, anchor: .top)
                    }
                }
            }
        }
    }

    private var pageHeader: some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 4) {
                Text("工作台设置")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(palette.surfaceTextPrimary)
                Text("管理录制的保存位置，或连接支持 MCP 的客户端。")
                    .font(.system(size: 12.5, weight: .regular))
                    .foregroundStyle(palette.surfaceTextSecondary)
            }

            Spacer(minLength: 12)

            Button("重新检查") {
                viewModel.refreshEnvironmentAndPermissions()
            }
            .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .secondary, height: 34, horizontalPadding: 16))
        }
    }

    // MARK: - Card 1: Dependencies & Sessions Directory

    private var dependenciesCard: some View {
        let items = dependencyItems
        let readyCount = items.filter { $0.url != nil }.count
        let allReady = readyCount == items.count

        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center) {
                Text("录制与导出")
                    .font(.headline)
                Spacer()
                Text(allReady ? "已就绪" : "应用组件不完整")
                    .foregroundStyle(allReady ? palette.readyInk : palette.warnInk)
            }
            .padding(16)
            DisclosureGroup("技术诊断") {
                ForEach(items) { item in dependencyRow(item) }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 8)
            sessionsDirectoryRow
        }
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surfaceCard)
                .shadow(color: palette.isDark ? .clear : Color.black.opacity(0.03), radius: 6, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(palette.surfaceHairline, lineWidth: 1)
        )
    }

    private func dependencyRow(_ item: DependencyItem) -> some View {
        let isReady = item.url != nil
        let fullPath = item.url?.path ?? item.missingText
        let displayPath = item.url.map { abbreviatePath($0.path) } ?? item.missingText

        return HStack(alignment: .center, spacing: 16) {
            Text(item.label)
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(palette.surfaceTextPrimary)
                .frame(width: 124, alignment: .leading)

            Text(displayPath)
                .font(.system(size: 12, weight: .regular, design: .monospaced))
                .foregroundStyle(
                    isReady
                        ? palette.surfaceTextSecondary
                        : palette.surfaceTextMuted
                )
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(fullPath)

            HStack(spacing: 6) {
                Circle()
                    .fill(isReady ? palette.readyInk : palette.warnInk)
                    .frame(width: 6, height: 6)
                Text(isReady ? "就绪" : "未找到")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(
                        isReady
                            ? palette.readyInk
                            : palette.warnInk
                    )
            }
            .frame(minWidth: 56, alignment: .trailing)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 11)
        .accessibilityElement(children: .combine)
    }

    private var sessionsDirectoryRow: some View {
        let fullPath = viewModel.runtimePaths.sessionsRootURL.path
        let displayPath = abbreviatePath(fullPath)

        return HStack(alignment: .center, spacing: 16) {
            Text("默认保存目录")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.surfaceTextSecondary)
                .frame(width: 124, alignment: .leading)

            Text(displayPath)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.surfaceTextPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .help(fullPath)

            Button("更改目录...") {
                viewModel.chooseSessionsRootDirectory()
            }
            .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .link))
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
    }

    // MARK: - Card 2: MCP Stdio Configuration

    private var mcpConfigCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("MCP Stdio 配置")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.surfaceTextPrimary)
                    Text("在这台 Mac 上生成的路径。移动 App 或会话目录后，请再次复制。")
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(palette.surfaceTextSecondary)
                }

                Spacer(minLength: 12)

                Button {
                    viewModel.copyMcpConfigToPasteboard()
                    triggerCopyFeedback()
                } label: {
                    HStack(spacing: 5) {
                        if uiState.copiedFeedback {
                            Image(systemName: "checkmark")
                                .font(.system(size: 11, weight: .bold))
                        }
                        Text(uiState.copiedFeedback ? "已复制" : "复制 JSON")
                    }
                }
                .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .primaryBlue, height: 34, horizontalPadding: 16))
                .disabled(!canCopyMcpConfig)
                .help(canCopyMcpConfig ? "复制当前 Mac 的 MCP Stdio JSON 配置" : "缺少必要依赖，暂不可复制")
            }

            if canCopyMcpConfig {
                mcpReadyCodeBlock
            } else {
                mcpMissingNoticeBanner
            }
        }
        .padding(20)
        .background(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(palette.surfaceCard)
                .shadow(color: palette.isDark ? .clear : Color.black.opacity(0.03), radius: 6, y: 2)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .stroke(palette.surfaceHairline, lineWidth: 1)
        )
    }

    private var mcpReadyCodeBlock: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            Text(viewModel.mcpConfigJSON)
                .font(.system(size: 11.5, weight: .regular, design: .monospaced))
                .foregroundStyle(palette.surfaceTextPrimary)
                .lineSpacing(3.5)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.codeWell)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.surfaceHairline, lineWidth: 1)
        )
    }

    private var mcpMissingNoticeBanner: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.warnInk)
                Text("暂时无法生成连接配置")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(palette.surfaceTextPrimary)
            }

            Text(missingSummaryText)
                .font(.system(size: 12, weight: .regular))
                .foregroundStyle(palette.surfaceTextSecondary)
                .fixedSize(horizontal: false, vertical: true)

            Button("重新检查") {
                viewModel.refreshEnvironmentAndPermissions()
            }
            .buttonStyle(StudioAdaptiveSurfaceButtonStyle(tone: .secondary, height: 32, horizontalPadding: 14))
            .padding(.top, 2)
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(palette.warnBannerFill)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(palette.warnBannerBorder, lineWidth: 1)
        )
    }

    // MARK: - Helpers

    private var dependencyItems: [DependencyItem] {
        let paths = viewModel.runtimePaths
        return [
            DependencyItem(
                id: "agent-capture",
                label: "录制助手",
                url: paths.agentCaptureURL,
                missingText: "未找到可执行文件"
            ),
            DependencyItem(
                id: "export-script",
                label: "成片导出脚本",
                url: paths.exportScriptURL,
                missingText: "未找到入口脚本"
            ),
            DependencyItem(
                id: "mcp-entry",
                label: "包内 MCP 服务",
                url: paths.mcpEntryURL,
                missingText: "未找到入口脚本"
            ),
            DependencyItem(
                id: "node",
                label: "Node.js",
                url: paths.nodeURL,
                missingText: "未找到可执行文件"
            ),
            DependencyItem(
                id: "ffmpeg",
                label: "FFmpeg",
                url: paths.ffmpegURL,
                missingText: "未找到可执行文件"
            )
        ]
    }

    private var mcpConfigTrimmed: String {
        viewModel.mcpConfigJSON.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canCopyMcpConfig: Bool {
        let issue = viewModel.mcpConfigIssue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return issue.isEmpty && !mcpConfigTrimmed.isEmpty
    }

    private var missingSummaryText: String {
        let paths = viewModel.runtimePaths
        let mcpComponents: [(name: String, available: Bool)] = [
            ("录制助手", paths.agentCaptureURL != nil),
            ("包内 MCP 服务", paths.mcpEntryURL != nil),
            ("Node.js", paths.nodeURL != nil),
            ("FFmpeg", paths.ffmpegURL != nil)
        ]
        let missing = mcpComponents.filter { !$0.available }.map(\.name)
        let ready = mcpComponents.filter { $0.available }.map(\.name)

        if !missing.isEmpty {
            let installClause = "缺少\(joinChineseList(missing))。请重新安装完整应用后检查。"
            if ready.isEmpty {
                return installClause
            }
            return "\(installClause)\(joinChineseList(ready)) 已就绪。"
        }
        return viewModel.mcpConfigIssue ?? "运行依赖尚未完整就绪，请补齐后重新检查。"
    }

    private func joinChineseList(_ items: [String]) -> String {
        switch items.count {
        case 0: return ""
        case 1: return items[0]
        case 2: return "\(items[0])和\(items[1])"
        default:
            let head = items.dropLast().joined(separator: "、")
            return "\(head)和\(items.last ?? "")"
        }
    }

    private func abbreviatePath(_ path: String) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        if path == home {
            return "~"
        }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }

    private func closeSettings() {
        if let onClose {
            onClose()
        } else {
            dismiss()
        }
    }

    private func triggerCopyFeedback() {
        withAnimation(StudioSurfaceMotion.quick(reduceMotion)) {
            uiState.copiedFeedback = true
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1600))
            guard !Task.isCancelled else { return }
            withAnimation(StudioSurfaceMotion.quick(reduceMotion)) {
                uiState.copiedFeedback = false
            }
        }
    }
}
