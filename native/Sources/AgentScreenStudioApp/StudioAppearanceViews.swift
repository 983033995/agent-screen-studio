import SwiftUI

// MARK: - Appearance Metadata (Synced with packages/renderer & packages/planner)

enum StudioAppearancePalette {
    struct WallpaperVisualSpec: Sendable {
        let title: String
        let subtitle: String
        let fromHex: String?
        let toHex: String?
        let angleDeg: Double

        var isGradient: Bool {
            fromHex != nil && toHex != nil
        }
    }

    struct CameraStyleVisualSpec: Sendable {
        let title: String
        let shortTitle: String
        let tag: String
        let summary: String
        let accentSymbol: String
    }

    struct BackgroundSwatchSpec: Identifiable, Sendable {
        let hex: String
        let label: String
        var id: String { hex }
    }

    static let backgroundSwatches: [BackgroundSwatchSpec] = [
        BackgroundSwatchSpec(hex: "#111318", label: "深墨蓝"),
        BackgroundSwatchSpec(hex: "#000000", label: "纯黑"),
        BackgroundSwatchSpec(hex: "#1e2430", label: "石板灰"),
        BackgroundSwatchSpec(hex: "#eef2f7", label: "浅雾白")
    ]

    static func wallpaperSpec(for preset: ExportWallpaperPreset) -> WallpaperVisualSpec {
        // Hex colors and angles match packages/renderer/src/packaging.ts GRADIENTS.
        switch preset {
        case .none:
            return WallpaperVisualSpec(
                title: "纯色画布",
                subtitle: "使用自定义纯色背景",
                fromHex: nil,
                toHex: nil,
                angleDeg: 135
            )
        case .midnight:
            return WallpaperVisualSpec(
                title: "午夜蓝紫",
                subtitle: "沉稳深邃渐变",
                fromHex: "#111827",
                toHex: "#312e81",
                angleDeg: 135
            )
        case .aurora:
            return WallpaperVisualSpec(
                title: "极光青蓝",
                subtitle: "清透科技光感",
                fromHex: "#0f172a",
                toHex: "#2dd4bf",
                angleDeg: 150
            )
        case .sunset:
            return WallpaperVisualSpec(
                title: "落日暖霞",
                subtitle: "高对比洋红橙金",
                fromHex: "#521c58",
                toHex: "#ff9166",
                angleDeg: 125
            )
        case .ocean:
            return WallpaperVisualSpec(
                title: "深海蔚蓝",
                subtitle: "通透蓝调层次",
                fromHex: "#0b2447",
                toHex: "#19a7ce",
                angleDeg: 145
            )
        case .graphite:
            return WallpaperVisualSpec(
                title: "石墨冷灰",
                subtitle: "低饱和暗调灰",
                fromHex: "#111318",
                toHex: "#4b5563",
                angleDeg: 135
            )
        case .dawn:
            return WallpaperVisualSpec(
                title: "朝霞暖紫",
                subtitle: "柔和紫橙过渡",
                fromHex: "#6d5a9e",
                toHex: "#ffd5a6",
                angleDeg: 120
            )
        }
    }

    static func cameraStyleSpec(for style: ExportCameraStyle) -> CameraStyleVisualSpec {
        switch style {
        case .cinematic:
            return CameraStyleVisualSpec(
                title: "电影平滑",
                shortTitle: "平滑",
                tag: "cinematic",
                summary: "柔顺 S 曲线推拉衔接",
                accentSymbol: "camera.aperture"
            )
        case .snappy:
            return CameraStyleVisualSpec(
                title: "利落快推",
                shortTitle: "快速",
                tag: "snappy",
                summary: "疾速到位并带微回弹",
                accentSymbol: "bolt.horizontal.fill"
            )
        case .arc:
            return CameraStyleVisualSpec(
                title: "抛物线巡航",
                shortTitle: "巡航",
                tag: "arc",
                summary: "大跨度先拉远再推近",
                accentSymbol: "point.topleft.down.to.point.bottomright.curvepath"
            )
        case .cut:
            return CameraStyleVisualSpec(
                title: "干脆硬切",
                shortTitle: "硬切",
                tag: "cut",
                summary: "零过渡帧直接切焦点",
                accentSymbol: "scissors"
            )
        case .steady:
            return CameraStyleVisualSpec(
                title: "沉稳推移",
                shortTitle: "沉稳",
                tag: "steady",
                summary: "匀缓推进不产生回弹",
                accentSymbol: "viewfinder"
            )
        case .drift:
            return CameraStyleVisualSpec(
                title: "呼吸缓推",
                shortTitle: "缓推",
                tag: "drift",
                summary: "到位后持续缓慢推近，保持呼吸感",
                accentSymbol: "arrow.up.left.and.down.right.magnifyingglass"
            )
        case .pulse:
            return CameraStyleVisualSpec(
                title: "两段定焦",
                shortTitle: "定焦",
                tag: "pulse",
                summary: "先广角定位再急速推近，节奏分明",
                accentSymbol: "scope"
            )
        }
    }

    /// Evaluates a normalized 0...1 zoom envelope over a 2.8-second showcase cycle
    /// so inspector and stage previews match each planner camera style.
    static func cameraMotionEnvelope(
        style: ExportCameraStyle,
        elapsed: Double,
        cycleDuration: Double = 2.8
    ) -> Double {
        let t = max(0.0, elapsed).truncatingRemainder(dividingBy: cycleDuration)
        let smooth = { (x: Double) -> Double in
            let v = min(1.0, max(0.0, x))
            return v * v * v * (v * (v * 6.0 - 15.0) + 10.0)
        }
        let expoOut = { (x: Double) -> Double in
            let v = min(1.0, max(0.0, x))
            return v >= 1.0 ? 1.0 : 1.0 - pow(2.0, -10.0 * v)
        }

        switch style {
        case .cut:
            return t >= 0.38 && t < 1.96 ? 1.0 : 0.0
        case .snappy:
            return expoOut((t - 0.28) / 0.22) * (1.0 - expoOut((t - 1.84) / 0.22))
        case .steady:
            return smooth((t - 0.26) / 0.62) * (1.0 - smooth((t - 1.72) / 0.62))
        case .cinematic:
            return smooth((t - 0.26) / 0.36) * (1.0 - smooth((t - 1.84) / 0.36))
        case .arc:
            let envelope = smooth((t - 0.22) / 0.36) * (1.0 - smooth((t - 2.04) / 0.36))
            let dip = 0.44 * max(0.0, 1.0 - pow((t - 1.25) / 0.37, 2.0))
            return envelope * (1.0 - dip)
        case .drift:
            if t < 0.24 { return 0.0 }
            if t < 0.66 { return 0.78 * smooth((t - 0.24) / 0.42) }
            if t < 2.02 { return 0.78 + 0.22 * ((t - 0.66) / 1.36) }
            if t < 2.44 { return 1.0 - smooth((t - 2.02) / 0.42) }
            return 0.0
        case .pulse:
            if t < 0.24 { return 0.0 }
            if t < 0.44 { return 0.48 * expoOut((t - 0.24) / 0.20) }
            if t < 0.74 { return 0.48 }
            if t < 0.98 { return 0.48 + 0.52 * expoOut((t - 0.74) / 0.24) }
            if t < 1.98 { return 1.0 }
            if t < 2.26 { return 1.0 - expoOut((t - 1.98) / 0.28) }
            return 0.0
        }
    }

    static func color(fromHex hex: String) -> Color {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else {
            return Color(red: 0.067, green: 0.075, blue: 0.094)
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }

    static func backdropShapeStyle(
        wallpaper: ExportWallpaperPreset,
        solidHex: String
    ) -> AnyShapeStyle {
        let spec = wallpaperSpec(for: wallpaper)
        guard let fromHex = spec.fromHex, let toHex = spec.toHex else {
            return AnyShapeStyle(color(fromHex: solidHex))
        }
        let radians = (spec.angleDeg.truncatingRemainder(dividingBy: 360.0)) * .pi / 180.0
        let dx = cos(radians)
        let dy = sin(radians)
        let norm = max(abs(dx), abs(dy), 0.0001)
        let sx = 0.5 - 0.5 * (dx / norm)
        let sy = 0.5 - 0.5 * (dy / norm)
        let ex = 0.5 + 0.5 * (dx / norm)
        let ey = 0.5 + 0.5 * (dy / norm)
        return AnyShapeStyle(
            LinearGradient(
                colors: [color(fromHex: fromHex), color(fromHex: toHex)],
                startPoint: UnitPoint(x: sx, y: sy),
                endPoint: UnitPoint(x: ex, y: ey)
            )
        )
    }
}

// MARK: - Designed 3-Tab Inspector Content (Designs 01–06)

struct StudioDesignedInspectorContent: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @ObservedObject var viewModel: StudioViewModel

