import SwiftUI

// MARK: - 3-Style Click Feedback Picker + Deterministic Keyframe Preview (Mockups 04 & 12)

struct StudioClickEffectPicker: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    @Binding var isEnabled: Bool
    @Binding var selection: StudioClickEffectStyle

    @MainActor
    private final class ReplayState: ObservableObject {
        @Published var anchor: Date? = nil
        @Published var token: Int = 0
    }

    @StateObject private var replay = ReplayState()

    private static let replayWallDuration: Double = 0.56

    var body: some View {
        let activePreset = DesignedClickPreset.from(style: selection)

        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .center) {
                Text("点击反馈")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(primaryTextColor)

                Spacer()

                Toggle("点击反馈", isOn: $isEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .accessibilityLabel("启用成片鼠标点击反馈")
            }

            VStack(spacing: 10) {
                ForEach(DesignedClickPreset.allCases) { preset in
                    ClickFeedbackPresetCard(
                        preset: preset,
                        isSelected: activePreset == preset,
                        isEffectEnabled: isEnabled,
                        replayAnchor: replay.anchor,
                        replayToken: replay.token,
                        replayWallDuration: Self.replayWallDuration
                    ) {
                        withAnimation(StudioSurfaceMotion.quick(reduceMotion)) {
                            selection = preset.resolvedStyle
                        }
                        triggerReplay()
                    }
                }
            }
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1.0 : 0.46)

            replayFooter
                .frame(maxWidth: .infinity, alignment: .center)
                .padding(.top, 2)
        }
        .onChange(of: selection) { _, _ in
            triggerReplay()
        }
        .onChange(of: isEnabled) { _, enabled in
            if enabled {
                triggerReplay()
            } else {
                replay.anchor = nil
            }
        }
        .task(id: replay.token) {
            guard isEnabled, !reduceMotion, replay.anchor != nil else {
                replay.anchor = nil
                return
            }
            let ms = Int((Self.replayWallDuration * 1000.0).rounded()) + 80
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled else { return }
            replay.anchor = nil
        }
    }

    @ViewBuilder
    private var replayFooter: some View {
        if reduceMotion {
            Label("已开启减少动态效果 · 展示 70 ms 峰值帧", systemImage: "eye")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(secondaryTextColor)
                .padding(.vertical, 4)
        } else {
            Button {
                triggerReplay()
            } label: {
                Label("重放预览", systemImage: "play")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(isEnabled ? primaryTextColor : secondaryTextColor)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 5)
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .disabled(!isEnabled)
            .opacity(isEnabled ? 1.0 : 0.45)
            .help("在同一按钮场景重放 00 → 70 → 140 → 240 ms 点击反馈")
            .accessibilityLabel("重放点击反馈预览")
        }
    }

    private func triggerReplay() {
        guard isEnabled, !reduceMotion else {
            replay.anchor = nil
            return
        }
        replay.anchor = Date()
        replay.token += 1
    }

    private var primaryTextColor: Color {
        colorScheme == .dark
            ? StudioSurfacePalette.darkTextPrimary
            : StudioSurfacePalette.lightTextPrimary
    }

    private var secondaryTextColor: Color {
        colorScheme == .dark
            ? StudioSurfacePalette.darkTextSecondary
            : StudioSurfacePalette.lightTextSecondary
    }
}

// MARK: - Click Feedback Style Picker + Replayable Deterministic Preview

private enum DesignedClickPreset: String, CaseIterable, Identifiable {
    case press
    case refract
    case focus
    case shutter
    case spark

    var id: String { rawValue }

    var title: String {
        switch self {
        case .press: return "轻触"
        case .refract: return "折光"
        case .focus: return "聚焦"
        case .shutter: return "快门角标"
        case .spark: return "微光星芒"
        }
    }

    var subtitle: String {
        switch self {
        case .press: return "轻微描边，清晰可见"
        case .refract: return "指尖微折光，真实细腻"
        case .focus: return "柔和聚焦，突出点击区域"
        case .shutter: return "四角框线收拢锁定目标"
        case .spark: return "斜向四芒微闪向外飞散"
        }
    }

    static func from(style: StudioClickEffectStyle) -> DesignedClickPreset {
        switch style.rawValue {
        case "press", "ring":
            return .press
        case "refract", "ripple":
            return .refract
        case "focus", "spotlight":
            return .focus
        case "shutter", "crosshair":
            return .shutter
        case "spark":
            return .spark
        default:
            return .press
        }
    }

