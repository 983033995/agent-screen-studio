import SwiftUI

// MARK: - Dynamic Surface & Design Adapter (Backed by StudioDesign & StudioSurfacePalette)

struct StudioAdaptivePalette: Sendable {
    let isDark: Bool

    init(isDark: Bool) {
        self.isDark = isDark
    }

    init(colorScheme: ColorScheme) {
        self.isDark = (colorScheme == .dark)
    }

    // Window & Shell Surfaces
    var windowBackground: Color {
        isDark ? StudioDesign.darkWindowBg : StudioDesign.lightWindowBg
    }

    var settingsCanvas: Color {
        isDark ? StudioDesign.darkWindowBg : StudioSurfacePalette.lightCanvas
    }

    var settingsHeaderBar: Color {
        isDark ? StudioDesign.darkPanelBg : StudioSurfacePalette.lightHeaderBar
    }

    var settingsSidebar: Color {
        isDark ? StudioDesign.darkPanelBg : StudioSurfacePalette.lightSidebar
    }

    var panelCard: Color {
        isDark ? StudioDesign.darkPanelBg : StudioDesign.lightCardBg
    }

    var surfaceCard: Color {
        isDark ? StudioSurfacePalette.darkCard : StudioSurfacePalette.lightCard
    }

    var elevatedWell: Color {
        isDark ? StudioDesign.darkElevatedBg : StudioDesign.lightWellBg
    }

    var codeWell: Color {
        isDark ? StudioDesign.darkTrackRecess : StudioSurfacePalette.lightCodeWell
    }

    var segmentTrack: Color {
        isDark ? StudioDesign.darkSegmentTrack : StudioSurfacePalette.lightSegmentTrack
    }

    var segmentThumb: Color {
        isDark ? StudioSurfacePalette.darkCardSelected : StudioSurfacePalette.lightCard
    }

    var selectionFill: Color {
        isDark ? StudioDesign.darkElevatedBg : StudioDesign.lightSelectionFill
    }

    var selectionBorder: Color {
        isDark ? Color.white.opacity(0.16) : Color.clear
    }

    var sidebarSelectionFill: Color {
        isDark ? StudioDesign.actionBlue.opacity(0.22) : StudioSurfacePalette.sidebarSelectionFill
    }

    var sidebarSelectionInk: Color {
        isDark ? StudioSurfacePalette.darkTextPrimary : StudioSurfacePalette.sidebarSelectionInk
    }

    // Hairlines & Strokes
    var hairline: Color {
        isDark ? StudioDesign.darkHairline : Color.black.opacity(0.06)
    }

    var cardStroke: Color {
        hairline
    }

    var surfaceHairline: Color {
        isDark ? StudioSurfacePalette.darkHairline : StudioSurfacePalette.lightHairline
    }

    var surfaceBorder: Color {
        isDark ? StudioDesign.darkHairlineStrong : StudioSurfacePalette.lightBorder
    }

    var pillDivider: Color {
        isDark ? StudioDesign.darkHairlineStrong : Color.black.opacity(0.08)
    }

    var pillRecordingDivider: Color {
        isDark ? StudioDesign.darkHairlineStrong : Color.black.opacity(0.10)
    }

    // Typography
    var textPrimary: Color {
        isDark ? StudioDesign.darkTextPrimary : StudioDesign.lightTextPrimary
    }

    var textSecondary: Color {
        isDark ? StudioDesign.darkTextSecondary : StudioDesign.lightTextSecondary
    }

    var textMuted: Color {
        isDark ? StudioDesign.darkTextMuted : StudioDesign.lightTextMuted
    }

    var surfaceTextPrimary: Color {
        isDark ? StudioSurfacePalette.darkTextPrimary : StudioSurfacePalette.lightTextPrimary
    }

    var surfaceTextSecondary: Color {
        isDark ? StudioSurfacePalette.darkTextSecondary : StudioSurfacePalette.lightTextSecondary
    }

    var surfaceTextMuted: Color {
        isDark ? StudioDesign.darkTextMuted : StudioSurfacePalette.lightTextMuted
    }

    // Semantic Accents & Status Badges
    var actionLink: Color {
        isDark ? Color(red: 0.36, green: 0.65, blue: 1.0) : StudioSurfacePalette.systemBlue
    }

    var actionLinkPressed: Color {
        isDark ? Color(red: 0.27, green: 0.56, blue: 0.96) : StudioSurfacePalette.systemBluePressed
    }

    var designBlueInk: Color {
        isDark ? Color(red: 0.36, green: 0.65, blue: 1.0) : StudioDesign.actionBlue
    }

    var systemBlueAccent: Color {
        StudioSurfacePalette.systemBlue
    }

    var readyInk: Color {
        isDark ? StudioTheme.readyGreen : StudioSurfacePalette.readyGreenInk
    }