    let tab: StudioInspectorTab
    var isDarkMode: Bool? = nil
    let isRecorder: Bool
    var activeZoomSegment: StudioZoomSegment? = nil
    var allZoomSegments: [StudioZoomSegment] = []
    var onSelectZoomSegment: ((StudioZoomSegment) -> Void)? = nil

    private var effectiveIsDark: Bool {
        isDarkMode ?? (colorScheme == .dark)
    }

    private var primaryText: Color {
        effectiveIsDark ? StudioDesign.darkTextPrimary : StudioDesign.lightTextPrimary
    }

    private var secondaryText: Color {
        effectiveIsDark ? StudioDesign.darkTextSecondary : StudioDesign.lightTextSecondary
    }

    private var mutedText: Color {
        effectiveIsDark ? StudioDesign.darkTextMuted : StudioDesign.lightTextMuted
    }

    private var dividerColor: Color {
        effectiveIsDark ? StudioDesign.darkHairline : Color.black.opacity(0.07)
    }

    private var wellBg: Color {
        effectiveIsDark ? StudioDesign.darkElevatedBg : StudioDesign.lightWellBg
    }

    private var inputSurfaceBg: Color {
        effectiveIsDark ? StudioDesign.darkElevatedBg : StudioDesign.lightCardBg
    }

    private var inputSurfaceBorder: Color {
        effectiveIsDark ? StudioDesign.darkHairlineStrong : Color.black.opacity(0.10)
    }

    private var paddingPxDisplay: Int {
        Int((viewModel.paddingRatio * 600.0).rounded())
    }

    var body: some View {
        switch tab {
        case .canvas:
            canvasTabContent
        case .camera:
            cameraTabContent
        case .mouse:
            mouseTabContent
        }
    }

    // MARK: Canvas Tab (Adaptive Light & Dark)

    private var canvasTabContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if !isRecorder {
                VStack(alignment: .leading, spacing: 6) {
                    Text("画布样式")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(secondaryText)

                    HStack {
                        Text("16:9")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(primaryText)
                        Text("·")
                            .foregroundStyle(mutedText)
                        let dims = viewModel.resolutionPreset.dimensions
                        Text("\(dims.width) × \(dims.height)")
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(secondaryText)
                        Spacer()
                        Picker("分辨率", selection: $viewModel.resolutionPreset) {
                            ForEach(ExportResolutionPreset.allCases) { preset in
                                Text(preset.rawValue.uppercased()).tag(preset)
                            }
                        }
                        .pickerStyle(.menu)
                        .labelsHidden()
                        .frame(width: 82)
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 6) {
                    Text("画布比例")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(primaryText)

                    Picker("画布比例", selection: $viewModel.resolutionPreset) {
                        ForEach(ExportResolutionPreset.allCases) { preset in
                            Text("16:9 · \(preset.rawValue.uppercased())").tag(preset)
                        }
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(inputSurfaceBg)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .stroke(inputSurfaceBorder, lineWidth: 1)
                    )
                }
            }

            inspectorSlider(
                title: isRecorder ? "边距 (留白)" : "留白",
                valueLabel: "\(paddingPxDisplay) px",
                value: $viewModel.paddingRatio,
                range: 0.0...0.16,
                step: 0.02
            )

            inspectorSlider(
                title: "圆角",
                valueLabel: "\(Int(viewModel.cornerRadiusPx.rounded())) px",
                value: $viewModel.cornerRadiusPx,
                range: 0.0...24.0,
                step: 2.0
            )

            wallpaperSection

            if !isRecorder {
                Rectangle().fill(dividerColor).frame(height: 1)

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("硬件编码")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(primaryText)
                        Text("Apple VideoToolbox")
                            .font(.system(size: 10.5))
                            .foregroundStyle(mutedText)
                    }
                    Spacer()
                    Button {
                        viewModel.fastExport.toggle()
                    } label: {
                        Text(viewModel.fastExport ? "开启" : "兼容")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(viewModel.fastExport ? StudioDesign.readyGreen : secondaryText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .background(
                                Capsule().fill(
                                    viewModel.fastExport
                                        ? StudioDesign.readyGreen.opacity(0.16)
                                        : wellBg
                                )
                            )
                            .overlay(
                                Capsule().stroke(
                                    viewModel.fastExport
                                        ? StudioDesign.readyGreen.opacity(0.35)
                                        : dividerColor,
                                    lineWidth: 0.8
                                )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("硬件编码开关")
                }
            }

            Rectangle().fill(dividerColor).frame(height: 1)

            if isRecorder {
                advancedAutoEditDisclosure
            } else {
                Text("需要剪切、调整倍速或转场时，请进入「剪辑原片」。")
                    .font(.caption)
                    .foregroundStyle(secondaryText)
            }
        }
    }

    private var wallpaperSection: some View {
        let idleWallpaperBorder = effectiveIsDark ? Color.white.opacity(0.14) : Color.black.opacity(0.10)
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(isRecorder ? "背景壁纸" : "壁纸")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(primaryText)
                Spacer()
                Text(StudioAppearancePalette.wallpaperSpec(for: viewModel.wallpaper).title)
                    .font(.system(size: 11))
                    .foregroundStyle(mutedText)
            }