    var resolvedStyle: StudioClickEffectStyle {
        switch self {
        case .press:
            return StudioClickEffectStyle(rawValue: "press") ?? .ring
        case .refract:
            return StudioClickEffectStyle(rawValue: "refract") ?? .ripple
        case .focus:
            return StudioClickEffectStyle(rawValue: "focus") ?? .spotlight
        case .shutter:
            return StudioClickEffectStyle(rawValue: "shutter") ?? .crosshair
        case .spark:
            return StudioClickEffectStyle(rawValue: "spark") ?? .ring
        }
    }
}

// MARK: - Preset Row Card

private struct ClickFeedbackPresetCard: View {
    @Environment(\.colorScheme) private var colorScheme

    let preset: DesignedClickPreset
    let isSelected: Bool
    let isEffectEnabled: Bool
    let replayAnchor: Date?
    let replayToken: Int
    let replayWallDuration: Double
    let action: () -> Void

    var body: some View {
        let highlighted = isSelected && isEffectEnabled

        Button(action: action) {
            HStack(spacing: 12) {
                ClickFeedbackMiniStage(
                    preset: preset,
                    isEffectEnabled: isEffectEnabled,
                    replayAnchor: replayAnchor,
                    replayToken: replayToken,
                    replayWallDuration: replayWallDuration
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(preset.title)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(titleColor)
                        .lineLimit(1)

                    Text(preset.subtitle)
                        .font(.system(size: 11.5, weight: .regular))
                        .foregroundStyle(subtitleColor)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }
            .padding(9)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(cardFill(highlighted: highlighted))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(
                        cardStroke(highlighted: highlighted),
                        lineWidth: highlighted ? 1.5 : 1.0
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("\(preset.title) (\(preset.rawValue))：\(preset.subtitle)")
        .accessibilityLabel("点击反馈样式：\(preset.title)")
        .accessibilityHint(preset.subtitle)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }

    private var titleColor: Color {
        colorScheme == .dark
            ? StudioSurfacePalette.darkTextPrimary
            : StudioSurfacePalette.lightTextPrimary
    }

    private var subtitleColor: Color {
        colorScheme == .dark
            ? StudioSurfacePalette.darkTextSecondary
            : StudioSurfacePalette.lightTextSecondary
    }

    private func cardFill(highlighted: Bool) -> Color {
        if colorScheme == .dark {
            return highlighted ? StudioSurfacePalette.darkCardSelected : StudioSurfacePalette.darkCard
        }
        return highlighted ? StudioSurfacePalette.lightCard : StudioSurfacePalette.lightCodeWell
    }

    private func cardStroke(highlighted: Bool) -> Color {
        if colorScheme == .dark {
            return highlighted ? StudioSurfacePalette.darkSelectedStroke : StudioSurfacePalette.darkHairline
        }
        return highlighted ? StudioSurfacePalette.systemBlue : StudioSurfacePalette.lightHairline
    }
}

// MARK: - Same-Scene Deterministic Keyframe Mini Stage (00 / 70 / 140 / 240 ms)

private struct ClickFeedbackMiniStage: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    let preset: DesignedClickPreset
    let isEffectEnabled: Bool
    let replayAnchor: Date?
    let replayToken: Int
    let replayWallDuration: Double

    // Peak visibility sample matching Mockup 12's 70ms keyframe
    private static let designDurationMs: Double = 240.0
    private static let staticPeakMs: Double = 72.0

    var body: some View {
        ZStack {
            if !isEffectEnabled {
                stageCanvas(atMs: 0.0)
            } else if reduceMotion {
                stageCanvas(atMs: Self.staticPeakMs)
            } else {
                TimelineView(.animation(minimumInterval: 1.0 / 60.0, paused: replayAnchor == nil)) { context in
                    let ms = sampleTimeMs(now: context.date)
                    stageCanvas(atMs: ms)
                }
            }
        }
        .frame(width: 104, height: 60)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(
                    colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.14),
                    lineWidth: 0.8
                )
        )
        .id(replayToken)
        .accessibilityHidden(true)
    }

    private func sampleTimeMs(now: Date) -> Double {
        guard let anchor = replayAnchor else {
            return Self.staticPeakMs
        }
        let elapsed = max(0, now.timeIntervalSince(anchor))
        if elapsed >= replayWallDuration {
            return Self.staticPeakMs
        }
        let normalized = elapsed / max(0.01, replayWallDuration)
        return normalized * Self.designDurationMs
    }

