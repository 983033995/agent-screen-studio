import AppKit
import SwiftUI

// MARK: - Dynamic sRGB Appearance Helper (macOS Real-Time Light / Dark)

struct StudioColorRGBA: Sendable, Equatable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    init(_ red: Double, _ green: Double, _ blue: Double, _ alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    var swiftUIColor: Color {
        Color(.sRGB, red: red, green: green, blue: blue, opacity: alpha)
    }

    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
}

extension Color {
    static func studioDynamic(light: StudioColorRGBA, dark: StudioColorRGBA) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return (isDark ? dark : light).nsColor
        })
    }
}

// MARK: - Preserved Stage & Media Content Colors (Independent of UI Theme)

enum StudioStageColors {
    static let videoCanvas = Color.black
    static let mockWindowBg = Color(red: 0.067, green: 0.078, blue: 0.102)
    static let mockWindowStroke = Color.white.opacity(0.16)
    static let curveCanvasBg = Color(red: 0.043, green: 0.051, blue: 0.067)
    static let curveBaseline = Color.white.opacity(0.10)
    static let curveSelectedStroke = Color(red: 0.306, green: 0.961, blue: 0.847)
    static let curveIdleStroke = Color(red: 0.604, green: 0.651, blue: 0.725)
    static let mediaOverlayPillBg = Color.black.opacity(0.68)
    static let mediaOverlayText = Color.white.opacity(0.94)
}

// MARK: - Legacy Studio Tokens (Now Dynamic for Real-Time macOS Appearance)

enum StudioTheme {
    // Tonal surfaces
    static let obsidianCanvas = Color.studioDynamic(
        light: StudioColorRGBA(0.918, 0.933, 0.957),
        dark: StudioColorRGBA(0.043, 0.051, 0.067)
    )
    static let graphiteDeck = Color.studioDynamic(
        light: StudioColorRGBA(0.949, 0.961, 0.976),
        dark: StudioColorRGBA(0.067, 0.078, 0.102)
    )
    static let slatePanel = Color.studioDynamic(
        light: StudioColorRGBA(1.0, 1.0, 1.0),
        dark: StudioColorRGBA(0.086, 0.102, 0.133)
    )
    static let controlWell = Color.studioDynamic(
        light: StudioColorRGBA(0.929, 0.945, 0.969),
        dark: StudioColorRGBA(0.114, 0.133, 0.173)
    )
    static let controlHover = Color.studioDynamic(
        light: StudioColorRGBA(0.886, 0.910, 0.941),
        dark: StudioColorRGBA(0.141, 0.165, 0.212)
    )

    // Studio accent & semantic status colors
    static let accent = Color.studioDynamic(
        light: StudioColorRGBA(0.043, 0.502, 0.439),
        dark: StudioColorRGBA(0.220, 0.910, 0.776)
    )
    static let accentBright = Color.studioDynamic(
        light: StudioColorRGBA(0.055, 0.604, 0.525),
        dark: StudioColorRGBA(0.306, 0.961, 0.847)
    )
    static let recordingRed = Color.studioDynamic(
        light: StudioColorRGBA(0.851, 0.188, 0.145),
        dark: StudioColorRGBA(0.941, 0.267, 0.220)
    )
    static let readyGreen = Color.studioDynamic(
        light: StudioColorRGBA(0.106, 0.545, 0.298),
        dark: StudioColorRGBA(0.180, 0.800, 0.443)
    )
    static let warningAmber = Color.studioDynamic(
        light: StudioColorRGBA(0.678, 0.369, 0.098),
        dark: StudioColorRGBA(0.961, 0.620, 0.043)
    )
    static let dangerCoral = Color.studioDynamic(
        light: StudioColorRGBA(0.784, 0.169, 0.169),
        dark: StudioColorRGBA(0.973, 0.443, 0.443)
    )

    // Text hierarchy
    static let textPrimary = Color.studioDynamic(
        light: StudioColorRGBA(0.078, 0.094, 0.122),
        dark: StudioColorRGBA(0.945, 0.961, 0.980)
    )
    static let textSecondary = Color.studioDynamic(
        light: StudioColorRGBA(0.294, 0.333, 0.396),
        dark: StudioColorRGBA(0.604, 0.651, 0.725)
    )
    static let textMuted = Color.studioDynamic(
        light: StudioColorRGBA(0.392, 0.439, 0.510),
        dark: StudioColorRGBA(0.541, 0.588, 0.659)
    )

