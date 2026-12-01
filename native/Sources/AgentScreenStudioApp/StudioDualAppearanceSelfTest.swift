import AppKit
import CoreGraphics
import Foundation
import SwiftUI

enum StudioDualAppearanceSelfTest {
    private struct RGBASample {
        let r: Double
        let g: Double
        let b: Double
        let a: Double

        var relativeLuminance: Double {
            func linearize(_ c: Double) -> Double {
                c <= 0.03928 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
        }

        func composited(over bg: RGBASample) -> RGBASample {
            let invA = 1.0 - a
            return RGBASample(
                r: r * a + bg.r * invA,
                g: g * a + bg.g * invA,
                b: b * a + bg.b * invA,
                a: 1.0
            )
        }

        func contrastRatio(against other: RGBASample) -> Double {
            let l1 = relativeLuminance
            let l2 = other.relativeLuminance
            let lighter = max(l1, l2)
            let darker = min(l1, l2)
            return (lighter + 0.05) / (darker + 0.05)
        }
    }

    static func runAllChecks() throws {
        try verifyDynamicTokenContrastAndInvariants()
        try verifyLiveOffscreenDualAppearanceViews()
    }

    // MARK: - 1. Dynamic Token & WCAG Contrast Verification

    private static func verifyDynamicTokenContrastAndInvariants() throws {
        guard let aqua = NSAppearance(named: .aqua),
              let darkAqua = NSAppearance(named: .darkAqua) else {
            throw failure("Unable to load aqua / darkAqua NSAppearance")
        }

        // Check surface polarity & minimum separation between Light and Dark
        let surfacePairs: [(String, Color)] = [
            ("StudioDesign.windowBg", StudioDesign.windowBg),
            ("StudioDesign.panelBg", StudioDesign.panelBg),
            ("StudioDesign.elevatedBg", StudioDesign.elevatedBg),
            ("StudioDesign.trackRecess", StudioDesign.trackRecess),
            ("StudioDesign.wellBg", StudioDesign.wellBg),
            ("StudioDesign.gridBg", StudioDesign.gridBg),
            ("StudioSurfacePalette.canvas", StudioSurfacePalette.canvas),
            ("StudioSurfacePalette.headerBar", StudioSurfacePalette.headerBar),
            ("StudioSurfacePalette.sidebar", StudioSurfacePalette.sidebar),
            ("StudioSurfacePalette.card", StudioSurfacePalette.card),
            ("StudioSurfacePalette.popoverCard", StudioSurfacePalette.popoverCard),
            ("StudioSurfacePalette.codeWell", StudioSurfacePalette.codeWell),
            ("StudioTheme.obsidianCanvas", StudioTheme.obsidianCanvas),
            ("StudioTheme.graphiteDeck", StudioTheme.graphiteDeck),
            ("StudioTheme.slatePanel", StudioTheme.slatePanel),
            ("StudioTheme.controlWell", StudioTheme.controlWell),
            ("StudioClipPalette.surfaceBg", StudioClipPalette.surfaceBg),
            ("StudioClipPalette.trackRecessBg", StudioClipPalette.trackRecessBg),
        ]

        for (label, color) in surfacePairs {
            let light = try resolveSRGB(color, appearance: aqua)
            let dark = try resolveSRGB(color, appearance: darkAqua)
            try assertCondition(
                light.relativeLuminance > 0.72,
                "\(label) Light luminance too dark: \(light.relativeLuminance)"
            )
            try assertCondition(
                dark.relativeLuminance < 0.06,
                "\(label) Dark luminance too bright: \(dark.relativeLuminance)"
            )
        }

        // Check text primary / secondary / muted contrast against representative backgrounds in BOTH modes
        let designTextChecks: [(String, Color, Color, Double)] = [
            ("Design primary on windowBg", StudioDesign.textPrimary, StudioDesign.windowBg, 7.0),
            ("Design primary on panelBg", StudioDesign.textPrimary, StudioDesign.panelBg, 7.0),
            ("Design primary on wellBg", StudioDesign.textPrimary, StudioDesign.wellBg, 7.0),
            ("Design secondary on panelBg", StudioDesign.textSecondary, StudioDesign.panelBg, 4.5),
            ("Design secondary on wellBg", StudioDesign.textSecondary, StudioDesign.wellBg, 4.5),
            ("Design muted on panelBg", StudioDesign.textMuted, StudioDesign.panelBg, 4.0),
            ("Design clipAmber on panelBg", StudioDesign.clipAmber, StudioDesign.panelBg, 4.5),
            ("Design readyGreen on panelBg", StudioDesign.readyGreen, StudioDesign.panelBg, 4.0),
            ("Design warningAmber on panelBg", StudioDesign.warningAmber, StudioDesign.panelBg, 4.0),
            ("Design recordingRed on panelBg", StudioDesign.recordingRed, StudioDesign.panelBg, 4.0),
            ("Design destructiveText on panelBg", StudioDesign.destructiveText, StudioDesign.panelBg, 4.5),
            ("Design actionLinkBlue on panelBg", StudioDesign.actionLinkBlue, StudioDesign.panelBg, 4.5),
            ("Design CTA pill text on bg", StudioDesign.ctaPillFg, StudioDesign.ctaPillBg, 4.5),
            ("Surface primary on card", StudioSurfacePalette.textPrimary, StudioSurfacePalette.card, 7.0),
            ("Surface primary on canvas", StudioSurfacePalette.textPrimary, StudioSurfacePalette.canvas, 7.0),
            ("Surface primary on codeWell", StudioSurfacePalette.textPrimary, StudioSurfacePalette.codeWell, 7.0),
            ("Surface secondary on card", StudioSurfacePalette.textSecondary, StudioSurfacePalette.card, 4.5),
            ("Surface muted on card", StudioSurfacePalette.textMuted, StudioSurfacePalette.card, 4.0),
            ("Surface linkBlue on card", StudioSurfacePalette.linkBlue, StudioSurfacePalette.card, 4.5),
            ("Surface readyGreen badge", StudioSurfacePalette.readyGreenInk, StudioSurfacePalette.readyGreenFill, 4.0),
            ("Surface warnAmber badge", StudioSurfacePalette.warnAmberInk, StudioSurfacePalette.warnAmberFill, 4.0),
            ("Surface warnBanner text", StudioSurfacePalette.warnAmberInk, StudioSurfacePalette.warnBannerFill, 4.5),
            ("Surface sidebar selection", StudioSurfacePalette.sidebarSelectionInk, StudioSurfacePalette.sidebarSelectionFill, 4.0),
            ("Theme primary on slatePanel", StudioTheme.textPrimary, StudioTheme.slatePanel, 7.0),
            ("Theme primary on controlWell", StudioTheme.textPrimary, StudioTheme.controlWell, 7.0),
            ("Theme secondary on slatePanel", StudioTheme.textSecondary, StudioTheme.slatePanel, 4.5),
            ("Theme muted on slatePanel", StudioTheme.textMuted, StudioTheme.slatePanel, 4.0),
            ("Theme accent on slatePanel", StudioTheme.accent, StudioTheme.slatePanel, 4.2),
            ("Clip primary on surfaceBg", StudioClipPalette.textPrimary, StudioClipPalette.surfaceBg, 7.0),
            ("Clip secondary on trackRecessBg", StudioClipPalette.textSecondary, StudioClipPalette.trackRecessBg, 4.2),
        ]

        for (label, fgColor, bgColor, minContrast) in designTextChecks {
            for (apName, appearance) in [("Light", aqua), ("Dark", darkAqua)] {
                let bg = try resolveSRGB(bgColor, appearance: appearance)
                let rawFg = try resolveSRGB(fgColor, appearance: appearance)
                let fg = rawFg.composited(over: bg)
                let ratio = fg.contrastRatio(against: bg)
                try assertCondition(
                    ratio >= minContrast,
                    "\(label) [\(apName)] contrast \(String(format: "%.2f", ratio)) < required \(minContrast)"
                )
            }
        }

        // Check preserved stage/content colors remain invariant across Light & Dark modes
        let invariantStageColors: [(String, Color)] = [
            ("StudioStageColors.videoCanvas", StudioStageColors.videoCanvas),
            ("StudioStageColors.mockWindowBg", StudioStageColors.mockWindowBg),
            ("StudioStageColors.curveCanvasBg", StudioStageColors.curveCanvasBg),
            ("StudioSurfacePalette.darkStage", StudioSurfacePalette.darkStage),
            ("StudioAppearancePalette.auroraFrom", StudioAppearancePalette.color(fromHex: "#0f172a")),
            ("StudioAppearancePalette.auroraTo", StudioAppearancePalette.color(fromHex: "#2dd4bf")),
        ]

        for (label, color) in invariantStageColors {
            let light = try resolveSRGB(color, appearance: aqua)
            let dark = try resolveSRGB(color, appearance: darkAqua)
            let diff = abs(light.r - dark.r) + abs(light.g - dark.g) + abs(light.b - dark.b)
            try assertCondition(diff < 0.005, "\(label) should stay invariant across appearances (diff=\(diff))")
        }
    }