    private func stageCanvas(atMs ms: Double) -> some View {
        Canvas { context, size in
            // 1. Neutral dark charcoal stage + subtle technical grid (identical across all 3 cards)
            context.fill(
                Path(CGRect(origin: .zero, size: size)),
                with: .color(StudioSurfacePalette.darkStage)
            )

            let gridStep: CGFloat = 16
            var gridPath = Path()
            var gx: CGFloat = gridStep
            while gx < size.width {
                gridPath.move(to: CGPoint(x: gx, y: 0))
                gridPath.addLine(to: CGPoint(x: gx, y: size.height))
                gx += gridStep
            }
            var gy: CGFloat = gridStep
            while gy < size.height {
                gridPath.move(to: CGPoint(x: 0, y: gy))
                gridPath.addLine(to: CGPoint(x: size.width, y: gy))
                gy += gridStep
            }
            context.stroke(gridPath, with: .color(StudioSurfacePalette.darkStageGrid), lineWidth: 0.7)

            // 2. Identical target pill button ("好") in the center of the stage
            let buttonSize = CGSize(width: 50, height: 22)
            let buttonRect = CGRect(
                x: (size.width - buttonSize.width) * 0.5,
                y: (size.height - buttonSize.height) * 0.5 - 1,
                width: buttonSize.width,
                height: buttonSize.height
            )
            // Fixed click coordinate at the lower-right corner of the button (never shifts)
            let clickPoint = CGPoint(x: buttonRect.maxX - 7, y: buttonRect.maxY - 5)

            let pressEnvelope = envelope(ms: ms, peakMs: 70, endMs: 190)
            let buttonScale = 1.0 - 0.025 * pressEnvelope

            var btnCtx = context
            let btnCenter = CGPoint(x: buttonRect.midX, y: buttonRect.midY)
            btnCtx.translateBy(x: btnCenter.x, y: btnCenter.y)
            btnCtx.scaleBy(x: buttonScale, y: buttonScale)
            btnCtx.translateBy(x: -btnCenter.x, y: -btnCenter.y)

            let btnPath = Path(roundedRect: buttonRect, cornerRadius: 5.5)
            btnCtx.fill(
                btnPath,
                with: .color(Color(red: 0.875, green: 0.894, blue: 0.922)) // #DFE4EB
            )
            btnCtx.stroke(
                btnPath,
                with: .color(Color.white.opacity(0.35)),
                lineWidth: 0.7
            )

            let labelText = Text("好")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Color(red: 0.11, green: 0.13, blue: 0.17))
            btnCtx.draw(labelText, at: btnCenter, anchor: .center)

            // 3. Click feedback effect (never obscuring button text)
            if ms > 0 && ms < Self.designDurationMs {
                drawEffect(
                    preset: preset,
                    ms: ms,
                    clickPoint: clickPoint,
                    buttonCenter: btnCenter,
                    stageSize: size,
                    into: &context
                )

                // Re-draw crisp button label for .focus so peripheral dim never dulls button text
                if preset == .focus {
                    btnCtx.draw(labelText, at: btnCenter, anchor: .center)
                }
            }

            // 4. Pinned macOS pointer arrow at fixed clickPoint
            drawMacOSPointer(at: clickPoint, pressStrength: pressEnvelope, into: &context)
        }
    }

    private func drawEffect(
        preset: DesignedClickPreset,
        ms: Double,
        clickPoint: CGPoint,
        buttonCenter: CGPoint,
        stageSize: CGSize,
        into context: inout GraphicsContext
    ) {
        switch preset {
        case .press:
            // 轻触: fine neutral edge ring, peaking ~70ms, cleanly receding by 240ms
            let p = clamp01(ms / 240.0)
            let alpha = envelope(ms: ms, peakMs: 70, endMs: 240)
            let radius = 4.0 + 6.5 * easeOutCubic(p)
            let rect = circleRect(center: clickPoint, radius: radius)

            context.stroke(
                Path(ellipseIn: rect),
                with: .color(Color.black.opacity(0.26 * alpha)),
                lineWidth: 2.0
            )
            context.stroke(
                Path(ellipseIn: rect),
                with: .color(Color.white.opacity(0.86 * alpha)),
                lineWidth: 1.0
            )

        case .refract:
            // 折光: crisp local glass refraction ring + subtle pearl highlight
            let p = clamp01(ms / 220.0)
            let alpha = envelope(ms: ms, peakMs: 70, endMs: 220)
            let radius = 4.5 + 8.5 * easeOutCubic(p)
            let rect = circleRect(center: clickPoint, radius: radius)

            let innerSheen = Gradient(colors: [
                Color.white.opacity(0.24 * alpha),
                Color(red: 0.90, green: 0.94, blue: 0.99).opacity(0.08 * alpha),
                Color.clear
            ])
            context.fill(
                Path(ellipseIn: rect),
                with: .radialGradient(
                    innerSheen,
                    center: clickPoint,
                    startRadius: 0,
                    endRadius: radius
                )
            )
            context.stroke(
                Path(ellipseIn: rect),
                with: .color(Color.white.opacity(0.72 * alpha)),
                lineWidth: 1.15
            )

            // Crisp top-left optical specular arc
            var arc = Path()
            arc.addArc(
                center: clickPoint,
                radius: max(1, radius - 0.8),
                startAngle: .degrees(200),
                endAngle: .degrees(305),
                clockwise: false
            )
            context.stroke(
                arc,
                with: .color(Color.white.opacity(0.95 * alpha)),
                style: StrokeStyle(lineWidth: 1.4, lineCap: .round)
            )

        case .focus:
            // 聚焦: soft radial dim around periphery + gentle spotlight halo around the button
            let alpha = envelope(ms: ms, peakMs: 75, endMs: 240)
            let fullRect = CGRect(origin: .zero, size: stageSize)
            let haloCenter = CGPoint(
                x: buttonCenter.x * 0.4 + clickPoint.x * 0.6,
                y: buttonCenter.y * 0.5 + clickPoint.y * 0.5
            )

            // Peripheral soft dim (vignette outside spotlight)
            let vignette = Gradient(stops: [
                .init(color: Color.clear, location: 0.0),
                .init(color: Color.black.opacity(0.06 * alpha), location: 0.36),
                .init(color: Color.black.opacity(0.42 * alpha), location: 0.85),
                .init(color: Color.black.opacity(0.50 * alpha), location: 1.0)
            ])
            context.fill(
                Path(fullRect),
                with: .radialGradient(
                    vignette,
                    center: haloCenter,
                    startRadius: 8,
                    endRadius: 56
                )
            )

            // Soft neutral warm-white highlight glow behind pointer & button
            let glow = Gradient(colors: [
                Color.white.opacity(0.22 * alpha),
                Color.white.opacity(0.06 * alpha),
                Color.clear
            ])
            let glowRect = circleRect(center: haloCenter, radius: 34)
            context.fill(
                Path(ellipseIn: glowRect),
                with: .radialGradient(
                    glow,
                    center: haloCenter,
                    startRadius: 2,
                    endRadius: 34
                )
            )

        case .shutter:
            // 快门角标: 4 converging L-shaped corner brackets locking onto target
            let p = clamp01(ms / 240.0)
            let alpha = envelope(ms: ms, peakMs: 70, endMs: 240)
            let extent: CGFloat
            if p < 0.30 {
                extent = 13.5 - 6.0 * easeOutCubic(p / 0.30)
            } else {
                extent = 7.5 + 3.0 * ((p - 0.30) / 0.70)
            }
            let arm = max(3.2, extent * 0.48)
            var brackets = Path()
            brackets.move(to: CGPoint(x: clickPoint.x - extent, y: clickPoint.y - extent + arm))
            brackets.addLine(to: CGPoint(x: clickPoint.x - extent, y: clickPoint.y - extent))
            brackets.addLine(to: CGPoint(x: clickPoint.x - extent + arm, y: clickPoint.y - extent))

            brackets.move(to: CGPoint(x: clickPoint.x + extent - arm, y: clickPoint.y - extent))
            brackets.addLine(to: CGPoint(x: clickPoint.x + extent, y: clickPoint.y - extent))
            brackets.addLine(to: CGPoint(x: clickPoint.x + extent, y: clickPoint.y - extent + arm))

            brackets.move(to: CGPoint(x: clickPoint.x - extent, y: clickPoint.y + extent - arm))
            brackets.addLine(to: CGPoint(x: clickPoint.x - extent, y: clickPoint.y + extent))
            brackets.addLine(to: CGPoint(x: clickPoint.x - extent + arm, y: clickPoint.y + extent))

            brackets.move(to: CGPoint(x: clickPoint.x + extent - arm, y: clickPoint.y + extent))
            brackets.addLine(to: CGPoint(x: clickPoint.x + extent, y: clickPoint.y + extent))
            brackets.addLine(to: CGPoint(x: clickPoint.x + extent, y: clickPoint.y + extent - arm))

            context.stroke(
                brackets,
                with: .color(Color.black.opacity(0.28 * alpha)),
                style: StrokeStyle(lineWidth: 2.3, lineCap: .square, lineJoin: .miter)
            )
            context.stroke(
                brackets,
                with: .color(Color(red: 0.93, green: 0.96, blue: 1.0).opacity(0.92 * alpha)),
                style: StrokeStyle(lineWidth: 1.25, lineCap: .square, lineJoin: .miter)
            )

        case .spark:
            // 微光星芒: brief diamond pinpoint flash + 4 diagonal sparks shooting outward
            let p = clamp01(ms / 240.0)
            let alpha = envelope(ms: ms, peakMs: 65, endMs: 240)
            let innerR = 2.0 + 9.5 * p
            let outerR = 5.5 + 11.5 * easeOutCubic(p)
            if outerR > innerR {
                let diag: CGFloat = 0.70710678
                var rays = Path()
                for (sx, sy) in [(-1.0, -1.0), (1.0, -1.0), (-1.0, 1.0), (1.0, 1.0)] {
                    rays.move(to: CGPoint(
                        x: clickPoint.x + sx * diag * innerR,
                        y: clickPoint.y + sy * diag * innerR
                    ))
                    rays.addLine(to: CGPoint(
                        x: clickPoint.x + sx * diag * outerR,
                        y: clickPoint.y + sy * diag * outerR
                    ))
                }
                context.stroke(
                    rays,
                    with: .color(Color.black.opacity(0.24 * alpha)),
                    style: StrokeStyle(lineWidth: 2.4, lineCap: .round)
                )
                context.stroke(
                    rays,
                    with: .color(Color(red: 1.0, green: 0.955, blue: 0.84).opacity(0.95 * alpha)),
                    style: StrokeStyle(lineWidth: 1.35, lineCap: .round)
                )
            }
            if ms < 110 {
                let flashAlpha = envelope(ms: ms, peakMs: 36, endMs: 110)
                let r = CGFloat(3.8 * (1.0 - 0.35 * clamp01(ms / 110.0)))
                var diamond = Path()
                diamond.move(to: CGPoint(x: clickPoint.x, y: clickPoint.y - r))
                diamond.addLine(to: CGPoint(x: clickPoint.x + r, y: clickPoint.y))
                diamond.addLine(to: CGPoint(x: clickPoint.x, y: clickPoint.y + r))
                diamond.addLine(to: CGPoint(x: clickPoint.x - r, y: clickPoint.y))
                diamond.closeSubpath()
                context.fill(
                    diamond,
                    with: .color(Color(red: 1.0, green: 0.96, blue: 0.85).opacity(0.90 * flashAlpha))
                )
            }
        }
    }

    private func drawMacOSPointer(at tip: CGPoint, pressStrength: Double, into context: inout GraphicsContext) {
        let scale = 1.0 - 0.06 * pressStrength
        var ctx = context
        ctx.translateBy(x: tip.x, y: tip.y)
        ctx.scaleBy(x: scale, y: scale)

        var arrow = Path()
        arrow.move(to: .zero)
        arrow.addLine(to: CGPoint(x: 0, y: 11.5))
        arrow.addLine(to: CGPoint(x: 2.9, y: 8.7))
        arrow.addLine(to: CGPoint(x: 5.2, y: 12.8))
        arrow.addLine(to: CGPoint(x: 6.9, y: 11.9))
        arrow.addLine(to: CGPoint(x: 4.5, y: 7.8))
        arrow.addLine(to: CGPoint(x: 8.3, y: 7.4))
        arrow.closeSubpath()

        ctx.fill(arrow, with: .color(Color(red: 0.09, green: 0.10, blue: 0.12)))
        ctx.stroke(
            arrow,
            with: .color(.white),
            style: StrokeStyle(lineWidth: 1.1, lineJoin: .round)
        )
    }

    private func circleRect(center: CGPoint, radius: CGFloat) -> CGRect {
        CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
    }

    private func clamp01(_ x: Double) -> Double {
        max(0.0, min(1.0, x))
    }

    private func easeOutCubic(_ x: Double) -> Double {
        1.0 - pow(1.0 - clamp01(x), 3.0)
    }

    /// Smooth fade-in to peakMs and gentle fade-out to endMs (00 -> 70 -> 140 -> 240 ms)
    private func envelope(ms: Double, peakMs: Double, endMs: Double) -> Double {
        if ms <= 0 || ms >= endMs { return 0 }
        if ms <= peakMs {
            return sin((ms / max(1.0, peakMs)) * (.pi * 0.5))
        }
        let decay = (ms - peakMs) / max(1.0, endMs - peakMs)
        return pow(1.0 - clamp01(decay), 1.35)
    }
}