    // Hairlines & strokes
    static let hairline = Color.studioDynamic(
        light: StudioColorRGBA(0.0, 0.0, 0.0, 0.08),
        dark: StudioColorRGBA(1.0, 1.0, 1.0, 0.08)
    )
    static let hairlineStrong = Color.studioDynamic(
        light: StudioColorRGBA(0.0, 0.0, 0.0, 0.15),
        dark: StudioColorRGBA(1.0, 1.0, 1.0, 0.15)
    )
    static let accentHairline = Color.studioDynamic(
        light: StudioColorRGBA(0.043, 0.502, 0.439, 0.45),
        dark: StudioColorRGBA(0.220, 0.910, 0.776, 0.55)
    )

    // Radii & metrics
    static let railWidth: CGFloat = 196
    static let inspectorWidth: CGFloat = 348
    static let transportHeight: CGFloat = 58
    static let panelRadius: CGFloat = 10
    static let controlRadius: CGFloat = 7
}

// MARK: - Dual-Mode Screen Studio Design Tokens (Dynamic + Explicit Light/Dark Reference)

enum StudioDesign {
    // Explicit Light Mode Tokens
    static let lightWindowBg = Color(red: 0.949, green: 0.957, blue: 0.973)      // #F2F4F8
    static let lightCardBg = Color.white                                          // #FFFFFF
    static let lightCardBorder = Color.black.opacity(0.065)
    static let lightSegmentTrack = Color(red: 0.902, green: 0.918, blue: 0.941)  // #E6EAF0
    static let lightSelectionFill = Color(red: 0.898, green: 0.941, blue: 1.0)   // #E5F0FF
    static let lightGridBg = Color(red: 0.863, green: 0.898, blue: 0.941)        // #DCE5F0
    static let lightWellBg = Color(red: 0.961, green: 0.969, blue: 0.980)        // #F5F7FA
    static let lightTrackRecess = Color(red: 0.910, green: 0.925, blue: 0.949)   // #E8ECF2
    static let lightZoomBlockBg = Color(red: 0.863, green: 0.902, blue: 0.965)   // #DCE6F6
    static let lightTextPrimary = Color(red: 0.078, green: 0.094, blue: 0.122)   // #14181F
    static let lightTextSecondary = Color(red: 0.357, green: 0.392, blue: 0.447) // #5B6472
    static let lightTextMuted = Color(red: 0.392, green: 0.435, blue: 0.502)     // #646F80
    static let lightRecordingPillBg = Color(red: 0.988, green: 0.922, blue: 0.914)

    // Explicit Dark Mode Tokens (Neutral Charcoal)
    static let darkWindowBg = Color(red: 0.082, green: 0.090, blue: 0.102)       // #15171A
    static let darkPanelBg = Color(red: 0.114, green: 0.125, blue: 0.141)        // #1D2024
    static let darkElevatedBg = Color(red: 0.145, green: 0.161, blue: 0.184)     // #25292F
    static let darkTrackRecess = Color(red: 0.098, green: 0.110, blue: 0.125)    // #191C20
    static let darkZoomBlockBg = Color(red: 0.157, green: 0.173, blue: 0.200)    // #282C33
    static let darkSegmentTrack = Color(red: 0.149, green: 0.165, blue: 0.188)   // #262A30
    static let darkSegmentThumb = Color(red: 0.918, green: 0.925, blue: 0.937)   // #EAECEF
    static let darkGridBg = Color(red: 0.110, green: 0.122, blue: 0.141)         // #1C1F24
    static let darkHairline = Color.white.opacity(0.08)
    static let darkHairlineStrong = Color.white.opacity(0.15)
    static let darkTextPrimary = Color(red: 0.949, green: 0.957, blue: 0.969)    // #F2F4F7
    static let darkTextSecondary = Color(red: 0.608, green: 0.639, blue: 0.682)  // #9BA3AE
    static let darkTextMuted = Color(red: 0.541, green: 0.580, blue: 0.639)      // #8A94A3