            if !isRecorder {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 42, maximum: 56), spacing: 7)],
                    spacing: 7
                ) {
                    ForEach(ExportWallpaperPreset.allCases) { preset in
                        let isSelected = viewModel.wallpaper == preset
                        let spec = StudioAppearancePalette.wallpaperSpec(for: preset)
                        Button {
                            withAnimation(StudioMotion.snappy(reduceMotion)) {
                                viewModel.wallpaper = preset
                            }
                        } label: {
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .fill(StudioAppearancePalette.backdropShapeStyle(wallpaper: preset, solidHex: viewModel.backgroundHex))
                                .frame(height: 30)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .stroke(isSelected ? StudioDesign.actionBlue : idleWallpaperBorder, lineWidth: isSelected ? 2 : 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(spec.title)
                        .accessibilityLabel("壁纸 \(spec.title)")
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                }
            } else {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), spacing: 8),
                        GridItem(.flexible(), spacing: 8)
                    ],
                    spacing: 8
                ) {
                    ForEach(ExportWallpaperPreset.allCases) { preset in
                        let isSelected = viewModel.wallpaper == preset
                        let spec = StudioAppearancePalette.wallpaperSpec(for: preset)
                        Button {
                            withAnimation(StudioMotion.snappy(reduceMotion)) {
                                viewModel.wallpaper = preset
                            }
                        } label: {
                            VStack(spacing: 4) {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(StudioAppearancePalette.backdropShapeStyle(wallpaper: preset, solidHex: viewModel.backgroundHex))
                                    .frame(height: 44)
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .stroke(
                                                isSelected ? StudioDesign.actionBlue : idleWallpaperBorder,
                                                lineWidth: isSelected ? 2 : 1
                                            )
                                    )
                                Text(spec.title)
                                    .font(.system(size: 11, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(isSelected ? primaryText : secondaryText)
                                    .lineLimit(1)
                            }
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("壁纸 \(spec.title)")
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                }
            }

            if viewModel.wallpaper == .none {
                HStack(spacing: 6) {
                    ForEach(StudioAppearancePalette.backgroundSwatches) { swatch in
                        let isSelected = viewModel.backgroundHex.caseInsensitiveCompare(swatch.hex) == .orderedSame
                        Button {
                            viewModel.backgroundHex = swatch.hex
                        } label: {
                            Circle()
                                .fill(StudioAppearancePalette.color(fromHex: swatch.hex))
                                .frame(width: 20, height: 20)
                                .overlay(
                                    Circle().stroke(
                                        isSelected ? StudioDesign.actionBlue : (effectiveIsDark ? Color.white.opacity(0.24) : Color.black.opacity(0.18)),
                                        lineWidth: isSelected ? 2 : 1
                                    )
                                )
                        }
                        .buttonStyle(.plain)
                        .help(swatch.label)
                        .accessibilityLabel("纯色 \(swatch.label)")
                    }
                    Spacer()
                }
                .padding(.top, 2)
            }
        }
    }

    // MARK: Camera Tab (Adaptive Light & Dark)

    private var cameraTabContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            if isRecorder {
                StudioWebcamLayoutPanel(layout: $viewModel.webcamRecordingLayout, isDarkMode: effectiveIsDark)
                    .disabled(viewModel.recordingState.isBusy)
            } else if viewModel.selectedSessionHasWebcam {
                StudioWebcamLayoutPanel(layout: $viewModel.selectedWebcamLayout, isDarkMode: effectiveIsDark)
                    .onChange(of: viewModel.selectedWebcamLayout) { _, _ in
                        viewModel.saveSelectedWebcamLayout()
                    }
                if let session = viewModel.selectedSession,
                   FileManager.default.fileExists(atPath: session.sessionDir.appendingPathComponent("privacy-track.json").path) {
                    Label("脱敏轨只覆盖屏幕画面，不会遮挡摄像头画面。", systemImage: "info.circle.fill")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(StudioDesign.warningAmber)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 7)
                        .background(RoundedRectangle(cornerRadius: 8).fill(StudioDesign.warningAmber.opacity(0.12)))
                }
            }
            CameraStyleInspectorPreviewStage(
                cameraStyle: viewModel.cameraStyle,
                wallpaper: viewModel.wallpaper,
                backgroundHex: viewModel.backgroundHex,
                paddingRatio: viewModel.paddingRatio,
                cornerRadiusPx: viewModel.cornerRadiusPx,
                maxZoom: viewModel.maxZoom,
                isDarkMode: effectiveIsDark
            )

            VStack(alignment: .leading, spacing: 8) {
                Text("运镜曲线")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(secondaryText)

                VStack(spacing: 7) {
                    ForEach(ExportCameraStyle.allCases) { style in
                        let spec = StudioAppearancePalette.cameraStyleSpec(for: style)
                        let isSelected = viewModel.cameraStyle == style

                        Button {
                            withAnimation(StudioMotion.snappy(reduceMotion)) {
                                viewModel.cameraStyle = style
                            }
                        } label: {
                            HStack(spacing: 10) {
                                MiniCameraCurveGlyph(style: style, isSelected: isSelected, isDark: effectiveIsDark)
                                    .frame(width: 44, height: 24)

                                VStack(alignment: .leading, spacing: 1.5) {
                                    Text(spec.shortTitle)
                                        .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                                        .foregroundStyle(isSelected ? primaryText : secondaryText)
                                    Text(spec.summary)
                                        .font(.system(size: 10, weight: .regular))
                                        .foregroundStyle(mutedText)
                                        .lineLimit(1)
                                }

                                Spacer()

                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .bold))
                                        .foregroundStyle(StudioDesign.actionLinkBlue)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(
                                        isSelected
                                            ? (effectiveIsDark ? StudioDesign.darkElevatedBg : StudioDesign.lightSelectionFill)
                                            : (effectiveIsDark ? StudioDesign.darkTrackRecess : StudioDesign.lightWellBg)
                                    )
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(
                                        isSelected
                                            ? (effectiveIsDark ? Color.white.opacity(0.28) : StudioDesign.actionBlue.opacity(0.45))
                                            : dividerColor,
                                        lineWidth: 1
                                    )
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help("\(spec.title)：\(spec.summary)")
                        .accessibilityLabel("运镜曲线 \(spec.title)")
                        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                    }
                }
            }

            inspectorSlider(
                title: "最大倍率",
                valueLabel: String(format: "%.1f×", viewModel.maxZoom),
                value: $viewModel.maxZoom,
                range: 1.4...3.0,
                step: 0.1
            )

            inspectorSlider(
                title: "运动模糊",
                valueLabel: String(format: "%.2f", viewModel.motionBlurStrength),
                value: $viewModel.motionBlurStrength,
                range: 0.0...0.6,
                step: 0.05
            )

            if !isRecorder {
                Rectangle().fill(dividerColor).frame(height: 1)

                VStack(alignment: .leading, spacing: 8) {
                    Text("当前运镜段")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(primaryText)

                    if let seg = activeZoomSegment ?? allZoomSegments.first {
                        Button {
                            onSelectZoomSegment?(seg)
                        } label: {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack {
                                    Text("\(formatTenthSeconds(ms: seg.startMs))–\(formatTenthSeconds(ms: seg.endMs))")
                                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(secondaryText)
                                    Spacer()
                                    Text(String(format: "%.1f×", seg.peakScale))
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .monospacedDigit()
                                        .foregroundStyle(primaryText)
                                }

                                if let reason = seg.reason, !reason.isEmpty {
                                    Text(reason)
                                        .font(.system(size: 10.5))
                                        .foregroundStyle(mutedText)
                                        .lineLimit(1)
                                }

                                Text("关键帧 \(seg.points.count) 个")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(mutedText)
                            }
                            .padding(9)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(wellBg)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(dividerColor, lineWidth: 1)
                            )
                        }
                        .buttonStyle(.plain)
                    } else {
                        Text("当前会话尚未生成运镜段；点击导出或在录制时标记焦点即可自动规划。")
                            .font(.system(size: 11))
                            .foregroundStyle(mutedText)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }
    }

    // MARK: Mouse Tab (Adaptive Light & Dark + Preserved Mini-Stage)

    private var mouseTabContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            StudioClickEffectPicker(
                isEnabled: $viewModel.showClickEffects,
                selection: $viewModel.clickEffectStyle
            )

            if isRecorder {
                Rectangle().fill(dividerColor).frame(height: 1)

                Toggle("录屏保留系统光标", isOn: $viewModel.captureSystemCursor)
                    .font(.system(size: 12))
                    .foregroundStyle(primaryText)
                    .disabled(viewModel.recordingState.isBusy)

                Toggle(
                    viewModel.captureMode == .display
                        ? "点击桌面自动标记焦点"
                        : "点击窗口自动标记焦点",
                    isOn: $viewModel.autoFocusOnClick
                )
                .font(.system(size: 12))
                .foregroundStyle(primaryText)
                .disabled(viewModel.recordingState.isBusy)
            }
        }
    }

    // MARK: Shared Helpers

    private func inspectorSlider(
        title: String,
        valueLabel: String,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(primaryText)
                Spacer()
                Text(valueLabel)
                    .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(secondaryText)
            }
            Slider(value: value, in: range, step: step)
                .tint(StudioDesign.actionLinkBlue)
        }
    }

    private var advancedAutoEditDisclosure: some View {
        DisclosureGroup {
            VStack(alignment: .leading, spacing: 9) {
                if isRecorder {
                    Toggle("停止录制后自动生成 MP4", isOn: $viewModel.autoExportOnStop)
                        .font(.system(size: 11.5))
                        .foregroundStyle(primaryText)
                        .disabled(viewModel.recordingState.isBusy)
                }

                Toggle("自动裁剪片头/片尾无交互", isOn: $viewModel.autoTrimIdle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(primaryText)

                HStack {
                    Text("长停顿快进")
                        .font(.system(size: 11.5))
                        .foregroundStyle(secondaryText)
                    Spacer()
                    Picker("长停顿智能快进", selection: $viewModel.idleSpeedup) {
                        Text("关闭").tag(1.0)
                        Text("1.5×").tag(1.5)
                        Text("2.0×").tag(2.0)
                        Text("2.5×").tag(2.5)
                    }
                    .pickerStyle(.menu)
                    .labelsHidden()
                    .frame(width: 82)
                }

                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("起点 (ms)")
                            .font(.system(size: 10))
                            .foregroundStyle(mutedText)
                        TextField("自动", text: $viewModel.trimStartMsText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        Text("终点 (ms)")
                            .font(.system(size: 10))
                            .foregroundStyle(mutedText)
                        TextField("自动", text: $viewModel.trimEndMsText)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                    }
                }
            }
            .padding(.top, 8)
        } label: {
            Text(isRecorder ? "录制与自动精剪选项" : "自动精剪与片头尾")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(secondaryText)
        }
    }

    private func formatTenthSeconds(ms: Int) -> String {
        let clamped = max(0, ms)
        let mins = clamped / 60_000
        let secs = (clamped % 60_000) / 1000
        let tenths = (clamped % 1000) / 100
        return String(format: "%02d:%02d.%01d", mins, secs, tenths)
    }
}

