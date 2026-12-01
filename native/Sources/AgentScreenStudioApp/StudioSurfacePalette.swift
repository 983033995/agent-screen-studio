import AppKit
import AVFoundation
import CoreGraphics
import CoreMedia
import SwiftUI

// MARK: - Self-Contained Surface Tokens (Dynamic Light/Dark Settings & Menubar + Preserved Dark Stage)

enum StudioSurfacePalette {
    // Explicit Light Surfaces
    static let lightCanvas = Color(red: 0.949, green: 0.961, blue: 0.976)          // #F2F5F9
    static let lightHeaderBar = Color(red: 0.969, green: 0.976, blue: 0.988)       // #F7F9FC
    static let lightSidebar = Color(red: 0.973, green: 0.980, blue: 0.990)         // #F8FAFC
    static let lightCard = Color.white                                              // #FFFFFF
    static let lightCodeWell = Color(red: 0.945, green: 0.957, blue: 0.973)        // #F1F4F8
    static let lightSegmentTrack = Color(red: 0.918, green: 0.933, blue: 0.957)    // #EAEEF4
    static let lightHairline = Color(red: 0.875, green: 0.898, blue: 0.929)        // #DFE5ED
    static let lightBorder = Color(red: 0.835, green: 0.863, blue: 0.902)          // #D5DCE6
    static let lightTextPrimary = Color(red: 0.082, green: 0.102, blue: 0.137)     // #151A23
    static let lightTextSecondary = Color(red: 0.369, green: 0.416, blue: 0.490)   // #5E6A7D
    static let lightTextMuted = Color(red: 0.392, green: 0.435, blue: 0.502)       // #646F80
    static let systemBlue = Color(red: 0.047, green: 0.400, blue: 0.910)           // #0C66E8
    static let systemBluePressed = Color(red: 0.035, green: 0.329, blue: 0.776)    // #0954C6
    static let sidebarSelectionFill = Color.studioDynamic(
        light: StudioColorRGBA(0.867, 0.922, 0.992),
        dark: StudioColorRGBA(0.157, 0.247, 0.396)
    )
    static let sidebarSelectionInk = Color.studioDynamic(
        light: StudioColorRGBA(0.086, 0.412, 0.890),
        dark: StudioColorRGBA(0.451, 0.690, 1.0)
    )
    static let readyGreenInk = Color.studioDynamic(
        light: StudioColorRGBA(0.165, 0.494, 0.306),
        dark: StudioColorRGBA(0.290, 0.871, 0.502)
    )
    static let readyGreenFill = Color.studioDynamic(
        light: StudioColorRGBA(0.894, 0.953, 0.914),
        dark: StudioColorRGBA(0.118, 0.255, 0.176)
    )
    static let warnAmberInk = Color.studioDynamic(
        light: StudioColorRGBA(0.600, 0.310, 0.055),
        dark: StudioColorRGBA(0.984, 0.749, 0.141)
    )
    static let warnAmberFill = Color.studioDynamic(
        light: StudioColorRGBA(0.969, 0.925, 0.863),
        dark: StudioColorRGBA(0.298, 0.216, 0.098)
    )
    static let warnBannerFill = Color.studioDynamic(
        light: StudioColorRGBA(0.980, 0.953, 0.902),
        dark: StudioColorRGBA(0.235, 0.184, 0.106)
    )
    static let warnBannerBorder = Color.studioDynamic(
        light: StudioColorRGBA(0.910, 0.843, 0.725),
        dark: StudioColorRGBA(0.510, 0.376, 0.165)
    )
    static let recordRed = Color(red: 0.847, green: 0.220, blue: 0.176)            // #D8382D
    static let recordRedPressed = Color(red: 0.745, green: 0.180, blue: 0.141)     // #BE2E24
    static let disabledFill = Color.studioDynamic(
        light: StudioColorRGBA(0.863, 0.886, 0.922),
        dark: StudioColorRGBA(0.169, 0.188, 0.220)
    )
    static let disabledInk = Color.studioDynamic(
        light: StudioColorRGBA(0.455, 0.502, 0.573),
        dark: StudioColorRGBA(0.459, 0.490, 0.545)
    )