    // Adaptive Dynamic Surfaces & Controls
    static let windowBg = Color.studioDynamic(
        light: StudioColorRGBA(0.949, 0.957, 0.973),
        dark: StudioColorRGBA(0.082, 0.090, 0.102)
    )
    static let panelBg = Color.studioDynamic(
        light: StudioColorRGBA(1.0, 1.0, 1.0),
        dark: StudioColorRGBA(0.114, 0.125, 0.141)
    )
    static let elevatedBg = Color.studioDynamic(
        light: StudioColorRGBA(0.961, 0.969, 0.980),
        dark: StudioColorRGBA(0.145, 0.161, 0.184)
    )
    static let trackRecess = Color.studioDynamic(
        light: StudioColorRGBA(0.910, 0.925, 0.949),
        dark: StudioColorRGBA(0.098, 0.110, 0.125)
    )
    static let zoomBlockBg = Color.studioDynamic(
        light: StudioColorRGBA(0.863, 0.902, 0.965),
        dark: StudioColorRGBA(0.157, 0.173, 0.200)
    )
    static let segmentTrack = Color.studioDynamic(
        light: StudioColorRGBA(0.902, 0.918, 0.941),
        dark: StudioColorRGBA(0.149, 0.165, 0.188)
    )
    static let segmentThumb = Color.studioDynamic(
        light: StudioColorRGBA(1.0, 1.0, 1.0),
        dark: StudioColorRGBA(0.918, 0.925, 0.937)
    )
    static let selectionFill = Color.studioDynamic(
        light: StudioColorRGBA(0.898, 0.941, 1.0),
        dark: StudioColorRGBA(0.145, 0.161, 0.184)
    )
    static let selectionBorder = Color.studioDynamic(
        light: StudioColorRGBA(0.043, 0.400, 1.0, 0.38),
        dark: StudioColorRGBA(1.0, 1.0, 1.0, 0.20)
    )
    static let gridBg = Color.studioDynamic(
        light: StudioColorRGBA(0.863, 0.898, 0.941),
        dark: StudioColorRGBA(0.110, 0.122, 0.141)
    )
    static let wellBg = Color.studioDynamic(
        light: StudioColorRGBA(0.961, 0.969, 0.980),
        dark: StudioColorRGBA(0.145, 0.161, 0.184)
    )
    static let inputBg = Color.studioDynamic(
        light: StudioColorRGBA(1.0, 1.0, 1.0),
        dark: StudioColorRGBA(0.145, 0.161, 0.184)
    )
    static let cardBorder = Color.studioDynamic(
        light: StudioColorRGBA(0.0, 0.0, 0.0, 0.065),
        dark: StudioColorRGBA(1.0, 1.0, 1.0, 0.08)
    )
    static let hairline = Color.studioDynamic(
        light: StudioColorRGBA(0.0, 0.0, 0.0, 0.08),
        dark: StudioColorRGBA(1.0, 1.0, 1.0, 0.08)
    )
    static let hairlineStrong = Color.studioDynamic(
        light: StudioColorRGBA(0.0, 0.0, 0.0, 0.14),
        dark: StudioColorRGBA(1.0, 1.0, 1.0, 0.15)
    )
    static let modalBackdrop = Color.studioDynamic(
        light: StudioColorRGBA(0.0, 0.0, 0.0, 0.28),
        dark: StudioColorRGBA(0.0, 0.0, 0.0, 0.48)
    )
    static let shadowColor = Color.studioDynamic(
        light: StudioColorRGBA(0.0, 0.0, 0.0, 0.08),
        dark: StudioColorRGBA(0.0, 0.0, 0.0, 0.42)
    )

    // Adaptive Typography
    static let textPrimary = Color.studioDynamic(
        light: StudioColorRGBA(0.078, 0.094, 0.122),
        dark: StudioColorRGBA(0.949, 0.957, 0.969)
    )
    static let textSecondary = Color.studioDynamic(
        light: StudioColorRGBA(0.357, 0.392, 0.447),
        dark: StudioColorRGBA(0.608, 0.639, 0.682)
    )
    static let textMuted = Color.studioDynamic(
        light: StudioColorRGBA(0.392, 0.435, 0.502),
        dark: StudioColorRGBA(0.541, 0.580, 0.639)
    )