private struct StudioWebcamLayoutPanel: View {
    @Binding var layout: StudioWebcamLayout
    let isDarkMode: Bool

    private var primaryText: Color { isDarkMode ? StudioDesign.darkTextPrimary : StudioDesign.lightTextPrimary }
    private var secondaryText: Color { isDarkMode ? StudioDesign.darkTextSecondary : StudioDesign.lightTextSecondary }
    private var well: Color { isDarkMode ? StudioDesign.darkTrackRecess : StudioDesign.lightWellBg }

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("摄像头画中画")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(primaryText)
                Spacer()
                Text("\(Int(layout.size * 100))% 宽")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(secondaryText)
            }

            preview
                .frame(maxWidth: .infinity)
                .aspectRatio(16 / 9, contentMode: .fit)
                .accessibilityLabel("摄像头画中画布局预览")

            HStack(spacing: 6) {
                ForEach(StudioWebcamShape.allCases) { shape in
                    Button {
                        layout.shape = shape
                    } label: {
                        Text(shape.title)
                            .font(.system(size: 10.5, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 6)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(layout.shape == shape ? StudioDesign.actionBlue.opacity(isDarkMode ? 0.22 : 0.12) : well)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(shape.title)
                    .accessibilityAddTraits(layout.shape == shape ? .isSelected : [])
                }
            }

            VStack(alignment: .leading, spacing: 3) {
                HStack {
                    Text("大小").font(.system(size: 10.5)).foregroundStyle(secondaryText)
                    Spacer()
                    Text("\(Int(layout.size * 100))%").font(.system(size: 10, design: .monospaced)).foregroundStyle(secondaryText)
                }
                Slider(value: $layout.size, in: 0.12...0.50, step: 0.01)
                    .controlSize(.small)
                HStack {
                    Text("圆角").font(.system(size: 10.5)).foregroundStyle(secondaryText)
                    Spacer()
                    Text("\(Int(layout.cornerRadius * 100))%").font(.system(size: 10, design: .monospaced)).foregroundStyle(secondaryText)
                }
                Slider(value: $layout.cornerRadius, in: 0...0.50, step: 0.025)
                    .controlSize(.small)
                    .disabled(layout.shape == .circle)
                if layout.shape == .circle {
                    Text("圆形保持 1:1，原始画面会居中裁切")
                        .font(.system(size: 9.5))
                        .foregroundStyle(secondaryText)
                }
            }

            HStack(spacing: 6) {
                ForEach(StudioWebcamPosition.allCases) { position in
                    Button {
                        layout.position = position
                    } label: {
                        Image(systemName: symbol(for: position))
                            .font(.system(size: 11, weight: .medium))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6)
                                    .fill(layout.position == position ? StudioDesign.actionBlue.opacity(isDarkMode ? 0.22 : 0.12) : well)
                            )
                    }
                    .buttonStyle(.plain)
                    .help(position.title)
                    .accessibilityLabel(position.title)
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isDarkMode ? StudioDesign.darkElevatedBg : StudioDesign.lightWellBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .stroke(isDarkMode ? StudioDesign.darkHairline : Color.black.opacity(0.08), lineWidth: 1)
        )
    }

    private var preview: some View {
        GeometryReader { geometry in
            let size = layout.normalized.size
            let bubbleWidth = geometry.size.width * size
            let bubbleHeight = bubbleWidth * 9 / 16
            ZStack(alignment: alignment(for: layout.position)) {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [StudioDesign.actionBlue.opacity(0.20), well],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .overlay {
                        VStack(spacing: 5) {
                            Image(systemName: "macwindow")
                                .font(.system(size: 17, weight: .light))
                            Text("屏幕画面").font(.system(size: 9, weight: .medium))
                        }
                        .foregroundStyle(secondaryText.opacity(0.8))
                    }
                cameraBubble(width: bubbleWidth, height: bubbleHeight)
                    .padding(geometry.size.width * 0.025)
            }
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    @ViewBuilder
    private func cameraBubble(width: CGFloat, height: CGFloat) -> some View {
        let artwork = LinearGradient(
            colors: [Color.indigo.opacity(0.9), Color.purple.opacity(0.9)],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        if layout.shape == .circle {
            Circle()
                .fill(artwork)
                .overlay {
                    Image(systemName: "person.crop.circle.fill")
                        .font(.system(size: min(20, width * 0.28), weight: .regular))
                        .foregroundStyle(.white.opacity(0.95))
                }
                .frame(width: width, height: width)
        } else {
            RoundedRectangle(cornerRadius: min(height, width) * layout.normalized.cornerRadius, style: .continuous)
                .fill(artwork)
                .overlay {
                    Image(systemName: "person.crop.rectangle.fill")
                        .font(.system(size: min(20, width * 0.28), weight: .regular))
                        .foregroundStyle(.white.opacity(0.95))
                }
                .frame(width: width, height: height)
        }
    }

    private func alignment(for position: StudioWebcamPosition) -> Alignment {
        switch position {
        case .topLeft: .topLeading
        case .topRight: .topTrailing
        case .bottomLeft: .bottomLeading
        case .bottomRight: .bottomTrailing
        }
    }

    private func symbol(for position: StudioWebcamPosition) -> String {
        switch position {
        case .topLeft: "arrow.up.left.square"
        case .topRight: "arrow.up.right.square"
        case .bottomLeft: "arrow.down.left.square"
        case .bottomRight: "arrow.down.right.square"
        }
    }
}

private struct MiniCameraCurveGlyph: View {
    @Environment(\.colorScheme) private var colorScheme

    let style: ExportCameraStyle
    let isSelected: Bool
    var isDark: Bool? = nil

    var body: some View {
        let effectiveIsDark = isDark ?? (colorScheme == .dark)
        Canvas { context, size in
            let pad: CGFloat = 4
            let w = max(8, size.width - pad * 2)
            let lowY = size.height - 4
            let highY: CGFloat = 5
            let midY = size.height * 0.5

            var path = Path()
            switch style {
            case .cinematic:
                path.move(to: CGPoint(x: pad, y: lowY))
                path.addCurve(
                    to: CGPoint(x: pad + w, y: highY),
                    control1: CGPoint(x: pad + w * 0.45, y: lowY),
                    control2: CGPoint(x: pad + w * 0.55, y: highY)
                )
            case .snappy:
                path.move(to: CGPoint(x: pad, y: lowY))
                path.addQuadCurve(
                    to: CGPoint(x: pad + w, y: highY),
                    control: CGPoint(x: pad + w * 0.25, y: highY)
                )
            case .steady:
                path.move(to: CGPoint(x: pad, y: lowY))
                path.addLine(to: CGPoint(x: pad + w, y: highY))
            case .arc:
                path.move(to: CGPoint(x: pad, y: lowY))
                path.addCurve(
                    to: CGPoint(x: pad + w, y: highY),
                    control1: CGPoint(x: pad + w * 0.35, y: midY + 4),
                    control2: CGPoint(x: pad + w * 0.65, y: highY)
                )
            case .cut:
                path.move(to: CGPoint(x: pad, y: lowY))
                path.addLine(to: CGPoint(x: pad + w * 0.5, y: lowY))
                path.addLine(to: CGPoint(x: pad + w * 0.5, y: highY))
                path.addLine(to: CGPoint(x: pad + w, y: highY))
            case .drift:
                let arriveY = highY + (lowY - highY) * 0.30
                path.move(to: CGPoint(x: pad, y: lowY))
                path.addCurve(
                    to: CGPoint(x: pad + w * 0.42, y: arriveY),
                    control1: CGPoint(x: pad + w * 0.16, y: lowY),
                    control2: CGPoint(x: pad + w * 0.24, y: arriveY)
                )
                path.addLine(to: CGPoint(x: pad + w, y: highY))
            case .pulse:
                let establishY = midY + 1.5
                path.move(to: CGPoint(x: pad, y: lowY))
                path.addQuadCurve(
                    to: CGPoint(x: pad + w * 0.32, y: establishY),
                    control: CGPoint(x: pad + w * 0.08, y: establishY)
                )
                path.addLine(to: CGPoint(x: pad + w * 0.56, y: establishY))
                path.addQuadCurve(
                    to: CGPoint(x: pad + w, y: highY),
                    control: CGPoint(x: pad + w * 0.64, y: highY)
                )
            }

            let strokeColor: Color
            if isSelected {
                strokeColor = effectiveIsDark ? Color.white : StudioDesign.actionBlue
            } else {
                strokeColor = effectiveIsDark ? Color.white.opacity(0.55) : Color.black.opacity(0.45)
            }
            context.stroke(
                path,
                with: .color(strokeColor),
                style: StrokeStyle(lineWidth: 1.7, lineCap: .round, lineJoin: .round)
            )
        }
    }
}

private struct CameraStyleInspectorPreviewStage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let cameraStyle: ExportCameraStyle
    let wallpaper: ExportWallpaperPreset
    let backgroundHex: String
    let paddingRatio: Double
    let cornerRadiusPx: Double
    let maxZoom: Double
    let isDarkMode: Bool

    private final class PreviewClock: ObservableObject {
        @Published var start: Date? = Date()
    }
    @StateObject private var previewClock = PreviewClock()
    private let cycleDuration: Double = 2.8

    private var spec: StudioAppearancePalette.CameraStyleVisualSpec {
        StudioAppearancePalette.cameraStyleSpec(for: cameraStyle)
    }

    var body: some View {
        let dividerColor = isDarkMode ? StudioDesign.darkHairline : Color.black.opacity(0.08)
        let labelPrimary = isDarkMode ? StudioDesign.darkTextPrimary : StudioDesign.lightTextPrimary
        let labelMuted = isDarkMode ? StudioDesign.darkTextMuted : StudioDesign.lightTextMuted
        let containerBg = isDarkMode ? StudioDesign.darkTrackRecess : StudioDesign.lightWellBg

        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 6) {
                Image(systemName: spec.accentSymbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(StudioDesign.actionBlue)
                Text(spec.title)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(labelPrimary)
                Spacer()
                if !reduceMotion {
                    Button {
                        if previewClock.start == nil {
                            previewClock.start = Date()
                        } else {
                            previewClock.start = nil
                        }
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: previewClock.start == nil ? "play.fill" : "pause.fill")
                                .font(.system(size: 9))
                            Text(previewClock.start == nil ? "播放" : "暂停")
                                .font(.system(size: 10, weight: .medium))
                        }
                        .foregroundStyle(labelMuted)
                    }
                    .buttonStyle(.plain)
                    .help("播放或暂停运镜曲线实时预览")
                    .accessibilityLabel(previewClock.start == nil ? "播放运镜曲线预览" : "暂停运镜曲线预览")
                }
            }

            TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: previewClock.start == nil || reduceMotion)) { context in
                let elapsed: Double = {
                    guard let start = previewClock.start, !reduceMotion else {
                        return 1.05
                    }
                    return max(0.0, context.date.timeIntervalSince(start)).truncatingRemainder(dividingBy: cycleDuration)
                }()
                let amount = reduceMotion
                    ? 0.55
                    : StudioAppearancePalette.cameraMotionEnvelope(
                        style: cameraStyle,
                        elapsed: elapsed,
                        cycleDuration: cycleDuration
                    )
                let currentScale = 1.0 + (maxZoom - 1.0) * amount
                let progress = reduceMotion ? 0.45 : min(1.0, max(0.0, elapsed / cycleDuration))

                VStack(spacing: 6) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(StudioAppearancePalette.backdropShapeStyle(wallpaper: wallpaper, solidHex: backgroundHex))

                        GeometryReader { geo in
                            let padX = max(4, geo.size.width * paddingRatio * 0.7)
                            let padY = max(4, geo.size.height * paddingRatio * 0.7)
                            let radius = cornerRadiusPx <= 0 ? 0 : CGFloat(min(10.0, max(2.0, cornerRadiusPx * 0.45)))

                            RoundedRectangle(cornerRadius: radius, style: .continuous)
                                .fill(Color(red: 0.10, green: 0.11, blue: 0.15))
                                .overlay(
                                    ZStack(alignment: .topLeading) {
                                        RoundedRectangle(cornerRadius: radius, style: .continuous)
                                            .stroke(Color.white.opacity(0.14), lineWidth: 1)

                                        VStack(alignment: .leading, spacing: 4) {
                                            HStack(spacing: 3) {
                                                Circle().fill(Color(red: 0.96, green: 0.37, blue: 0.34)).frame(width: 4, height: 4)
                                                Circle().fill(Color(red: 0.98, green: 0.74, blue: 0.24)).frame(width: 4, height: 4)
                                                Circle().fill(Color(red: 0.25, green: 0.78, blue: 0.38)).frame(width: 4, height: 4)
                                                Spacer()
                                            }
                                            .padding(.horizontal, 6)
                                            .padding(.top, 5)

                                            HStack(spacing: 5) {
                                                RoundedRectangle(cornerRadius: 3)
                                                    .fill(StudioDesign.actionBlue.opacity(0.28))
                                                    .overlay(
                                                        RoundedRectangle(cornerRadius: 3)
                                                            .stroke(StudioDesign.actionBlue, lineWidth: 1)
                                                    )
                                                    .frame(width: 42, height: 22)
                                                VStack(alignment: .leading, spacing: 3) {
                                                    RoundedRectangle(cornerRadius: 2)
                                                        .fill(Color.white.opacity(0.18))
                                                        .frame(height: 4)
                                                    RoundedRectangle(cornerRadius: 2)
                                                        .fill(Color.white.opacity(0.10))
                                                        .frame(width: 48, height: 4)
                                                }
                                            }
                                            .padding(.horizontal, 6)
                                            .padding(.bottom, 5)
                                        }
                                        .scaleEffect(currentScale, anchor: .init(x: 0.30, y: 0.58))
                                    }
                                    .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
                                )
                                .padding(.horizontal, padX)
                                .padding(.vertical, padY)
                                .shadow(color: .black.opacity(0.32), radius: 5, y: 2)
                        }

                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                Text(String(format: "%.2f×", currentScale))
                                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                    .monospacedDigit()
                                    .foregroundStyle(.white.opacity(0.92))
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 2)
                                    .background(Capsule().fill(Color.black.opacity(0.58)))
                                    .padding(5)
                            }
                        }
                    }
                    .frame(height: 82)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))

                    GeometryReader { trackGeo in
                        let w = max(1, trackGeo.size.width)
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(dividerColor)
                                .frame(height: 3)
                            Capsule()
                                .fill(StudioDesign.actionBlue)
                                .frame(width: max(3, w * progress), height: 3)
                        }
                    }
                    .frame(height: 4)
                }
            }

            Text(spec.summary)
                .font(.system(size: 10.5, weight: .regular))
                .foregroundStyle(labelMuted)
                .lineLimit(2)
        }
        .padding(9)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(containerBg)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .stroke(dividerColor, lineWidth: 1)
        )
        .onChange(of: cameraStyle) { _, _ in
            if !reduceMotion {
                previewClock.start = Date()
            }
        }
    }
}