    // Explicit Dark Charcoal Surfaces (Mockups 04 & 12 + Settings/Menubar Dark Mode)
    static let darkCanvas = Color(red: 0.082, green: 0.090, blue: 0.102)           // #15171A
    static let darkHeaderBar = Color(red: 0.106, green: 0.118, blue: 0.133)        // #1B1E22
    static let darkSidebar = Color(red: 0.094, green: 0.106, blue: 0.122)          // #181B1F
    static let darkSurfaceCard = Color(red: 0.122, green: 0.133, blue: 0.157)      // #1F2228
    static let darkPopoverCard = Color(red: 0.114, green: 0.125, blue: 0.141)      // #1D2024
    static let darkCodeWell = Color(red: 0.094, green: 0.106, blue: 0.125)         // #181B20
    static let darkSegmentTrack = Color(red: 0.149, green: 0.165, blue: 0.188)     // #262A30
    static let darkSegmentThumb = Color(red: 0.216, green: 0.239, blue: 0.278)     // #373D47
    static let darkBorder = Color.white.opacity(0.14)
    static let darkCard = Color(red: 0.145, green: 0.157, blue: 0.176)             // #25282D
    static let darkCardSelected = Color(red: 0.169, green: 0.184, blue: 0.208)     // #2B2F35
    static let darkStage = Color(red: 0.212, green: 0.235, blue: 0.271)            // #363C45 (preserved neutral dark effect stage)
    static let darkStageGrid = Color.white.opacity(0.065)
    static let darkTextPrimary = Color(red: 0.949, green: 0.957, blue: 0.973)      // #F2F4F8
    static let darkTextSecondary = Color(red: 0.608, green: 0.639, blue: 0.682)    // #9BA3AE
    static let darkTextMuted = Color(red: 0.541, green: 0.580, blue: 0.639)        // #8A94A3
    static let darkHairline = Color.white.opacity(0.09)
    static let darkSelectedStroke = Color.white.opacity(0.86)

    // Dynamic Adaptive Surfaces
    static let canvas = Color.studioDynamic(
        light: StudioColorRGBA(0.949, 0.961, 0.976),
        dark: StudioColorRGBA(0.082, 0.090, 0.102)
    )
    static let headerBar = Color.studioDynamic(
        light: StudioColorRGBA(0.969, 0.976, 0.988),
        dark: StudioColorRGBA(0.106, 0.118, 0.133)
    )
    static let sidebar = Color.studioDynamic(
        light: StudioColorRGBA(0.973, 0.980, 0.990),
        dark: StudioColorRGBA(0.094, 0.106, 0.122)
    )
    static let card = Color.studioDynamic(
        light: StudioColorRGBA(1.0, 1.0, 1.0),
        dark: StudioColorRGBA(0.122, 0.133, 0.157)
    )
    static let popoverCard = Color.studioDynamic(
        light: StudioColorRGBA(1.0, 1.0, 1.0),
        dark: StudioColorRGBA(0.114, 0.125, 0.141)
    )
    static let controlSurface = Color.studioDynamic(
        light: StudioColorRGBA(1.0, 1.0, 1.0),
        dark: StudioColorRGBA(0.149, 0.165, 0.188)
    )
    static let codeWell = Color.studioDynamic(
        light: StudioColorRGBA(0.945, 0.957, 0.973),
        dark: StudioColorRGBA(0.094, 0.106, 0.125)
    )
    static let segmentTrack = Color.studioDynamic(
        light: StudioColorRGBA(0.918, 0.933, 0.957),
        dark: StudioColorRGBA(0.149, 0.165, 0.188)
    )
    static let segmentThumb = Color.studioDynamic(
        light: StudioColorRGBA(1.0, 1.0, 1.0),
        dark: StudioColorRGBA(0.216, 0.239, 0.278)
    )
    static let hairline = Color.studioDynamic(
        light: StudioColorRGBA(0.875, 0.898, 0.929),
        dark: StudioColorRGBA(1.0, 1.0, 1.0, 0.09)
    )
    static let border = Color.studioDynamic(
        light: StudioColorRGBA(0.835, 0.863, 0.902),
        dark: StudioColorRGBA(1.0, 1.0, 1.0, 0.14)
    )
    static let textPrimary = Color.studioDynamic(
        light: StudioColorRGBA(0.082, 0.102, 0.137),
        dark: StudioColorRGBA(0.949, 0.957, 0.973)
    )
    static let textSecondary = Color.studioDynamic(
        light: StudioColorRGBA(0.369, 0.416, 0.490),
        dark: StudioColorRGBA(0.608, 0.639, 0.682)
    )
    static let textMuted = Color.studioDynamic(
        light: StudioColorRGBA(0.392, 0.435, 0.502),
        dark: StudioColorRGBA(0.541, 0.580, 0.639)
    )
    static let linkBlue = Color.studioDynamic(
        light: StudioColorRGBA(0.047, 0.400, 0.910),
        dark: StudioColorRGBA(0.349, 0.639, 1.0)
    )
    static let linkBluePressed = Color.studioDynamic(
        light: StudioColorRGBA(0.035, 0.329, 0.776),
        dark: StudioColorRGBA(0.231, 0.510, 0.965)
    )
    static let adaptiveRecordRed = Color.studioDynamic(
        light: StudioColorRGBA(0.847, 0.220, 0.176),
        dark: StudioColorRGBA(0.945, 0.322, 0.282)
    )
    static let cardShadow = Color.studioDynamic(
        light: StudioColorRGBA(0.0, 0.0, 0.0, 0.03),
        dark: StudioColorRGBA(0.0, 0.0, 0.0, 0.24)
    )
    static let thumbnailPlaceholderTop = Color.studioDynamic(
        light: StudioColorRGBA(0.878, 0.906, 0.949),
        dark: StudioColorRGBA(0.149, 0.169, 0.200)
    )
    static let thumbnailPlaceholderBottom = Color.studioDynamic(
        light: StudioColorRGBA(0.824, 0.863, 0.922),
        dark: StudioColorRGBA(0.118, 0.133, 0.161)
    )
}