    // Adaptive Semantic Accents
    static let recordingPillBg = Color.studioDynamic(
        light: StudioColorRGBA(0.988, 0.922, 0.914),
        dark: StudioColorRGBA(0.941, 0.267, 0.220, 0.18)
    )
    static let recordingRed = Color.studioDynamic(
        light: StudioColorRGBA(0.847, 0.208, 0.165),
        dark: StudioColorRGBA(0.949, 0.310, 0.267)
    )
    static let actionBlue = Color(red: 0.043, green: 0.400, blue: 1.0)           // #0B66FF (primary CTA fill)
    static let actionLinkBlue = Color.studioDynamic(
        light: StudioColorRGBA(0.043, 0.400, 1.0),
        dark: StudioColorRGBA(0.320, 0.600, 1.0)
    )
    static let brandBlue = Color(red: 0.184, green: 0.420, blue: 1.0)            // #2F6BFF
    static let clipAmberFill = Color(red: 0.910, green: 0.659, blue: 0.220)      // #E8A838 (selection chrome fill)
    static let clipAmber = Color.studioDynamic(
        light: StudioColorRGBA(0.659, 0.376, 0.031),
        dark: StudioColorRGBA(0.910, 0.659, 0.220)
    )
    static let retryRust = Color(red: 0.722, green: 0.290, blue: 0.176)          // #B84A2D
    static let readyGreen = Color.studioDynamic(
        light: StudioColorRGBA(0.098, 0.529, 0.294),
        dark: StudioColorRGBA(0.180, 0.800, 0.443)
    )
    static let warningAmber = Color.studioDynamic(
        light: StudioColorRGBA(0.620, 0.325, 0.060),
        dark: StudioColorRGBA(0.961, 0.651, 0.137)
    )
    static let destructiveText = Color.studioDynamic(
        light: StudioColorRGBA(0.780, 0.160, 0.140),
        dark: StudioColorRGBA(0.960, 0.440, 0.420)
    )
    static let ctaPillBg = Color.studioDynamic(
        light: StudioColorRGBA(0.043, 0.400, 1.0),
        dark: StudioColorRGBA(0.918, 0.925, 0.937)
    )
    static let ctaPillFg = Color.studioDynamic(
        light: StudioColorRGBA(1.0, 1.0, 1.0),
        dark: StudioColorRGBA(0.078, 0.094, 0.122)
    )

    static func resolvedGridBg(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? darkGridBg : lightGridBg
    }

    static func resolvedGridLine(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? Color.white.opacity(0.065) : Color.white.opacity(0.42)
    }

    // Layout Metrics
    static let topBarHeight: CGFloat = 48
    static let leftPanelWidth: CGFloat = 216
    static let rightPanelWidth: CGFloat = 260
    static let cardCornerRadius: CGFloat = 12
    static let stageCornerRadius: CGFloat = 14
}

// MARK: - Motion Helpers (Reduce-Motion Aware)

enum StudioMotion {
    static func snappy(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.16)
    }

    static func panel(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.18)
    }

    static func spring(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 0.82)
    }
}

// MARK: - Native macOS 15 Glass & Capsule Primitives

struct StudioGlassCapsuleBackground: View {
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorScheme) private var colorScheme
    var isDark: Bool? = nil

    private var effectiveIsDark: Bool {
        isDark ?? (colorScheme == .dark)
    }

    var body: some View {
        Capsule(style: .continuous)
            .fill(fillStyle)
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(effectiveIsDark ? 0.18 : 0.72),
                                Color.white.opacity(effectiveIsDark ? 0.06 : 0.22)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        ),
                        lineWidth: 1
                    )
            )
            .shadow(
                color: Color.black.opacity(effectiveIsDark ? 0.38 : 0.10),
                radius: effectiveIsDark ? 16 : 14,
                x: 0,
                y: effectiveIsDark ? 8 : 6
            )
    }

    private var fillStyle: AnyShapeStyle {
        if reduceTransparency {
            return AnyShapeStyle(effectiveIsDark ? StudioDesign.darkElevatedBg : StudioDesign.lightCardBg)
        }
        return AnyShapeStyle(effectiveIsDark ? Material.regularMaterial : Material.ultraThickMaterial)
    }
}