// MARK: - Live Canvas & Camera Preview Stage (Preserved for Compatibility)

struct StudioCanvasPreviewStage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @MainActor
    private final class PreviewPlayback: ObservableObject {
        @Published var start: Date? = nil
    }

    @StateObject private var preview = PreviewPlayback()

    let resolution: ExportResolutionPreset
    let cameraStyle: ExportCameraStyle
    let wallpaper: ExportWallpaperPreset
    let backgroundHex: String
    let paddingRatio: Double
    let cornerRadiusPx: Double
    let maxZoom: Double
    let motionBlurStrength: Double
    var showClickEffects: Bool = true
    var clickEffectStyle: StudioClickEffectStyle = .ring

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ZStack {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(StudioAppearancePalette.backdropShapeStyle(wallpaper: wallpaper, solidHex: backgroundHex))

                GeometryReader { geo in
                    let padX = max(3, geo.size.width * paddingRatio)
                    let padY = max(3, geo.size.height * paddingRatio)
                    let mockRadius = cornerRadiusPx <= 0 ? 0 : CGFloat(min(13.0, max(2.0, cornerRadiusPx * 0.55)))

                    TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: preview.start == nil || reduceMotion)) { context in
                        let amount = motionAmount(at: context.date)
                        mockWindowFrame(cornerRadius: mockRadius, motionAmount: amount)
                    }
                    .padding(.horizontal, padX)
                    .padding(.vertical, padY)
                    .shadow(
                        color: .black.opacity(cornerRadiusPx > 0 ? 0.50 : 0.28),
                        radius: cornerRadiusPx > 0 ? 11 : 4,
                        y: cornerRadiusPx > 0 ? 5 : 2
                    )
                }

                VStack {
                    Spacer()
                    HStack(spacing: 5) {
                        previewPill(resolution.rawValue.uppercased())
                        previewPill(StudioAppearancePalette.cameraStyleSpec(for: cameraStyle).title)
                        previewPill(String(format: "%.1fx", maxZoom))
                        if motionBlurStrength > 0.01 {
                            previewPill("模糊 \(String(format: "%.2f", motionBlurStrength))")
                        }
                        Spacer()
                        if !reduceMotion {
                            Button {
                                preview.start = preview.start == nil ? Date() : nil
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: preview.start == nil ? "play.fill" : "stop.fill")
                                    Text(preview.start == nil ? "运镜示意" : "停止")
                                }
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(StudioStageColors.mediaOverlayText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(Capsule().fill(Color.black.opacity(0.72)))
                                .overlay(Capsule().stroke(Color.white.opacity(0.20), lineWidth: 0.8))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(preview.start == nil ? "播放运镜示意" : "停止运镜示意")
                            .help("播放当前运镜风格的示意动画")
                        }
                    }
                    .padding(7)
                }
            }
            .frame(height: 122)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .stroke(StudioTheme.hairlineStrong, lineWidth: 1)
            )

            HStack(spacing: 6) {
                Text("成片画布比例与运镜曲线示意")
                    .font(.caption2)
                    .foregroundStyle(StudioTheme.textMuted)
                Spacer()
                if showClickEffects {
                    Text("点击：\(clickEffectStyle.title)")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(StudioTheme.accent)
                }
            }
        }
        .onChange(of: cameraStyle) { _, _ in
            if preview.start != nil {
                preview.start = Date()
            }
        }
    }

    private func motionAmount(at date: Date) -> Double {
        guard let start = preview.start, !reduceMotion else {
            return reduceMotion ? 0.35 : 0
        }
        let elapsed = max(0, date.timeIntervalSince(start))
        return StudioAppearancePalette.cameraMotionEnvelope(
            style: cameraStyle,
            elapsed: elapsed,
            cycleDuration: 2.8
        )
    }

    private func mockWindowFrame(cornerRadius: CGFloat, motionAmount: Double) -> some View {
        ZStack(alignment: .topLeading) {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(StudioStageColors.mockWindowBg.opacity(0.96))
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(StudioStageColors.mockWindowStroke, lineWidth: 1)
                )

            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 4) {
                    Circle().fill(Color(red: 0.96, green: 0.37, blue: 0.34)).frame(width: 5.5, height: 5.5)
                    Circle().fill(Color(red: 0.98, green: 0.74, blue: 0.24)).frame(width: 5.5, height: 5.5)
                    Circle().fill(Color(red: 0.25, green: 0.78, blue: 0.38)).frame(width: 5.5, height: 5.5)
                    Spacer()
                }
                .padding(.horizontal, 8)
                .padding(.top, 7)

                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(Color.white.opacity(0.07))
                        .frame(width: 40)
                    VStack(alignment: .leading, spacing: 5) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white.opacity(0.14))
                            .frame(height: 5)
                        HStack(spacing: 6) {
                            RoundedRectangle(cornerRadius: 4)
                                .fill(StudioStageColors.curveSelectedStroke.opacity(0.24))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 4)
                                        .stroke(StudioStageColors.curveSelectedStroke, lineWidth: 1.2)
                                )
                                .frame(width: 54, height: 22)
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.white.opacity(0.07))
                                .frame(height: 22)
                        }
                        RoundedRectangle(cornerRadius: 2)
                            .fill(Color.white.opacity(0.09))
                            .frame(width: 88, height: 5)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.bottom, 8)
            }
            .scaleEffect(1 + (maxZoom - 1) * motionAmount, anchor: .init(x: 0.4, y: 0.6))
            .offset(x: -12 * motionAmount, y: 4 * motionAmount)
        }
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }

    private func previewPill(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
            .monospacedDigit()
            .foregroundStyle(.white.opacity(0.92))
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(Color.black.opacity(0.66)))
    }
}