// MARK: - Reduce-Motion Helper

enum StudioSurfaceMotion {
    static func quick(_ reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: 0.15)
    }
}

// MARK: - Shared App Icon Badge

struct StudioSurfaceAppBadge: View {
    var size: CGFloat = 24

    private static let artwork = AppIconGenerator.artworkURL.flatMap(NSImage.init(contentsOf:))

    var body: some View {
        if let artwork = Self.artwork {
            Image(nsImage: artwork)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

// MARK: - Self-Contained Surface Button Style (Adaptive for Light & Dark)

struct StudioSurfaceButtonStyle: ButtonStyle {
    enum Tone {
        case secondary
        case primaryBlue
        case recordRed
        case link
        case mutedLink
        case lightSecondary
        case lightPrimaryBlue
        case lightLink
        case lightMutedLink
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    let tone: Tone
    var height: CGFloat? = nil
    var horizontalPadding: CGFloat = 14
    var cornerRadius: CGFloat = 9

    private var isDark: Bool {
        colorScheme == .dark
    }

    func makeBody(configuration: Configuration) -> some View {
        let pressed = configuration.isPressed && isEnabled

        switch tone {
        case .link, .mutedLink, .lightLink, .lightMutedLink:
            configuration.label
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(linkForeground(pressed: pressed))
                .opacity(isEnabled ? 1.0 : 0.45)
                .contentShape(Rectangle())
        case .secondary, .primaryBlue, .lightSecondary, .lightPrimaryBlue, .recordRed:
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(solidForeground)
                .padding(.horizontal, horizontalPadding)
                .frame(height: height ?? 32)
                .background(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(solidBackground(pressed: pressed))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .stroke(solidBorder, lineWidth: 1)
                )
                .scaleEffect((!reduceMotion && pressed) ? 0.985 : 1.0)
                .animation(StudioSurfaceMotion.quick(reduceMotion), value: pressed)
                .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }

    private func linkForeground(pressed: Bool) -> Color {
        switch tone {
        case .link, .lightLink:
            return pressed ? StudioSurfacePalette.linkBluePressed : StudioSurfacePalette.linkBlue
        case .mutedLink, .lightMutedLink:
            return pressed ? StudioSurfacePalette.textPrimary : StudioSurfacePalette.textSecondary
        default:
            return StudioSurfacePalette.textPrimary
        }
    }

    private var solidForeground: Color {
        switch tone {
        case .secondary, .lightSecondary:
            return isEnabled ? StudioSurfacePalette.textPrimary : StudioSurfacePalette.disabledInk
        case .primaryBlue, .lightPrimaryBlue, .recordRed:
            return isEnabled ? .white : StudioSurfacePalette.disabledInk
        case .link, .mutedLink, .lightLink, .lightMutedLink:
            return StudioSurfacePalette.textPrimary
        }
    }

    private func solidBackground(pressed: Bool) -> Color {
        switch tone {
        case .secondary, .lightSecondary:
            if !isEnabled { return StudioSurfacePalette.codeWell }
            if isDark {
                return pressed ? StudioSurfacePalette.darkCardSelected : StudioSurfacePalette.controlSurface
            }
            return pressed ? StudioSurfacePalette.lightCodeWell : StudioSurfacePalette.lightCard
        case .primaryBlue, .lightPrimaryBlue:
            if !isEnabled { return StudioSurfacePalette.disabledFill }
            return pressed ? StudioSurfacePalette.systemBluePressed : StudioSurfacePalette.systemBlue
        case .recordRed:
            if !isEnabled { return StudioSurfacePalette.disabledFill }
            return pressed ? StudioSurfacePalette.recordRedPressed : StudioSurfacePalette.recordRed
        case .link, .mutedLink, .lightLink, .lightMutedLink:
            return .clear
        }
    }

    private var solidBorder: Color {
        switch tone {
        case .secondary, .lightSecondary:
            return StudioSurfacePalette.border
        case .primaryBlue, .lightPrimaryBlue, .recordRed, .link, .mutedLink, .lightLink, .lightMutedLink:
            return .clear
        }
    }
}

// MARK: - Swift 6 Safe Async Session Thumbnail Loader

@MainActor
final class StudioSurfaceThumbnailCache {
    static let shared = StudioSurfaceThumbnailCache()
    private var cache: [URL: NSImage] = [:]
    private var insertionOrder: [URL] = []
    private let maxEntries = 40

    private init() {}

    func image(for url: URL) -> NSImage? {
        cache[url]
    }

    func store(_ image: NSImage, for url: URL) {
        if cache[url] == nil {
            insertionOrder.append(url)
            if insertionOrder.count > maxEntries {
                let evicted = insertionOrder.removeFirst()
                cache.removeValue(forKey: evicted)
            }
        }
        cache[url] = image
    }

    nonisolated static func generateCGImage(for url: URL) async -> CGImage? {
        guard FileManager.default.fileExists(atPath: url.path) else {
            return nil
        }
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 240, height: 150)

        let preferredTime = CMTime(seconds: 0.2, preferredTimescale: 600)
        if let cgImage = try? await generator.image(at: preferredTime).image {
            return cgImage
        }
        return try? await generator.image(at: .zero).image
    }
}

struct StudioSurfaceThumbnailView: View {
    @MainActor
    private final class LoaderState: ObservableObject {
        @Published var image: NSImage?
    }

    let url: URL?
    var width: CGFloat = 52
    var height: CGFloat = 32
    var cornerRadius: CGFloat = 6

    @StateObject private var loader = LoaderState()

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [
                            StudioSurfacePalette.thumbnailPlaceholderTop,
                            StudioSurfacePalette.thumbnailPlaceholderBottom
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )

            if let loadedImage = loader.image {
                Image(nsImage: loadedImage)
                    .resizable()
                    .scaledToFill()
            } else {
                Image(systemName: "film")
                    .font(.system(size: min(width, height) * 0.42, weight: .medium))
                    .foregroundStyle(StudioSurfacePalette.textSecondary)
            }
        }
        .frame(width: width, height: height)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .stroke(StudioSurfacePalette.border, lineWidth: 0.8)
        )
        .task(id: url) {
            await loadThumbnail()
        }
        .accessibilityHidden(true)
    }

    private func loadThumbnail() async {
        guard let url else {
            loader.image = nil
            return
        }
        if let cached = StudioSurfaceThumbnailCache.shared.image(for: url) {
            loader.image = cached
            return
        }
        loader.image = nil
        guard let cgImage = await StudioSurfaceThumbnailCache.generateCGImage(for: url) else {
            return
        }
        guard !Task.isCancelled else { return }
        let nsImage = NSImage(
            cgImage: cgImage,
            size: NSSize(width: cgImage.width, height: cgImage.height)
        )
        StudioSurfaceThumbnailCache.shared.store(nsImage, for: url)
        loader.image = nsImage
    }
}