struct StudioSegmentedCapsule<Option: Hashable & Identifiable>: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    let options: [Option]
    @Binding var selection: Option
    var isDark: Bool? = nil
    var compact: Bool = false
    var activeThumbLightInDark: Bool = true
    let title: (Option) -> String

    private var effectiveIsDark: Bool {
        isDark ?? (colorScheme == .dark)
    }

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = selection == option
                Button {
                    withAnimation(StudioMotion.snappy(reduceMotion)) {
                        selection = option
                    }
                } label: {
                    Text(title(option))
                        .font(.system(size: compact ? 11.5 : 12.5, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(foregroundColor(isSelected: isSelected))
                        .padding(.horizontal, compact ? 10 : 18)
                        .padding(.vertical, compact ? 4.5 : 5.5)
                        .frame(maxWidth: compact ? .infinity : nil)
                        .background(
                            Capsule(style: .continuous)
                                .fill(thumbColor(isSelected: isSelected))
                        )
                        .shadow(
                            color: isSelected ? Color.black.opacity(effectiveIsDark ? 0.22 : 0.07) : .clear,
                            radius: 3,
                            x: 0,
                            y: 1
                        )
                        .contentShape(Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? [.isSelected] : [])
            }
        }
        .padding(3)
        .background(
            Capsule(style: .continuous)
                .fill(effectiveIsDark ? StudioDesign.darkSegmentTrack : StudioDesign.lightSegmentTrack)
        )
        .overlay(
            Capsule(style: .continuous)
                .stroke(effectiveIsDark ? StudioDesign.darkHairline : Color.black.opacity(0.05), lineWidth: 0.75)
        )
    }

    private func thumbColor(isSelected: Bool) -> Color {
        guard isSelected else { return .clear }
        if effectiveIsDark {
            return activeThumbLightInDark ? StudioDesign.darkSegmentThumb : StudioDesign.darkElevatedBg
        }
        return StudioDesign.lightCardBg
    }

    private func foregroundColor(isSelected: Bool) -> Color {
        if effectiveIsDark {
            if isSelected {
                return activeThumbLightInDark ? StudioDesign.lightTextPrimary : StudioDesign.darkTextPrimary
            }
            return StudioDesign.darkTextSecondary
        } else {
            return isSelected ? StudioDesign.lightTextPrimary : StudioDesign.lightTextSecondary
        }
    }
}

struct StudioPrimaryActionButtonStyle: ButtonStyle {
    enum Tone {
        case blue
        case secondary
        case secondaryLight
        case secondaryDark
        case retryRust
        case destructive
        case destructiveDark
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    let tone: Tone
    var compact: Bool = false

    private var isDark: Bool {
        colorScheme == .dark
    }

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        configuration.label
            .font(.system(size: compact ? 12 : 12.5, weight: .semibold))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 12 : 16)
            .padding(.vertical, compact ? 6 : 8)
            .background(
                RoundedRectangle(cornerRadius: compact ? 8 : 9, style: .continuous)
                    .fill(backgroundColor(pressed: pressed))
            )
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 8 : 9, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
            .scaleEffect((!reduceMotion && pressed) ? 0.98 : 1.0)
            .opacity(isEnabled ? (pressed ? 0.90 : 1.0) : 0.45)
            .animation(StudioMotion.snappy(reduceMotion), value: pressed)
            .contentShape(RoundedRectangle(cornerRadius: compact ? 8 : 9, style: .continuous))
    }

    private var foregroundColor: Color {
        switch tone {
        case .blue, .retryRust:
            return .white
        case .secondary, .secondaryLight, .secondaryDark:
            return isDark ? StudioDesign.darkTextPrimary : StudioDesign.lightTextPrimary
        case .destructive, .destructiveDark:
            return isDark
                ? Color(red: 0.96, green: 0.42, blue: 0.40)
                : Color(red: 0.78, green: 0.16, blue: 0.14)
        }
    }

    private func backgroundColor(pressed: Bool) -> Color {
        switch tone {
        case .blue:
            return pressed ? StudioDesign.actionBlue.opacity(0.84) : StudioDesign.actionBlue
        case .retryRust:
            return pressed ? StudioDesign.retryRust.opacity(0.84) : StudioDesign.retryRust
        case .secondary, .secondaryLight, .secondaryDark:
            if isDark {
                return pressed ? StudioDesign.darkZoomBlockBg : StudioDesign.darkElevatedBg
            }
            return pressed ? Color.black.opacity(0.08) : StudioDesign.lightWellBg
        case .destructive, .destructiveDark:
            if isDark {
                return pressed ? StudioDesign.darkZoomBlockBg : StudioDesign.darkElevatedBg
            }
            return pressed
                ? Color(red: 0.96, green: 0.88, blue: 0.88)
                : Color(red: 0.99, green: 0.94, blue: 0.94)
        }
    }

    private var borderColor: Color {
        switch tone {
        case .blue, .retryRust:
            return Color.white.opacity(0.14)
        case .secondary, .secondaryLight, .secondaryDark:
            return isDark ? StudioDesign.darkHairlineStrong : Color.black.opacity(0.10)
        case .destructive, .destructiveDark:
            return isDark
                ? StudioDesign.darkHairlineStrong
                : Color(red: 0.85, green: 0.25, blue: 0.22).opacity(0.28)
        }
    }
}