// MARK: - Camera Style Visual Preview Cards (Legacy Preserved)

struct CameraStylePreviewPicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var selection: ExportCameraStyle

    private let columns = [
        GridItem(.flexible(), spacing: 7),
        GridItem(.flexible(), spacing: 7)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("运镜曲线风格")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(StudioTheme.textPrimary)
                Spacer()
                StudioTagPill(
                    text: StudioAppearancePalette.cameraStyleSpec(for: selection).tag,
                    tone: StudioTheme.accent,
                    monospaced: true
                )
            }

            LazyVGrid(columns: columns, spacing: 7) {
                ForEach(ExportCameraStyle.allCases) { style in
                    CameraStylePreviewCard(
                        style: style,
                        isSelected: selection == style
                    ) {
                        withAnimation(StudioMotion.snappy(reduceMotion)) {
                            selection = style
                        }
                    }
                }
            }
        }
    }
}

private struct CameraStylePreviewCard: View {
    let style: ExportCameraStyle
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let spec = StudioAppearancePalette.cameraStyleSpec(for: style)

        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                ZStack(alignment: .topTrailing) {
                    CameraMotionCurvePreview(style: style, isSelected: isSelected)
                        .frame(height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.caption2)
                            .foregroundStyle(StudioStageColors.curveCanvasBg, StudioStageColors.curveSelectedStroke)
                            .padding(4)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        Image(systemName: spec.accentSymbol)
                            .font(.caption2)
                            .foregroundStyle(isSelected ? StudioTheme.accent : StudioTheme.textSecondary)
                        Text(spec.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(StudioTheme.textPrimary)
                            .lineLimit(1)
                    }

                    Text(spec.summary)
                        .font(.caption2)
                        .foregroundStyle(StudioTheme.textMuted)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                    .fill(isSelected ? StudioTheme.accent.opacity(0.11) : StudioTheme.controlWell)
            )
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                    .stroke(isSelected ? StudioTheme.accentHairline : StudioTheme.hairline, lineWidth: isSelected ? 1.4 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("\(spec.title) (\(spec.tag))：\(spec.summary)")
        .accessibilityLabel("运镜风格 \(spec.title) \(spec.tag)")
        .accessibilityHint(spec.summary)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

private struct CameraMotionCurvePreview: View {
    let style: ExportCameraStyle
    let isSelected: Bool

    var body: some View {
        Canvas { context, size in
            let bgRect = CGRect(origin: .zero, size: size)
            context.fill(
                Path(roundedRect: bgRect, cornerRadius: 6),
                with: .color(StudioStageColors.curveCanvasBg)
            )

            let midY = size.height * 0.5
            var baseline = Path()
            baseline.move(to: CGPoint(x: 6, y: size.height * 0.76))
            baseline.addLine(to: CGPoint(x: size.width - 6, y: size.height * 0.76))
            context.stroke(
                baseline,
                with: .color(StudioStageColors.curveBaseline),
                style: StrokeStyle(lineWidth: 1, dash: [3, 3])
            )

            let padX: CGFloat = 8
            let w = max(12, size.width - padX * 2)
            let lowY = size.height * 0.76
            let highY = size.height * 0.24
            let curve = curvePath(style: style, padX: padX, width: w, lowY: lowY, highY: highY, midY: midY)

            let strokeColor = isSelected ? StudioStageColors.curveSelectedStroke : StudioStageColors.curveIdleStroke
            context.stroke(
                curve,
                with: .color(strokeColor),
                style: StrokeStyle(lineWidth: 2.0, lineCap: .round, lineJoin: .round)
            )

            for pt in keyframeNodes(style: style, padX: padX, width: w, lowY: lowY, highY: highY, midY: midY) {
                let dotRect = CGRect(x: pt.x - 2.2, y: pt.y - 2.2, width: 4.4, height: 4.4)
                context.fill(Path(ellipseIn: dotRect), with: .color(.white))
            }
        }
    }

    private func curvePath(
        style: ExportCameraStyle,
        padX: CGFloat,
        width: CGFloat,
        lowY: CGFloat,
        highY: CGFloat,
        midY: CGFloat
    ) -> Path {
        var path = Path()
        let x0 = padX
        let x1 = padX + width

        switch style {
        case .cinematic, .steady:
            let p1 = CGPoint(x: x0 + width * (style == .steady ? 0.38 : 0.30), y: highY)
            let p2 = CGPoint(x: x0 + width * (style == .steady ? 0.62 : 0.68), y: highY)
            path.move(to: CGPoint(x: x0, y: lowY))
            path.addCurve(
                to: p1,
                control1: CGPoint(x: x0 + width * 0.14, y: lowY),
                control2: CGPoint(x: x0 + width * 0.16, y: highY)
            )
            path.addLine(to: p2)
            path.addCurve(
                to: CGPoint(x: x1, y: lowY),
                control1: CGPoint(x: x0 + width * 0.84, y: highY),
                control2: CGPoint(x: x0 + width * 0.86, y: lowY)
            )

        case .snappy:
            let peak = CGPoint(x: x0 + width * 0.16, y: highY - 3)
            let settle = CGPoint(x: x0 + width * 0.25, y: highY)
            let holdEnd = CGPoint(x: x0 + width * 0.78, y: highY)
            path.move(to: CGPoint(x: x0, y: lowY))
            path.addCurve(
                to: peak,
                control1: CGPoint(x: x0 + width * 0.04, y: lowY),
                control2: CGPoint(x: x0 + width * 0.09, y: highY - 5)
            )
            path.addQuadCurve(
                to: settle,
                control: CGPoint(x: x0 + width * 0.21, y: highY + 1)
            )
            path.addLine(to: holdEnd)
            path.addQuadCurve(
                to: CGPoint(x: x1, y: lowY),
                control: CGPoint(x: x0 + width * 0.90, y: highY)
            )

        case .arc:
            let peak1 = CGPoint(x: x0 + width * 0.22, y: highY)
            let dip = CGPoint(x: x0 + width * 0.50, y: midY + 4)
            let peak2 = CGPoint(x: x0 + width * 0.78, y: highY)
            path.move(to: CGPoint(x: x0, y: lowY))
            path.addCurve(
                to: peak1,
                control1: CGPoint(x: x0 + width * 0.10, y: lowY),
                control2: CGPoint(x: x0 + width * 0.12, y: highY)
            )
            path.addQuadCurve(
                to: dip,
                control: CGPoint(x: x0 + width * 0.36, y: highY)
            )
            path.addQuadCurve(
                to: peak2,
                control: CGPoint(x: x0 + width * 0.64, y: highY)
            )
            path.addCurve(
                to: CGPoint(x: x1, y: lowY),
                control1: CGPoint(x: x0 + width * 0.88, y: highY),
                control2: CGPoint(x: x0 + width * 0.90, y: lowY)
            )

        case .cut:
            let cutInX = x0 + width * 0.24
            let cutOutX = x0 + width * 0.76
            path.move(to: CGPoint(x: x0, y: lowY))
            path.addLine(to: CGPoint(x: cutInX, y: lowY))
            path.addLine(to: CGPoint(x: cutInX, y: highY))
            path.addLine(to: CGPoint(x: cutOutX, y: highY))
            path.addLine(to: CGPoint(x: cutOutX, y: lowY))
            path.addLine(to: CGPoint(x: x1, y: lowY))

        case .drift:
            let arrive = CGPoint(x: x0 + width * 0.26, y: highY + (lowY - highY) * 0.25)
            let peakEnd = CGPoint(x: x0 + width * 0.74, y: highY)
            path.move(to: CGPoint(x: x0, y: lowY))
            path.addCurve(
                to: arrive,
                control1: CGPoint(x: x0 + width * 0.10, y: lowY),
                control2: CGPoint(x: x0 + width * 0.14, y: arrive.y)
            )
            path.addLine(to: peakEnd)
            path.addCurve(
                to: CGPoint(x: x1, y: lowY),
                control1: CGPoint(x: x0 + width * 0.86, y: highY),
                control2: CGPoint(x: x0 + width * 0.90, y: lowY)
            )

        case .pulse:
            let establishY = midY + 2
            let beat1Start = CGPoint(x: x0 + width * 0.16, y: establishY)
            let beat1End = CGPoint(x: x0 + width * 0.30, y: establishY)
            let punchPeak = CGPoint(x: x0 + width * 0.42, y: highY)
            let holdEnd = CGPoint(x: x0 + width * 0.78, y: highY)
            path.move(to: CGPoint(x: x0, y: lowY))
            path.addQuadCurve(to: beat1Start, control: CGPoint(x: x0 + width * 0.05, y: establishY))
            path.addLine(to: beat1End)
            path.addQuadCurve(to: punchPeak, control: CGPoint(x: x0 + width * 0.34, y: highY))
            path.addLine(to: holdEnd)
            path.addQuadCurve(to: CGPoint(x: x1, y: lowY), control: CGPoint(x: x0 + width * 0.89, y: highY))
        }

        return path
    }

    private func keyframeNodes(
        style: ExportCameraStyle,
        padX: CGFloat,
        width: CGFloat,
        lowY: CGFloat,
        highY: CGFloat,
        midY: CGFloat
    ) -> [CGPoint] {
        switch style {
        case .cinematic, .steady:
            return [
                CGPoint(x: padX + width * (style == .steady ? 0.38 : 0.30), y: highY),
                CGPoint(x: padX + width * (style == .steady ? 0.62 : 0.68), y: highY)
            ]
        case .snappy:
            return [
                CGPoint(x: padX + width * 0.16, y: highY - 3),
                CGPoint(x: padX + width * 0.78, y: highY)
            ]
        case .arc:
            return [
                CGPoint(x: padX + width * 0.22, y: highY),
                CGPoint(x: padX + width * 0.50, y: midY + 4),
                CGPoint(x: padX + width * 0.78, y: highY)
            ]
        case .cut:
            return [
                CGPoint(x: padX + width * 0.24, y: highY),
                CGPoint(x: padX + width * 0.76, y: highY)
            ]
        case .drift:
            return [
                CGPoint(x: padX + width * 0.26, y: highY + (lowY - highY) * 0.25),
                CGPoint(x: padX + width * 0.74, y: highY)
            ]
        case .pulse:
            return [
                CGPoint(x: padX + width * 0.16, y: midY + 2),
                CGPoint(x: padX + width * 0.42, y: highY),
                CGPoint(x: padX + width * 0.78, y: highY)
            ]
        }
    }
}

// MARK: - Wallpaper & Background Visual Preview Cards (Legacy Preserved)

struct WallpaperPreviewPicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var selection: ExportWallpaperPreset
    @Binding var backgroundHex: String
    let cornerRadiusPx: Double

    private let columns = [
        GridItem(.adaptive(minimum: 84, maximum: 112), spacing: 7)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("背景与壁纸")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(StudioTheme.textPrimary)
                Spacer()
                Text(StudioAppearancePalette.wallpaperSpec(for: selection).title)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(StudioTheme.textSecondary)
            }

            LazyVGrid(columns: columns, spacing: 7) {
                ForEach(ExportWallpaperPreset.allCases) { preset in
                    WallpaperPreviewCard(
                        preset: preset,
                        solidHex: backgroundHex,
                        cornerRadiusPx: cornerRadiusPx,
                        isSelected: selection == preset
                    ) {
                        withAnimation(StudioMotion.snappy(reduceMotion)) {
                            selection = preset
                        }
                    }
                }
            }

            if selection == .none {
                SolidBackgroundSwatchBar(backgroundHex: $backgroundHex)
            }
        }
    }
}

