import CoreGraphics
import Foundation
import SwiftUI

enum StudioIdleSelfTests {
    private enum TestFailure: Error, LocalizedError {
        case failed(String)

        var errorDescription: String? {
            switch self {
            case .failed(let msg): return msg
            }
        }
    }

    private final class CounterBox: @unchecked Sendable {
        private let lock = NSLock()
        var permissionsCalls = 0
        var windowListCalls = 0
        var displayListCalls = 0
        var snapshotCalls = 0
        var nowUptime: TimeInterval = 100.0
        var permissions = StudioPermissionStatus(screenRecording: false, accessibility: false)
        var windows: [StudioWindowInfo] = []
        var displays: [StudioDisplayInfo] = []

        func incSnapshot() -> Int {
            lock.lock()
            defer { lock.unlock() }
            snapshotCalls += 1
            return snapshotCalls
        }

        func readSnapshotCount() -> Int {
            lock.lock()
            defer { lock.unlock() }
            return snapshotCalls
        }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw TestFailure.failed(message)
        }
    }

    private static func makeDummyCGImage() throws -> CGImage {
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: 8,
                height: 8,
                bitsPerComponent: 8,
                bytesPerRow: 32,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ),
              let img = ctx.makeImage() else {
            throw TestFailure.failed("Failed to create 8x8 CGImage for preview test")
        }
        return img
    }

    @MainActor
    static func runAll() async throws -> [String] {
        var passed: [String] = []

        try await testPreviewStoreIdleAndExplicitCapture()
        passed.append("preview_store_idle_suppresses_capture_until_explicit_request")

        try await testPreviewStoreBackgroundAndSelfRecordingGuard()
        passed.append("preview_store_background_cancel_and_self_recording_guard")

        try testViewModelIdleLifecycle()
        passed.append("view_model_idle_lifecycle_startup_foreground_background_menubar")

        try testSelfRecordingAndManualTargetSelection()
        passed.append("view_model_preserves_self_recording_and_manual_target_selection")

        try testAdaptivePaletteLightAndDarkDiffer()
        passed.append("adaptive_palette_light_and_dark_differ")

        try await testPreviewStoreRetryRecoversFromUnavailable()
        passed.append("preview_store_retry_recovers_from_unavailable")

        try testSelfRecordingClickObserverRouting()
        passed.append("self_recording_click_observer_routing")

        return passed
    }

    @MainActor
    private static func testPreviewStoreIdleAndExplicitCapture() async throws {
        let box = CounterBox()
        let stubImage = try makeDummyCGImage()
        let store = StudioRecordingPreviewStore { _, _ in
            _ = box.incSnapshot()
            return stubImage
        }

        let winTarget = StudioPreviewTarget.window(
            windowId: 101,
            pid: 99999,
            appName: "Safari",
            title: "Docs",
            bounds: StudioRectBox(x: 0, y: 0, w: 1200, h: 800)
        )
        let displayTarget = StudioPreviewTarget.display(
            displayId: 1,
            title: "Main Display",
            pixelWidth: 2560,
            pixelHeight: 1440,
            scaleFactor: 2.0,
            bounds: StudioRectBox(x: 0, y: 0, w: 1280, h: 720)
        )

        store.update(
            target: winTarget,
            hasPermission: true,
            showsCursor: true,
            isActive: true,
            isActivelyRecording: false,
            reduceMotion: false
        )
        try check(store.state == .standby, "Expected .standby on initial update without auto-capture")
        try check(store.latestImage == nil, "Expected nil latestImage before explicit preview")
        try check(box.readSnapshotCount() == 0, "Expected 0 screen captures on initial update")

        store.update(
            target: displayTarget,
            hasPermission: true,
            showsCursor: false,
            isActive: true,
            isActivelyRecording: false,
            reduceMotion: true
        )
        try check(store.state == .standby, "Expected .standby after target switch without auto-capture")
        try check(box.readSnapshotCount() == 0, "Expected 0 screen captures after target switch")

        store.requestPreview()
        for _ in 0..<40 where box.readSnapshotCount() == 0 || store.state == .loading {
            try await Task.sleep(for: .milliseconds(15))
        }
        try check(box.readSnapshotCount() == 1, "Expected exactly 1 capture after explicit requestPreview()")
        try check(store.state == .ready, "Expected .ready after one-shot snapshot completed")
        try check(store.latestImage != nil, "Expected latestImage to be populated after requestPreview()")

        // Toggling cursor/reduceMotion/active must not trigger extra captures
        store.update(
            target: displayTarget,
            hasPermission: true,
            showsCursor: true,
            isActive: false,
            isActivelyRecording: false,
            reduceMotion: false
        )
        store.update(
            target: displayTarget,
            hasPermission: true,
            showsCursor: true,
            isActive: true,
            isActivelyRecording: false,
            reduceMotion: false
        )
        try await Task.sleep(for: .milliseconds(40))
        try check(box.readSnapshotCount() == 1, "Expected capture count to remain 1 across option/active transitions")

        // Switching target clears stale snapshot and returns to standby without auto-capture
        store.update(
            target: winTarget,
            hasPermission: true,
            showsCursor: true,
            isActive: true,
            isActivelyRecording: false,
            reduceMotion: false
        )
        try check(store.state == .standby && store.latestImage == nil, "Target switch must clear image and reset to .standby")
        try check(box.readSnapshotCount() == 1, "Target switch must not auto-capture")
    }

    @MainActor
    private static func testPreviewStoreBackgroundAndSelfRecordingGuard() async throws {
        let box = CounterBox()
        let stubImage = try makeDummyCGImage()
        let store = StudioRecordingPreviewStore { _, _ in
            try await Task.sleep(for: .milliseconds(200))
            _ = box.incSnapshot()
            return stubImage
        }

        let selfPid = ProcessInfo.processInfo.processIdentifier
        let selfTarget = StudioPreviewTarget.window(
            windowId: 505,
            pid: selfPid,
            appName: "AgentScreenStudio",
            title: "Agent Screen Studio",
            bounds: StudioRectBox(x: 0, y: 0, w: 1280, h: 800)
        )

        store.update(
            target: selfTarget,
            hasPermission: true,
            showsCursor: true,
            isActive: true,
            isActivelyRecording: false,
            reduceMotion: false
        )
        store.requestPreview()
        try check(store.state == .loading, "Expected .loading immediately after requestPreview()")

        // Backgrounding before completion cancels task and restores .standby
        store.update(
            target: selfTarget,
            hasPermission: true,
            showsCursor: true,
            isActive: false,
            isActivelyRecording: false,
            reduceMotion: false
        )
        try check(store.state == .standby, "Background cancellation during loading must return to .standby")
        try await Task.sleep(for: .milliseconds(250))
        try check(box.readSnapshotCount() == 0, "Cancelled snapshot must not complete")

        // Self-capture while actively recording stays paused and ignores snapshot requests
        store.update(
            target: selfTarget,
            hasPermission: true,
            showsCursor: true,
            isActive: true,
            isActivelyRecording: true,
            reduceMotion: false
        )
        try check(store.state == .pausedSelfRecording && store.isPausedForSelfCapture, "Expected .pausedSelfRecording for self target")
        store.requestPreview()
        try await Task.sleep(for: .milliseconds(50))
        try check(box.readSnapshotCount() == 0, "Self-recording must not capture live preview snapshots")
    }

    @MainActor
    private static func testViewModelIdleLifecycle() throws {
        let box = CounterBox()
        let selfPid: Int32 = 4242
        let extWindow = StudioWindowInfo(
            windowId: 201,
            pid: 8001,
            appName: "Notes",
            bundleId: "com.apple.Notes",
            title: "Draft",
            bounds: StudioRectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )
        let mainDisplay = StudioDisplayInfo(
            displayId: 1,
            bounds: StudioRectBox(x: 0, y: 0, w: 1920, h: 1080),
            pixelWidth: 3840,
            pixelHeight: 2160,
            scaleFactor: 2.0,
            isMain: true,
            name: "Built-in"
        )
        box.windows = [extWindow]
        box.displays = [mainDisplay]

        let deps = StudioViewModelDependencies(
            checkPermissions: {
                box.permissionsCalls += 1
                return box.permissions
            },
            listWindows: {
                box.windowListCalls += 1
                return box.windows
            },
            listDisplays: {
                box.displayListCalls += 1
                return box.displays
            },
            uptime: { box.nowUptime },
            selfPid: { selfPid }
        )

        let vm = StudioViewModel(
            startControlServer: false,
            observeAppLifecycle: false,
            dependencies: deps
        )
        try check(box.windowListCalls == 0 && box.displayListCalls == 0, "Init must not enumerate windows/displays before UI or permission")

        vm.handleMainWindowAppear()
        vm.handleMenuBarAppear()
        try check(box.windowListCalls == 0 && box.displayListCalls == 0, "Unauthorized launch/menubar must not list windows")

        // User grants Screen Recording in System Settings and switches back to foreground
        box.permissions = StudioPermissionStatus(screenRecording: true, accessibility: false)
        vm.handleAppDidBecomeActive()
        try check(box.windowListCalls == 1 && box.displayListCalls == 1, "Granting permission on foreground return should load targets once")
        try check(vm.isAppActive && vm.isMainWindowVisible && vm.isMenuBarPresented, "Lifecycle flags must reflect active/visible/menubar")

        // Immediate duplicate appear within debounce window must not re-poll windows
        box.nowUptime += 0.3
        vm.handleMainWindowAppear()
        try check(box.windowListCalls == 1, "Coalesced appear within 1.5s must not re-list windows")

        // Backgrounding and returning on .sessions must not list windows
        vm.handleMenuBarDisappear()
        vm.handleAppDidResignActive()
        try check(!vm.isAppActive, "Resign active must set isAppActive = false")
        vm.selectedSection = .sessions
        vm.handleSectionChanged(to: .sessions)
        box.nowUptime += 10.0
        vm.handleAppDidBecomeActive()
        try check(box.windowListCalls == 1, "Returning to foreground on .sessions must not scan windows")

        // Settings check must not scan desktop windows
        vm.selectedSection = .environment
        vm.handleSectionChanged(to: .environment)
        vm.refreshEnvironmentAndPermissions()
        try check(box.windowListCalls == 1, "Settings refreshEnvironmentAndPermissions must not scan windows")

        // Returning to .recorder after cooldown loads targets once
        vm.selectedSection = .recorder
        vm.handleSectionChanged(to: .recorder)
        try check(box.windowListCalls == 2, "Switching back to .recorder after cooldown loads targets once")

        // Opening MenuBar after cooldown refreshes targets once
        box.nowUptime += 5.0
        vm.handleMenuBarAppear()
        try check(box.windowListCalls == 3 && vm.isMenuBarPresented, "Opening MenuBar after cooldown loads targets once")
    }

    @MainActor
    private static func testSelfRecordingAndManualTargetSelection() throws {
        let selfPid: Int32 = 4242
        let selfWin = StudioWindowInfo(
            windowId: 100,
            pid: selfPid,
            appName: "AgentScreenStudio",
            bundleId: "com.agentscreenstudio.app",
            title: "Agent Screen Studio",
            bounds: StudioRectBox(x: 0, y: 0, w: 1280, h: 800),
            isOnScreen: true,
            layer: 0
        )
        let extWin = StudioWindowInfo(
            windowId: 200,
            pid: 9000,
            appName: "Xcode",
            bundleId: "com.apple.dt.Xcode",
            title: "Project",
            bounds: StudioRectBox(x: 40, y: 40, w: 1200, h: 760),
            isOnScreen: true,
            layer: 0
        )

        let box = CounterBox()
        box.permissions = StudioPermissionStatus(screenRecording: true, accessibility: true)
        box.windows = [selfWin, extWin]

        let deps = StudioViewModelDependencies(
            checkPermissions: { box.permissions },
            listWindows: { box.windows },
            listDisplays: { [] },
            uptime: { box.nowUptime },
            selfPid: { selfPid }
        )

        let vm = StudioViewModel(
            startControlServer: false,
            observeAppLifecycle: false,
            dependencies: deps
        )
        vm.handleMainWindowAppear()

        try check(vm.windows.contains(where: { $0.pid == selfPid }), "Self window must remain selectable for self-recording")
        try check(vm.selectedWindow?.windowId == extWin.windowId, "Default window should prefer external window when present")

        // Manual self-target selection must stick across subsequent refreshes
        vm.selectedWindowId = selfWin.windowId
        try check(vm.selectedWindow?.windowId == selfWin.windowId, "Manual selection of self window must take effect")
        vm.refreshWindows()
        try check(vm.selectedWindow?.windowId == selfWin.windowId, "Manual self window selection must persist across refreshes")
    }

    private static func testAdaptivePaletteLightAndDarkDiffer() throws {
        let light = StudioAdaptivePalette(colorScheme: .light)
        let dark = StudioAdaptivePalette(colorScheme: .dark)
        try check(light.windowBackground != dark.windowBackground, "Light and dark window backgrounds must differ")
        try check(light.panelCard != dark.panelCard, "Light and dark panel cards must differ")
        try check(light.surfaceCard != dark.surfaceCard, "Light and dark surface cards must differ")
        try check(light.textPrimary != dark.textPrimary, "Light and dark primary text must differ")
        try check(light.stageGridBg != dark.stageGridBg, "Light and dark preview stage grid must differ")
    }

    @MainActor
    private static func testPreviewStoreRetryRecoversFromUnavailable() async throws {
        enum StubError: Error { case transient }
        let box = CounterBox()
        let stubImage = try makeDummyCGImage()
        let store = StudioRecordingPreviewStore { _, _ in
            let attempt = box.incSnapshot()
            if attempt == 1 {
                throw StubError.transient
            }
            return stubImage
        }

        let target = StudioPreviewTarget.window(
            windowId: 303,
            pid: 9001,
            appName: "Terminal",
            title: "zsh",
            bounds: StudioRectBox(x: 0, y: 0, w: 900, h: 600)
        )
        store.update(
            target: target,
            hasPermission: true,
            showsCursor: true,
            isActive: true,
            isActivelyRecording: false,
            reduceMotion: false
        )
        try check(store.state == .standby && box.readSnapshotCount() == 0, "Expected .standby with 0 calls")

        store.requestPreview()
        for _ in 0..<40 where box.readSnapshotCount() == 0 || store.state == .loading {
            try await Task.sleep(for: .milliseconds(15))
        }
        guard case .unavailable = store.state else {
            throw TestFailure.failed("Expected .unavailable on first failed one-shot capture")
        }
        try check(box.readSnapshotCount() == 1, "Failed capture must not retry automatically in a loop")

        store.retry()
        for _ in 0..<40 where box.readSnapshotCount() < 2 || store.state == .loading {
            try await Task.sleep(for: .milliseconds(15))
        }
        try check(box.readSnapshotCount() == 2 && store.state == .ready, "Explicit retry must capture once and transition to .ready")
    }

    private static func testSelfRecordingClickObserverRouting() throws {
        let selfPid: Int32 = 4242
        let selfWin = StudioWindowInfo(
            windowId: 100,
            pid: selfPid,
            appName: "AgentScreenStudio",
            bundleId: "com.agentscreenstudio.app",
            title: "Agent Screen Studio",
            bounds: StudioRectBox(x: 0, y: 0, w: 1280, h: 800),
            isOnScreen: true,
            layer: 0
        )
        let extWin = StudioWindowInfo(
            windowId: 200,
            pid: 9000,
            appName: "Xcode",
            bundleId: "com.apple.dt.Xcode",
            title: "Project",
            bounds: StudioRectBox(x: 40, y: 40, w: 1200, h: 760),
            isOnScreen: true,
            layer: 0
        )
        let display = StudioDisplayInfo(
            displayId: 1,
            bounds: StudioRectBox(x: 0, y: 0, w: 1920, h: 1080),
            pixelWidth: 3840,
            pixelHeight: 2160,
            scaleFactor: 2.0,
            isMain: true,
            name: "Built-in"
        )

        try check(
            ActiveCaptureSessionController.targetAllowsSelfClicks(.window(selfWin), selfPid: selfPid),
            "Self window target must enable local click observer for self-recording"
        )
        try check(
            !ActiveCaptureSessionController.targetAllowsSelfClicks(.window(extWin), selfPid: selfPid),
            "External window target must not attach local click observer"
        )
        try check(
            ActiveCaptureSessionController.targetAllowsSelfClicks(
                .display(display, excludeBundleIds: [], maxPixelWidth: 3840),
                selfPid: selfPid
            ),
            "Display target with excludeSelf=false must allow self clicks"
        )
        try check(
            !ActiveCaptureSessionController.targetAllowsSelfClicks(
                .display(display, excludeBundleIds: ["com.agentscreenstudio.app"], maxPixelWidth: 3840),
                selfPid: selfPid
            ),
            "Display target excluding Studio bundle id must exclude self clicks"
        )
    }
}