// MARK: - Legacy Studio Button Styles (Adaptive for System Appearance)

struct StudioTactileButtonStyle: ButtonStyle {
    enum Tone {
        case accent
        case secondary
        case danger
        case ghost
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    let tone: Tone
    var compact: Bool = false

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled
        configuration.label
            .font(compact ? .caption.weight(.semibold) : .callout.weight(.semibold))
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 9 : 13)
            .padding(.vertical, compact ? 5 : 7)
            .background(
                RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                    .fill(backgroundColor(pressed: pressed))
            )
            .overlay(
                RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous)
                    .stroke(borderColor, lineWidth: 1)
            )
            .scaleEffect((!reduceMotion && pressed) ? 0.975 : 1.0)
            .opacity(isEnabled ? (pressed ? 0.92 : 1.0) : 0.45)
            .animation(StudioMotion.snappy(reduceMotion), value: pressed)
            .contentShape(RoundedRectangle(cornerRadius: StudioTheme.controlRadius, style: .continuous))
    }

    private var foregroundColor: Color {
        switch tone {
        case .accent:
            return colorScheme == .dark ? Color(red: 0.03, green: 0.07, blue: 0.08) : .white
        case .danger:
            return .white
        case .secondary, .ghost:
            return StudioTheme.textPrimary
        }
    }

    private func backgroundColor(pressed: Bool) -> Color {
        switch tone {
        case .accent:
            return pressed ? StudioTheme.accent.opacity(0.84) : StudioTheme.accent
        case .danger:
            return pressed ? StudioTheme.recordingRed.opacity(0.82) : StudioTheme.recordingRed
        case .secondary:
            return pressed ? StudioTheme.controlHover : StudioTheme.controlWell
        case .ghost:
            return pressed ? StudioTheme.controlWell : Color.clear
        }
    }

    private var borderColor: Color {
        switch tone {
        case .accent:
            return StudioTheme.accentBright.opacity(0.45)
        case .danger:
            return colorScheme == .dark ? Color.white.opacity(0.18) : Color.black.opacity(0.12)
        case .secondary:
            return StudioTheme.hairlineStrong
        case .ghost:
            return StudioTheme.hairline
        }
    }
}

// MARK: - Studio Typography & Chrome Primitives

struct StudioSectionHeader<Accessory: View>: View {
    let eyebrow: String
    let title: String
    var systemImage: String? = nil
    @ViewBuilder let accessory: () -> Accessory

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            if let systemImage {
                Image(systemName: systemImage)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(StudioTheme.accent)
                    .frame(width: 14)
            }
            VStack(alignment: .leading, spacing: 1) {
                Text(eyebrow)
                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                    .tracking(1.0)
                    .foregroundStyle(StudioTheme.textMuted)
                Text(title)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(StudioTheme.textPrimary)
            }
            Spacer(minLength: 4)
            accessory()
        }
    }
}