    var readyFill: Color {
        isDark ? StudioDesign.readyGreen.opacity(0.18) : StudioSurfacePalette.readyGreenFill
    }

    var warnInk: Color {
        isDark ? StudioTheme.warningAmber : StudioSurfacePalette.warnAmberInk
    }

    var warnFill: Color {
        isDark ? StudioDesign.warningAmber.opacity(0.18) : StudioSurfacePalette.warnAmberFill
    }

    var warnBannerFill: Color {
        isDark ? StudioDesign.warningAmber.opacity(0.14) : StudioSurfacePalette.warnBannerFill
    }

    var warnBannerBorder: Color {
        isDark ? StudioDesign.warningAmber.opacity(0.36) : StudioSurfacePalette.warnBannerBorder
    }

    var recordingPillBg: Color {
        isDark ? StudioDesign.recordingRed.opacity(0.18) : StudioDesign.recordingPillBg
    }

    var stageGridBg: Color {
        isDark ? StudioDesign.darkWindowBg : StudioDesign.lightGridBg
    }

    var stageGridLine: Color {
        isDark ? StudioSurfacePalette.darkStageGrid : Color.white.opacity(0.32)
    }

    var stageBorder: Color {
        isDark ? StudioDesign.darkHairlineStrong : Color.black.opacity(0.08)
    }

    var cardShadow: Color {
        isDark ? Color.black.opacity(0.36) : Color.black.opacity(0.06)
    }

    var disabledFill: Color {
        isDark ? StudioDesign.darkElevatedBg : StudioSurfacePalette.disabledFill
    }

    var disabledInk: Color {
        isDark ? StudioDesign.darkTextMuted : StudioSurfacePalette.disabledInk
    }
}

// MARK: - Adaptive Surface Button Style

struct StudioAdaptiveSurfaceButtonStyle: ButtonStyle {
    enum Tone {
        case secondary
        case primaryBlue
        case recordRed
        case link
        case mutedLink
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.isEnabled) private var isEnabled

    let tone: Tone
    var height: CGFloat? = nil
    var horizontalPadding: CGFloat = 14
    var cornerRadius: CGFloat = 9

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        let palette = StudioAdaptivePalette(colorScheme: colorScheme)

        switch tone {
        case .link, .mutedLink:
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(linkForeground(pressed: pressed, palette: palette))
                .opacity(isEnabled ? 1.0 : 0.45)
                .contentShape(Rectangle())

        case .secondary, .primaryBlue, .recordRed:
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(solidForeground(palette: palette))
                .padding(.horizontal, horizontalPadding)
                .frame(height: height ?? 32)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(solidBackground(pressed: pressed, palette: palette))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(solidBorder(palette: palette), lineWidth: 1)
                )
                .scaleEffect((!reduceMotion && pressed) ? 0.985 : 1.0)
                .animation(StudioSurfaceMotion.quick(reduceMotion), value: pressed)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }

    private func linkForeground(pressed: Bool, palette: StudioAdaptivePalette) -> Color {
        switch tone {
        case .link:
            return pressed ? palette.actionLinkPressed : palette.actionLink
        case .mutedLink:
            return pressed ? palette.surfaceTextPrimary : palette.surfaceTextSecondary
        default:
            return palette.surfaceTextPrimary
        }
    }

    private func solidForeground(palette: StudioAdaptivePalette) -> Color {
        switch tone {
        case .secondary:
            return isEnabled ? palette.surfaceTextPrimary : palette.disabledInk
        case .primaryBlue, .recordRed:
            return isEnabled ? .white : palette.disabledInk
        case .link, .mutedLink:
            return palette.surfaceTextPrimary
        }
    }

    private func solidBackground(pressed: Bool, palette: StudioAdaptivePalette) -> Color {
        switch tone {
        case .secondary:
            if !isEnabled { return palette.codeWell }
            if palette.isDark {
                return pressed ? StudioDesign.darkZoomBlockBg : StudioDesign.darkElevatedBg
            }
            return pressed ? StudioSurfacePalette.lightCodeWell : StudioSurfacePalette.lightCard
        case .primaryBlue:
            if !isEnabled { return palette.disabledFill }
            return pressed ? StudioSurfacePalette.systemBluePressed : StudioSurfacePalette.systemBlue
        case .recordRed:
            if !isEnabled { return palette.disabledFill }
            return pressed ? StudioSurfacePalette.recordRedPressed : StudioSurfacePalette.recordRed
        case .link, .mutedLink:
            return .clear
        }
    }

    private func solidBorder(palette: StudioAdaptivePalette) -> Color {
        switch tone {
        case .secondary:
            return palette.surfaceBorder
        case .primaryBlue, .recordRed, .link, .mutedLink:
            return .clear
        }
    }
}