private struct WallpaperPreviewCard: View {
    let preset: ExportWallpaperPreset
    let solidHex: String
    let cornerRadiusPx: Double
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        let spec = StudioAppearancePalette.wallpaperSpec(for: preset)
        let previewCorner = cornerRadiusPx <= 0 ? 0 : CGFloat(min(6.0, max(1.5, cornerRadiusPx * 0.25)))

        Button(action: action) {
            VStack(alignment: .leading, spacing: 4.5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(StudioAppearancePalette.backdropShapeStyle(wallpaper: preset, solidHex: solidHex))

                    RoundedRectangle(cornerRadius: previewCorner, style: .continuous)
                        .fill(StudioStageColors.mockWindowBg.opacity(0.94))
                        .overlay(
                            RoundedRectangle(cornerRadius: previewCorner, style: .continuous)
                                .stroke(Color.white.opacity(0.20), lineWidth: 0.8)
                        )
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .shadow(color: .black.opacity(0.42), radius: 3, y: 1.5)

                    if isSelected {
                        VStack {
                            HStack {
                                Spacer()
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(StudioStageColors.curveCanvasBg, StudioStageColors.curveSelectedStroke)
                                    .padding(3.5)
                            }
                            Spacer()
                        }
                    }
                }
                .frame(height: 40)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))

                Text(spec.title)
                    .font(.caption2.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? StudioTheme.textPrimary : StudioTheme.textSecondary)
                    .lineLimit(1)
            }
            .padding(5.5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                    .fill(isSelected ? StudioTheme.accent.opacity(0.11) : StudioTheme.controlWell)
            )
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                    .stroke(isSelected ? StudioTheme.accentHairline : StudioTheme.hairline, lineWidth: isSelected ? 1.4 : 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("\(spec.title) (\(preset.rawValue))：\(spec.subtitle)")
        .accessibilityLabel("壁纸 \(spec.title) \(preset.rawValue)")
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}