    // MARK: - 2. Live Offscreen SwiftUI Dual-Appearance Rendering & Real-Time Flip

    private static func verifyLiveOffscreenDualAppearanceViews() throws {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("ass-appearance-test-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let prevSessionsDir = getenv("SESSIONS_DIR").map { String(cString: $0) }
        setenv("SESSIONS_DIR", tempRoot.path, 1)
        defer {
            if let prevSessionsDir {
                setenv("SESSIONS_DIR", prevSessionsDir, 1)
            } else {
                unsetenv("SESSIONS_DIR")
            }
        }

        // Seed one synthetic session so Editor / Review / Timeline / Inspector all render populated states
        let sessDir = tempRoot.appendingPathComponent("sess_appearance_1", isDirectory: true)
        let mediaDir = sessDir.appendingPathComponent("media", isDirectory: true)
        try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        let manifestJSON = """
        {
          "schemaVersion": 1,
          "sessionId": "sess_appearance_1",
          "createdAt": "2026-12-01T10:00:00Z",
          "durationMs": 5000,
          "fps": 60,
          "sourceWidth": 1280,
          "sourceHeight": 720,
          "scaleFactor": 2,
          "window": {
            "windowId": 101,
            "pid": 1001,
            "appName": "AppearanceTestApp",
            "title": "Dual Appearance Check",
            "bounds": { "x": 0, "y": 0, "w": 640, "h": 360 },
            "isOnScreen": true,
            "layer": 0
          },
          "showsCursor": false,
          "mediaPath": "media/screen.mov",
          "eventsPath": "events.jsonl"
        }
        """
        try manifestJSON.data(using: .utf8)!.write(to: sessDir.appendingPathComponent("manifest.json"))
        try Data("stub".utf8).write(to: mediaDir.appendingPathComponent("screen.mov"))
        try Data("{\"seq\":1}\n".utf8).write(to: sessDir.appendingPathComponent("events.jsonl"))
        let planJSON = """
        {
          "schemaVersion": 1,
          "sessionId": "sess_appearance_1",
          "durationMs": 5000,
          "zoomSegments": [
            {
              "id": "zoom_1",
              "startMs": 500,
              "endMs": 2600,
              "reason": "Focus CTA",
              "points": [
                { "tMs": 500, "x": 0.5, "y": 0.5, "scale": 1.0, "easing": "easeInOutCubic" },
                { "tMs": 1200, "x": 0.4, "y": 0.4, "scale": 2.0, "easing": "easeInOutCubic" }
              ]
            }
          ]
        }
        """
        try planJSON.data(using: .utf8)!.write(to: sessDir.appendingPathComponent("camera_plan.json"))

        let snapshotDir = ProcessInfo.processInfo.environment["ASS_APPEARANCE_SNAPSHOT_DIR"]
            .flatMap { $0.isEmpty ? nil : URL(fileURLWithPath: $0, isDirectory: true) }
        if let snapshotDir {
            try fm.createDirectory(at: snapshotDir, withIntermediateDirectories: true)
        }

        try MainActor.assumeIsolated {
            _ = NSApplication.shared
            NSApp.setActivationPolicy(.prohibited)

            // Verify app does not hardcode NSApp.appearance
            try assertCondition(NSApp.appearance == nil, "NSApp.appearance must stay nil to track macOS system appearance")

            let viewModel = StudioViewModel(startControlServer: false)
            if let summary = StudioSessionLoader.loadSingleSession(at: sessDir) {
                viewModel.sessions = [summary]
                viewModel.selectedSessionId = summary.sessionId
            }

            // Build representative views across the entire application
            try assertDualAppearanceFlip(
                name: "settings_view",
                size: NSSize(width: 960, height: 620),
                snapshotDir: snapshotDir,
                minLightLuma: 0.65,
                maxDarkLuma: 0.25
            ) {
                StudioDesignedSettingsView(viewModel: viewModel)
            }

            try assertDualAppearanceFlip(
                name: "menubar_popover",
                size: NSSize(width: 320, height: 420),
                snapshotDir: snapshotDir,
                minLightLuma: 0.62,
                maxDarkLuma: 0.26
            ) {
                MenuBarControlView(viewModel: viewModel)
            }

            try assertDualAppearanceFlip(
                name: "main_sessions_review",
                size: NSSize(width: 1120, height: 720),
                snapshotDir: snapshotDir,
                minLightLuma: 0.40,
                maxDarkLuma: 0.20
            ) {
                MainSessionsWrapper(viewModel: viewModel)
            }

            try assertDualAppearanceFlip(
                name: "clip_editor_view",
                size: NSSize(width: 820, height: 640),
                snapshotDir: snapshotDir,
                minLightLuma: 0.42,
                maxDarkLuma: 0.22
            ) {
                if let session = viewModel.sessions.first {
                    StudioClipEditorView(session: session, renderMovie: { _ in session.rawVideoURL }, onSave: {}, onClose: {})
                }
            }

            try assertDualAppearanceFlip(
                name: "clip_timeline_and_review_timeline",
                size: NSSize(width: 720, height: 320),
                snapshotDir: snapshotDir,
                minLightLuma: 0.65,
                maxDarkLuma: 0.25
            ) {
                TimelinePairHarness(zoomSegments: viewModel.sessions.first?.cameraPlan?.zoomSegments ?? [])
            }

            try assertDualAppearanceFlip(
                name: "inspector_mouse_and_click_picker",
                size: NSSize(width: 280, height: 480),
                snapshotDir: snapshotDir,
                minLightLuma: 0.55,
                maxDarkLuma: 0.25
            ) {
                StudioPanelCard {
                    StudioDesignedInspectorContent(
                        viewModel: viewModel,
                        tab: .mouse,
                        isRecorder: true
                    )
                    .padding(12)
                }
                .padding(8)
                .background(StudioDesign.windowBg)
            }

            try assertDualAppearanceFlip(
                name: "legacy_appearance_popover",
                size: NSSize(width: 400, height: 560),
                snapshotDir: snapshotDir,
                minLightLuma: 0.50,
                maxDarkLuma: 0.25
            ) {
                StudioSessionAppearancePopover(viewModel: viewModel)
            }

            try assertDualAppearanceFlip(
                name: "controls_and_chrome",
                size: NSSize(width: 680, height: 320),
                snapshotDir: snapshotDir,
                minLightLuma: 0.65,
                maxDarkLuma: 0.25
            ) {
                ControlsShowcaseHarness()
            }

            // Content preservation test: wallpaper stage stays visually rich & stable in both modes
            let syntheticSample = makeSyntheticCaptureSampleImage()
            guard let cg = syntheticSample.cgImage(forProposedRect: nil, context: nil, hints: nil) else { throw failure("Missing fixture") }
            let previewStore = StudioRecordingPreviewStore { _, _ in cg }
            let target = StudioPreviewTarget.window(windowId: 1, pid: 1, appName: "PreviewApp", title: "Stage",
                bounds: StudioRectBox(x: 0, y: 0, w: 800, h: 500))
            previewStore.update(target: target, hasPermission: true, showsCursor: true, isActive: true, isActivelyRecording: false, reduceMotion: true)
            previewStore.requestPreview()
            let deadline = Date().addingTimeInterval(2)
            while previewStore.state != .ready && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            try assertCondition(previewStore.state == .ready, "Injected preview never became ready")
            let (lightStageRep, darkStageRep, _) = try renderLiveFlip(
                size: NSSize(width: 520, height: 380),
                snapshotName: "recording_preview_stage",
                snapshotDir: snapshotDir
            ) {
                RecordingPreviewHarness(
                    previewStore: previewStore,
                    wallpaper: .sunset
                )
            }
            let lightCenter = averageLuminance(of: lightStageRep, region: NSRect(x: 160, y: 120, width: 200, height: 140))
            let darkCenter = averageLuminance(of: darkStageRep, region: NSRect(x: 160, y: 120, width: 200, height: 140))
            try assertCondition(
                abs(lightCenter - darkCenter) < 0.08,
                "Recording wallpaper/content preview stage must preserve content colors across appearances (light=\(lightCenter), dark=\(darkCenter))"
            )
            let lightChromeEdge = averageLuminance(of: lightStageRep, region: NSRect(x: 150, y: 12, width: 180, height: 18))
            let darkChromeEdge = averageLuminance(of: darkStageRep, region: NSRect(x: 150, y: 12, width: 180, height: 18))
            try assertCondition(
                lightChromeEdge - darkChromeEdge > 0.45,
                "Recording stage header chrome must adapt between Light & Dark (light=\(lightChromeEdge), dark=\(darkChromeEdge))"
            )
        }
    }

    // MARK: - Helpers & Harnesses

    private struct MainSessionsWrapper: View {
        @ObservedObject var viewModel: StudioViewModel
        var body: some View {
            MainStudioView(viewModel: viewModel)
                .onAppear {
                    viewModel.selectedSection = .sessions
                }
        }
    }

    private struct TimelinePairHarness: View {
        @StateObject private var store = StudioClipEditorStore()
        let zoomSegments: [StudioZoomSegment]

        var body: some View {
            VStack(spacing: 12) {
                StudioClipTimelineView(store: store, zoomSegments: zoomSegments)
                StudioReviewZoomTimelineView(
                    durationMs: 5000,
                    currentMs: 1400,
                    zoomSegments: zoomSegments,
                    onSeekMs: { _ in }
                )
            }
            .padding(14)
            .background(StudioDesign.windowBg)
        }
    }

    private struct ControlsShowcaseHarness: View {
        @MainActor
        private final class HarnessState: ObservableObject {
            @Published var tab: StudioInspectorTab = .canvas
        }

        @StateObject private var state = HarnessState()

        var body: some View {
            VStack(spacing: 14) {
                StudioTopBar(
                    selectedMode: .editor,
                    showExportButton: true,
                    isExporting: false,
                    onSelectMode: { _ in },
                    onOpenSettings: {},
                    onOpenExport: {}
                )
                StudioToastBanner(text: "操作已就绪", isError: false, onDismiss: {})
                StudioPanelCard {
                    VStack(spacing: 12) {
                        StudioSegmentedCapsule(
                            options: StudioInspectorTab.allCases,
                            selection: $state.tab,
                            compact: true
                        ) { $0.title }
                        HStack(spacing: 10) {
                            Button("次要操作") {}
                                .buttonStyle(StudioPrimaryActionButtonStyle(tone: .secondary))
                            Button("放弃更改") {}
                                .buttonStyle(StudioPrimaryActionButtonStyle(tone: .destructive))
                            Button("主要按钮") {}
                                .buttonStyle(StudioPrimaryActionButtonStyle(tone: .blue))
                            Button("表面按钮") {}
                                .buttonStyle(StudioSurfaceButtonStyle(tone: .secondary))
                        }
                    }
                    .padding(16)
                }
                .padding(.horizontal, 16)
                Spacer()
            }
            .background(StudioDesign.windowBg)
        }
    }

    private struct RecordingPreviewHarness: View {
        @ObservedObject var previewStore: StudioRecordingPreviewStore
        let wallpaper: ExportWallpaperPreset

        var body: some View {
            VStack(spacing: 10) {
                // Directly exercise empty-stage chrome + wallpaper stage
                StudioRecordingPreviewStage(
                    previewStore: previewStore,
                    target: .window(
                        windowId: 1,
                        pid: 1,
                        appName: "PreviewApp",
                        title: "Stage",
                        bounds: StudioRectBox(x: 0, y: 0, w: 800, h: 500)
                    ),
                    wallpaper: wallpaper,
                    backgroundHex: "#111318",
                    paddingRatio: 0.06,
                    cornerRadiusPx: 14,
                    isRecording: false,
                    onOpenSystemSettings: {},
                    onRequestPreview: {}
                )

            }
            .padding(12)
            .background(StudioDesign.windowBg)
        }
    }

    private static func makeSyntheticCaptureSampleImage() -> NSImage {
        let size = NSSize(width: 160, height: 100)
        let image = NSImage(size: size)
        image.lockFocus()
        NSColor(srgbRed: 0.14, green: 0.22, blue: 0.34, alpha: 1.0).setFill()
        NSRect(origin: .zero, size: size).fill()
        NSColor(srgbRed: 0.28, green: 0.62, blue: 0.96, alpha: 1.0).setFill()
        NSRect(x: 20, y: 24, width: 120, height: 48).fill()
        image.unlockFocus()
        return image
    }

    @MainActor
    private static func assertDualAppearanceFlip<Content: View>(
        name: String,
        size: NSSize,
        snapshotDir: URL?,
        minLightLuma: Double,
        maxDarkLuma: Double,
        @ViewBuilder content: () -> Content
    ) throws {
        let (lightRep, darkRep, roundtripRep) = try renderLiveFlip(
            size: size,
            snapshotName: name,
            snapshotDir: snapshotDir,
            content: content
        )
        let lightLuma = averageLuminance(of: lightRep)
        let darkLuma = averageLuminance(of: darkRep)
        let roundtripLuma = averageLuminance(of: roundtripRep)

        try assertCondition(
            lightLuma >= minLightLuma,
            "\(name): Light render average luminance \(String(format: "%.3f", lightLuma)) < \(minLightLuma) (forced dark scheme detected?)"
        )
        try assertCondition(
            darkLuma <= maxDarkLuma,
            "\(name): Dark render average luminance \(String(format: "%.3f", darkLuma)) > \(maxDarkLuma) (forced light scheme detected?)"
        )
        try assertCondition(
            lightLuma - darkLuma >= 0.22,
            "\(name): Light vs Dark separation too small (light=\(String(format: "%.3f", lightLuma)), dark=\(String(format: "%.3f", darkLuma)))"
        )
        try assertCondition(
            abs(lightLuma - roundtripLuma) < 0.03,
            "\(name): Real-time Dark -> Light flip did not restore Light appearance (initial=\(lightLuma), restored=\(roundtripLuma))"
        )
    }

    @MainActor
    private static func renderLiveFlip<Content: View>(
        size: NSSize,
        snapshotName: String,
        snapshotDir: URL?,
        @ViewBuilder content: () -> Content
    ) throws -> (NSBitmapImageRep, NSBitmapImageRep, NSBitmapImageRep) {
        guard let aqua = NSAppearance(named: .aqua),
              let darkAqua = NSAppearance(named: .darkAqua) else {
            throw failure("Missing NSAppearance")
        }

        let hostingView = NSHostingView(rootView: content())
        hostingView.frame = NSRect(origin: .zero, size: size)

        func capture(appearance: NSAppearance, suffix: String?) throws -> NSBitmapImageRep {
            hostingView.appearance = appearance
            hostingView.needsLayout = true
            hostingView.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.03))
            hostingView.layoutSubtreeIfNeeded()
            guard let rep = hostingView.bitmapImageRepForCachingDisplay(in: hostingView.bounds) else {
                throw failure("Failed to allocate bitmapImageRep for \(snapshotName)")
            }
            hostingView.cacheDisplay(in: hostingView.bounds, to: rep)
            if let snapshotDir, let suffix, let png = rep.representation(using: .png, properties: [:]) {
                try png.write(to: snapshotDir.appendingPathComponent("\(snapshotName)-\(suffix).png"))
            }
            return rep
        }