extension StudioSectionHeader where Accessory == EmptyView {
    init(eyebrow: String, title: String, systemImage: String? = nil) {
        self.init(eyebrow: eyebrow, title: title, systemImage: systemImage) {
            EmptyView()
        }
    }
}

struct StudioHairlineDivider: View {
    var vertical: Bool = false

    var body: some View {
        if vertical {
            Rectangle()
                .fill(StudioTheme.hairline)
                .frame(width: 1)
        } else {
            Rectangle()
                .fill(StudioTheme.hairline)
                .frame(height: 1)
        }
    }
}

struct StudioTagPill: View {
    let text: String
    var tone: Color = StudioTheme.textSecondary
    var fillOpacity: Double = 0.14
    var monospaced: Bool = false

    var body: some View {
        Text(text)
            .font(monospaced ? .system(size: 10.5, weight: .semibold, design: .monospaced) : .caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(tone)
            .padding(.horizontal, 7)
            .padding(.vertical, 2.5)
            .background(Capsule().fill(tone.opacity(fillOpacity)))
            .overlay(Capsule().stroke(tone.opacity(0.25), lineWidth: 0.7))
    }
}

struct StudioKeycap: View {
    let keys: String

    var body: some View {
        Text(keys)
            .font(.system(size: 10, weight: .medium, design: .monospaced))
            .foregroundStyle(StudioTheme.textMuted)
            .padding(.horizontal, 5)
            .padding(.vertical, 1.5)
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(StudioTheme.controlWell)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .stroke(StudioTheme.hairline, lineWidth: 0.8)
            )
    }
}

struct StudioStatusBeacon: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let isRecording: Bool
    let isBusy: Bool
    var size: CGFloat = 9

    var body: some View {
        if isRecording && !reduceMotion {
            TimelineView(.animation(minimumInterval: 1.0 / 24.0, paused: false)) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let pulse = 0.5 + 0.5 * sin(t * 4.2)
                ZStack {
                    Circle()
                        .fill(StudioTheme.recordingRed.opacity(0.22 + 0.25 * pulse))
                        .frame(width: size * 1.95, height: size * 1.95)
                    Circle()
                        .fill(StudioTheme.recordingRed)
                        .frame(width: size, height: size)
                }
                .frame(width: size * 2, height: size * 2)
            }
        } else {
            let dotColor: Color = isRecording
                ? StudioTheme.recordingRed
                : (isBusy ? StudioTheme.warningAmber : StudioTheme.readyGreen)
            ZStack {
                if isRecording {
                    Circle()
                        .fill(StudioTheme.recordingRed.opacity(0.30))
                        .frame(width: size * 1.8, height: size * 1.8)
                }
                Circle()
                    .fill(dotColor)
                    .frame(width: size, height: size)
            }
            .frame(width: size * 2, height: size * 2)
        }
    }
}

struct StudioToastBanner: View {
    @Environment(\.colorScheme) private var colorScheme

    let text: String
    let isError: Bool
    var isDark: Bool? = nil
    let onDismiss: () -> Void

    private var effectiveIsDark: Bool {
        isDark ?? (colorScheme == .dark)
    }

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .font(.callout.weight(.semibold))
                .foregroundStyle(isError ? StudioDesign.warningAmber : StudioDesign.actionLinkBlue)
            Text(text)
                .font(.callout)
                .foregroundStyle(effectiveIsDark ? StudioDesign.darkTextPrimary : StudioDesign.lightTextPrimary)
                .lineLimit(2)
            Spacer()
            Button("关闭", action: onDismiss)
                .buttonStyle(.borderless)
                .font(.caption.weight(.medium))
                .foregroundStyle(effectiveIsDark ? StudioDesign.darkTextSecondary : StudioDesign.lightTextSecondary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(
            isError
                ? StudioDesign.warningAmber.opacity(effectiveIsDark ? 0.14 : 0.10)
                : StudioDesign.actionBlue.opacity(effectiveIsDark ? 0.14 : 0.08)
        )
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(effectiveIsDark ? StudioDesign.darkHairline : Color.black.opacity(0.06))
                .frame(height: 1)
        }
        .accessibilityElement(children: .combine)
    }
}