private struct SolidBackgroundSwatchBar: View {
    @Binding var backgroundHex: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("纯色背景填充")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(StudioTheme.textSecondary)
                Spacer()
                Text(backgroundHex.uppercased())
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(StudioTheme.textMuted)
            }

            HStack(spacing: 6) {
                ForEach(StudioAppearancePalette.backgroundSwatches) { swatch in
                    let isSelected = backgroundHex.caseInsensitiveCompare(swatch.hex) == .orderedSame
                    Button {
                        backgroundHex = swatch.hex
                    } label: {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(StudioAppearancePalette.color(fromHex: swatch.hex))
                                .frame(width: 12, height: 12)
                                .overlay(
                                    Circle()
                                        .stroke(StudioTheme.hairlineStrong, lineWidth: 0.8)
                                )
                            Text(swatch.label)
                                .font(.caption2.weight(isSelected ? .semibold : .regular))
                                .foregroundStyle(StudioTheme.textPrimary)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .frame(maxWidth: .infinity)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? StudioTheme.accent.opacity(0.12) : StudioTheme.controlWell)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .stroke(isSelected ? StudioTheme.accentHairline : StudioTheme.hairline, lineWidth: isSelected ? 1.3 : 1)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("\(swatch.label) \(swatch.hex)")
                    .accessibilityLabel("\(swatch.label) \(swatch.hex)")
                    .accessibilityAddTraits(isSelected ? [.isSelected] : [])
                }
            }
        }
        .padding(.top, 2)
    }
}

// MARK: - Shared Appearance & Camera Controls (Legacy Preserved)

struct StudioSliderRow: View {
    let title: String
    let valueLabel: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.callout)
                    .foregroundStyle(StudioTheme.textPrimary)
                Spacer()
                StudioTagPill(text: valueLabel, tone: StudioTheme.textSecondary, monospaced: true)
            }
            Slider(value: $value, in: range, step: step)
                .tint(StudioTheme.accent)
        }
    }
}

struct StudioAppearancePresetContent: View {
    @ObservedObject var viewModel: StudioViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            StudioCanvasPreviewStage(
                resolution: viewModel.resolutionPreset,
                cameraStyle: viewModel.cameraStyle,
                wallpaper: viewModel.wallpaper,
                backgroundHex: viewModel.backgroundHex,
                paddingRatio: viewModel.paddingRatio,
                cornerRadiusPx: viewModel.cornerRadiusPx,
                maxZoom: viewModel.maxZoom,
                motionBlurStrength: viewModel.motionBlurStrength,
                showClickEffects: viewModel.showClickEffects,
                clickEffectStyle: viewModel.clickEffectStyle
            )

            VStack(alignment: .leading, spacing: 10) {
                Picker("输出分辨率", selection: $viewModel.resolutionPreset) {
                    ForEach(ExportResolutionPreset.allCases) { preset in
                        Text(preset.label).tag(preset)
                    }
                }
                .pickerStyle(.menu)

                Toggle(isOn: $viewModel.fastExport) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text("优先 Apple 硬件编码")
                            .font(.callout.weight(.medium))
                            .foregroundStyle(StudioTheme.textPrimary)
                        Text("加快 MP4 导出；不可用时回退软件兼容编码")
                            .font(.caption2)
                            .foregroundStyle(StudioTheme.textMuted)
                    }
                }
                .toggleStyle(.switch)
            }

            StudioHairlineDivider()

            StudioSectionHeader(
                eyebrow: "CLICK FX",
                title: "点击光效预设",
                systemImage: "cursorarrow.click.2"
            )
            StudioClickEffectPicker(
                isEnabled: $viewModel.showClickEffects,
                selection: $viewModel.clickEffectStyle
            )

            StudioHairlineDivider()

            CameraStylePreviewPicker(selection: $viewModel.cameraStyle)

            StudioHairlineDivider()

            WallpaperPreviewPicker(
                selection: $viewModel.wallpaper,
                backgroundHex: $viewModel.backgroundHex,
                cornerRadiusPx: viewModel.cornerRadiusPx
            )

            StudioHairlineDivider()

            VStack(alignment: .leading, spacing: 10) {
                StudioSliderRow(
                    title: "最大推进倍率",
                    valueLabel: String(format: "%.2fx", viewModel.maxZoom),
                    value: $viewModel.maxZoom,
                    range: 1.4...3.0,
                    step: 0.1
                )

                StudioSliderRow(
                    title: "画布留边比例",
                    valueLabel: "\(Int((viewModel.paddingRatio * 100).rounded()))%",
                    value: $viewModel.paddingRatio,
                    range: 0.0...0.16,
                    step: 0.02
                )

                StudioSliderRow(
                    title: "窗口圆角半径",
                    valueLabel: "\(Int(viewModel.cornerRadiusPx.rounded())) px",
                    value: $viewModel.cornerRadiusPx,
                    range: 0.0...24.0,
                    step: 2.0
                )

                StudioSliderRow(
                    title: "运动模糊强度",
                    valueLabel: String(format: "%.2f", viewModel.motionBlurStrength),
                    value: $viewModel.motionBlurStrength,
                    range: 0.0...0.6,
                    step: 0.05
                )
            }
        }
    }
}

struct StudioSessionAppearancePopover: View {
    @ObservedObject var viewModel: StudioViewModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                StudioSectionHeader(
                    eyebrow: "MASTERING PRESET",
                    title: "运镜、画布与点击预设",
                    systemImage: "slider.horizontal.3"
                )
                Text("调整后点击底部「按当前预设重新渲染 MP4」即可应用。")
                    .font(.caption)
                    .foregroundStyle(StudioTheme.textSecondary)

                StudioAppearancePresetContent(viewModel: viewModel)
            }
            .padding(14)
        }
        .frame(width: 400, height: 560)
        .background(StudioTheme.slatePanel)
        .tint(StudioTheme.accent)
    }
}