        let lightRep = try capture(appearance: aqua, suffix: "light")
        let darkRep = try capture(appearance: darkAqua, suffix: "dark")
        let roundtripRep = try capture(appearance: aqua, suffix: nil)
        return (lightRep, darkRep, roundtripRep)
    }

    private static func averageLuminance(of rep: NSBitmapImageRep, region: NSRect? = nil) -> Double {
        let width = rep.pixelsWide
        let height = rep.pixelsHigh
        guard width > 0, height > 0 else { return 0 }

        let sx = Double(width) / max(1, rep.size.width)
        let sy = Double(height) / max(1, rep.size.height)
        let bounds = region.map { NSRect(x: $0.minX*sx, y: $0.minY*sy, width: $0.width*sx, height: $0.height*sy) }
            ?? NSRect(x: 0, y: 0, width: width, height: height)
        let minX = max(0, Int(bounds.minX.rounded(.down)))
        let maxX = min(width - 1, Int(bounds.maxX.rounded(.up)))
        let minY = max(0, Int(bounds.minY.rounded(.down)))
        let maxY = min(height - 1, Int(bounds.maxY.rounded(.up)))
        guard maxX >= minX, maxY >= minY else { return 0 }

        let stepX = max(1, (maxX - minX) / 36)
        let stepY = max(1, (maxY - minY) / 36)

        var total = 0.0
        var count = 0
        var y = minY
        while y <= maxY {
            var x = minX
            while x <= maxX {
                if let c = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                    let sample = RGBASample(
                        r: Double(c.redComponent),
                        g: Double(c.greenComponent),
                        b: Double(c.blueComponent),
                        a: Double(c.alphaComponent)
                    )
                    total += sample.relativeLuminance
                    count += 1
                }
                x += stepX
            }
            y += stepY
        }
        return count > 0 ? total / Double(count) : 0
    }

    private static func resolveSRGB(_ color: Color, appearance: NSAppearance) throws -> RGBASample {
        var resolved: RGBASample?
        appearance.performAsCurrentDrawingAppearance {
            let nsColor = NSColor(color)
            if let srgb = nsColor.usingColorSpace(.sRGB) {
                resolved = RGBASample(
                    r: Double(srgb.redComponent),
                    g: Double(srgb.greenComponent),
                    b: Double(srgb.blueComponent),
                    a: Double(srgb.alphaComponent)
                )
            }
        }
        guard let resolved else {
            throw failure("Unable to convert color to sRGB under appearance \(appearance.name.rawValue)")
        }
        return resolved
    }

    private static func assertCondition(_ cond: Bool, _ message: String) throws {
        if !cond {
            throw failure(message)
        }
    }

    private static func failure(_ message: String) -> NSError {
        NSError(domain: "StudioDualAppearanceSelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
    }
}
