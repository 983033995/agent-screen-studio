import AppKit
import CoreGraphics
import Foundation
import ImageIO

private struct AppSelfTestCaseResult: Encodable {
    let name: String
    let passed: Bool
    let detail: String?
}

private struct AppSelfTestReport: Encodable {
    let ok: Bool
    let passed: Int
    let failed: Int
    let tests: [AppSelfTestCaseResult]
}

enum AppSelfTest {
    @MainActor
    static func run() async -> Int32 {
        let cases: [(String, () throws -> Void)] = [
            ("click_focus_mapper_normalizes_and_clamps_bounds", testClickFocusMapper),
            ("display_click_focus_mapper_handles_negative_secondary_display", testDisplayClickFocusMapper),
            ("region_picker_reverse_drag_and_secondary_display_bridge", testRegionPickerBridge),
            ("session_loader_reads_manifest_events_and_plan", testSessionLoader),
            ("zoom_segment_decodes_points_and_legacy_keyframes", testZoomSegmentDecoding),
            ("session_loader_reads_display_manifest_points_and_timeline_project", testDisplaySessionAndTimelineLoader),
            ("export_and_record_bridge_arguments_align_v2_cli_flags", testBridgeArguments),
            ("webcam_layout_persists_export_contract", testWebcamLayoutPersistence),
            ("webcam_preview_reads_fresh_frames_and_cleans_private_directory", testWebcamPreviewFeedLifecycle),
            ("webcam_preview_safety_warning_hides_and_locks_panel_until_next_session", testWebcamPreviewSafetySuppression),
            ("programmatic_webcam_requires_explicit_camera_device", testProgrammaticWebcamSelection),
            ("clip_draft_persists_ordered_ranges_without_changing_source", testClipDraft),
            ("clip_scrubbing_coalesces_and_preserves_the_final_seek", testClipScrub),
            ("runtime_path_resolver_prefers_environment_overrides", testRuntimePathResolver),
            ("mcp_config_uses_moved_bundle_local_tools_and_escaped_paths", testMcpConfig),
            ("icon_generator_writes_valid_png_iconset", testIconGenerator),
            ("live_dual_appearance_and_contrast", StudioDualAppearanceSelfTest.runAllChecks),
            ("camera_editor_mutation_undo_preview_and_persistence", StudioCameraPlanEditorSelfTests.run),
            ("local_control_server_roundtrips_authenticated_http_json", testLocalControlServer),
        ] + StudioClipEditroomSelfTests.runAllSyncCases()

        var results: [AppSelfTestCaseResult] = []
        var failed = 0

        for (name, fn) in cases {
            do {
                try fn()
                results.append(AppSelfTestCaseResult(name: name, passed: true, detail: nil))
            } catch {
                failed += 1
                results.append(AppSelfTestCaseResult(name: name, passed: false, detail: error.localizedDescription))
            }
        }

        do {
            let names = try await StudioIdleSelfTests.runAll()
            results += names.map { AppSelfTestCaseResult(name: $0, passed: true, detail: nil) }
        } catch {
            failed += 1
            results.append(AppSelfTestCaseResult(name: "idle_capture_lifecycle", passed: false, detail: error.localizedDescription))
        }

        for (name, fn) in StudioClipEditroomSelfTests.runAllAsyncCases() {
            do { try await fn(); results.append(.init(name: name, passed: true, detail: nil)) }
            catch { failed += 1; results.append(.init(name: name, passed: false, detail: error.localizedDescription)) }
        }
        let report = AppSelfTestReport(
            ok: failed == 0,
            passed: results.count - failed,
            failed: failed,
            tests: results
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        if let data = try? encoder.encode(report),
           let json = String(data: data, encoding: .utf8) {
            Swift.print(json)
        }
        return failed == 0 ? 0 : 1
    }

    private static func assertCondition(_ cond: Bool, _ msg: String) throws {
        if !cond {
            throw NSError(domain: "AppSelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: msg])
        }
    }

    @MainActor
    private static func testRegionPickerBridge() throws {
        let display = StudioDisplayInfo(displayId: 17, bounds: .init(x: -1200, y: -300, w: 1200, h: 800),
                                       pixelWidth: 2400, pixelHeight: 1600, scaleFactor: 2, isMain: false, name: nil)
        let crop = StudioRegionPicker.selection(from: .init(x: 480, y: 260), to: .init(x: -20, y: 80),
                                               in: .init(x: 0, y: 0, width: 1200, height: 800))
        let args = ActiveCaptureSessionController.buildRecordArguments(
            target: .display(display, excludeBundleIds: [], maxPixelWidth: 3840, region: crop),
            outDir: URL(fileURLWithPath: "/unused"), fps: 30, hideCursor: false)
        try assertCondition(!args.contains("--camera-device"), "Camera capture must remain off by default")
        let withCamera = ActiveCaptureSessionController.buildRecordArguments(
            target: .display(display, excludeBundleIds: [], maxPixelWidth: 3840, region: crop),
            outDir: URL(fileURLWithPath: "/unused"), fps: 30, hideCursor: false,
            cameraDeviceID: "synthetic-camera-id")
        try assertCondition(withCamera.contains("--camera-device") && withCamera.contains("synthetic-camera-id"),
                            "Explicitly selected camera must reach the capture process")
        let previewDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AgentScreenStudio-camera-preview-\(UUID().uuidString)", isDirectory: true)
        let withCameraPreview = ActiveCaptureSessionController.buildRecordArguments(
            target: .display(display, excludeBundleIds: [], maxPixelWidth: 3840, region: crop),
            outDir: URL(fileURLWithPath: "/unused"), fps: 60, hideCursor: true,
            cameraDeviceID: "synthetic-camera-id", cameraPreviewDirectory: previewDir
        )
        try assertCondition(
            zip(withCameraPreview, withCameraPreview.dropFirst())
                .contains { $0 == StudioCameraPreviewCLIContract.previewDirectoryArgument && $1 == previewDir.path },
            "An explicitly selected desktop camera must receive only its private preview directory"
        )
        let bounds = ActiveCaptureSessionController.effectiveCaptureBounds(for: display, region: crop)
        try assertCondition(args.contains("--region") && args.contains("0,80,480,180"), "Reverse drag must clip to the starting screen")
        try assertCondition(bounds == .init(x: -1200, y: -220, w: 480, h: 180), "Click coordinates must use cropped global bounds")
    }

    private static func testClickFocusMapper() throws {
        let win = StudioRectBox(x: 100, y: 200, w: 1000, h: 600)

        // Outside click returns nil
        try assertCondition(
            ClickFocusMapper.mapClickToFocus(quartzPoint: CGPoint(x: 99, y: 300), windowBounds: win) == nil,
            "Click left of window must return nil"
        )
        try assertCondition(
            ClickFocusMapper.mapClickToFocus(quartzPoint: CGPoint(x: 500, y: 801), windowBounds: win) == nil,
            "Click below window must return nil"
        )

        // Corner click clamps bbox inside [0, 1]
        guard let corner = ClickFocusMapper.mapClickToFocus(
            quartzPoint: CGPoint(x: 105, y: 205),
            windowBounds: win
        ) else {
            throw NSError(domain: "AppSelfTest", code: 2, userInfo: [NSLocalizedDescriptionKey: "Corner click unexpectedly returned nil"])
        }
        try assertCondition(corner.cursor.x >= 0 && corner.cursor.x <= 1, "Normalized cursor x out of [0,1]")
        try assertCondition(corner.bbox.x >= 0 && corner.bbox.y >= 0, "Corner bbox x/y became negative")
        try assertCondition(
            corner.bbox.x + corner.bbox.w <= 1.0001 && corner.bbox.y + corner.bbox.h <= 1.0001,
            "Corner bbox exceeds [0, 1]"
        )

        // AX element refinement preserves normalized box inside [0, 1]
        guard let refined = ClickFocusMapper.mapClickToFocus(
            quartzPoint: CGPoint(x: 600, y: 500),
            windowBounds: win,
            elementBounds: StudioRectBox(x: 520, y: 450, w: 200, h: 100)
        ) else {
            throw NSError(domain: "AppSelfTest", code: 3, userInfo: [NSLocalizedDescriptionKey: "AX refined click unexpectedly returned nil"])
        }
        try assertCondition(abs(refined.cursor.x - 0.5) < 0.001, "Expected center x == 0.5")
        try assertCondition(abs(refined.bbox.w - 0.2) < 0.01, "Expected AX refined width ~0.2")
    }

    private static func testWebcamLayoutPersistence() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("webcam-layout-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let layout = StudioWebcamLayout(schemaVersion: 1, size: 0.37, cornerRadius: 0.25, position: .topLeft, shape: .circle)
        try layout.save(to: root)
        guard let loaded = StudioWebcamLayout.load(from: root) else {
            throw NSError(domain: "AppSelfTest", code: 4, userInfo: [NSLocalizedDescriptionKey: "Persisted webcam layout did not load"])
        }
        try assertCondition(loaded == layout, "Camera layout JSON must roundtrip size, corner radius, position, and shape")
        let data = try Data(contentsOf: root.appendingPathComponent("camera-layout.json"))
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        try assertCondition(object?["schemaVersion"] as? Int == 1 && object?["position"] as? String == "topLeft"
                            && object?["shape"] as? String == "circle",
                            "Camera layout must use the shared v1 manifest keys")

        let legacy = #"{"schemaVersion":1,"size":0.25,"cornerRadius":0.15,"position":"bottomRight"}"#
        let decodedLegacy = try JSONDecoder().decode(StudioWebcamLayout.self, from: Data(legacy.utf8))
        try assertCondition(decodedLegacy.shape == .roundedRect,
                            "Legacy camera layouts without shape must remain rounded rectangles")
    }

    @MainActor
    private static func testWebcamPreviewFeedLifecycle() throws {
        let feed = StudioCameraLivePreviewFeed()
        let directory = try feed.start()
        defer { feed.stop() }
        let expectedRoot = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true).standardizedFileURL
        try assertCondition(directory.deletingLastPathComponent().standardizedFileURL == expectedRoot &&
                            directory.lastPathComponent.hasPrefix("AgentScreenStudio-camera-preview-"),
                            "Preview directory must use the capture publisher's temporary root and stable name prefix")
        let permissions = try FileManager.default.attributesOfItem(atPath: directory.path)
        try assertCondition((permissions[.posixPermissions] as? NSNumber)?.intValue == 0o700,
                            "Live preview directory must be private to this user")

        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: nil, width: 24, height: 16, bitsPerComponent: 8, bytesPerRow: 96,
                                      space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue),
              let image = context.makeImage() else {
            throw NSError(domain: "AppSelfTest", code: 7, userInfo: [NSLocalizedDescriptionKey: "Could not create preview fixture"])
        }
        let imageData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(imageData, "public.jpeg" as CFString, 1, nil) else {
            throw NSError(domain: "AppSelfTest", code: 8, userInfo: [NSLocalizedDescriptionKey: "Could not encode preview fixture"])
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw NSError(domain: "AppSelfTest", code: 9, userInfo: [NSLocalizedDescriptionKey: "Could not finalize preview fixture"])
        }
        let frameURL = directory.appendingPathComponent(StudioCameraLivePreviewFeed.latestImageName)
        try (imageData as Data).write(to: frameURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: frameURL.path)
        feed.pollLatestFrame()
        try assertCondition(feed.image != nil && feed.status == "摄像头实时画面",
                            "A fresh latest JPEG must appear in the live preview")

        let staleDate = Date(timeIntervalSinceNow: -StudioCameraLivePreviewFeed.maximumFrameAge - 1)
        try FileManager.default.setAttributes([.modificationDate: staleDate], ofItemAtPath: frameURL.path)
        feed.pollLatestFrame()
        try assertCondition(feed.image == nil && feed.status == "摄像头画面未更新",
                            "A stale file must not be displayed as live video")

        try (imageData as Data).write(to: frameURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: frameURL.path)
        feed.pollLatestFrame()
        try assertCondition(feed.image != nil && feed.status == "摄像头实时画面",
                            "A new frame must restore preview after the producer recovers")
        feed.receiveCameraWarning("摄像头暂时中断", interrupted: true)
        try assertCondition(feed.image == nil && feed.status == "摄像头暂时中断",
                            "An interruption must immediately clear the last frame")
        try (imageData as Data).write(to: frameURL, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: frameURL.path)
        feed.pollLatestFrame()
        try assertCondition(feed.image == nil && feed.status == "摄像头暂时中断",
                            "A late fresh-looking file must not revive preview before the capture recovers")
        feed.receiveCameraWarning("摄像头画面已恢复", interrupted: false)
        try assertCondition(feed.image == nil,
                            "The previous JPEG must remain hidden until a frame written after recovery arrives")
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: 0.1)],
            ofItemAtPath: frameURL.path
        )
        feed.pollLatestFrame()
        try assertCondition(feed.image != nil,
                            "The camera resumed event must allow fresh frames to appear again")
        feed.receivePreviewWarning("摄像头预览因安全过滤未能确认而关闭。")
        try assertCondition(feed.image == nil && feed.isDisabled && feed.status.contains("预览"),
                            "A preview safety warning must disable preview without reusing the old frame")
        let previewPath = directory.path
        feed.stop()
        try assertCondition(!feed.isActive && feed.image == nil && !FileManager.default.fileExists(atPath: previewPath),
                            "Stopping preview must clear UI state and remove its private directory")

        let cliFeed = StudioCameraLivePreviewFeed()
        let cliDirectory = try cliFeed.start()
        defer { cliFeed.stop() }
        guard let agentCaptureURL = RuntimePathResolver.resolve().agentCaptureURL else {
            throw NSError(domain: "AppSelfTest", code: 10,
                          userInfo: [NSLocalizedDescriptionKey: "Packaged agent-capture is required to validate the preview directory contract"])
        }
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = agentCaptureURL
        process.arguments = [
            "record", "--window-id", String(UInt32.max),
            "--out", FileManager.default.temporaryDirectory.appendingPathComponent("preview-contract-no-session").path,
            "--fps", "30", "--hide-cursor", "true",
            "--camera-device", "synthetic-camera-not-opened",
            StudioCameraPreviewCLIContract.previewDirectoryArgument, cliDirectory.path
        ]
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let cliOutput = stdout.fileHandleForReading.readDataToEndOfFile()
        let cliError = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let cliReply = String(decoding: cliOutput + cliError, as: UTF8.self)
        try assertCondition(process.terminationStatus != 0 && cliReply.contains("Window \(UInt32.max) not found"),
                            "The packaged CLI must accept the app's private preview directory and stop at the deliberately missing window")
        try assertCondition(!cliReply.contains("--camera-preview-dir must"),
                            "The packaged CLI rejected the preview directory before the no-capture window guard")
    }

    @MainActor
    private static func testWebcamPreviewSafetySuppression() throws {
        let dependencies = StudioViewModelDependencies(
            checkPermissions: { StudioPermissionStatus(screenRecording: false, accessibility: false) },
            listWindows: { [] },
            listDisplays: { [] },
            uptime: { 0 },
            selfPid: { getpid() }
        )
        let model = StudioViewModel(startControlServer: false, observeAppLifecycle: false, dependencies: dependencies)
        defer { model.stopWebcamLivePreview() }

        _ = try model.prepareWebcamLivePreview()
        try assertCondition(model.isWebcamPreviewWindowVisible,
                            "The production preview preparation must show its identifiable panel before capture starts")
        try assertCondition(!model.canReopenWebcamPreviewWindow,
                            "The reopen control is unnecessary while the preview panel is visible")

        model.handleCameraPreviewWarning("为避免摄像头预览窗进入录屏，实时预览已关闭。")
        try assertCondition(model.webcamPreviewFeed.isDisabled && !model.isWebcamPreviewWindowVisible,
                            "A production preview safety warning must disable its feed and immediately order out the panel")
        try assertCondition(!model.canReopenWebcamPreviewWindow,
                            "The menu bar must not offer a way to re-show an unsafe preview panel")
        model.showWebcamPreviewWindow()
        try assertCondition(!model.isWebcamPreviewWindowVisible,
                            "The recorder's show-preview action must remain blocked for the current recording")

        _ = try model.prepareWebcamLivePreview()
        try assertCondition(model.isWebcamPreviewWindowVisible && !model.webcamPreviewFeed.isDisabled,
                            "Preparing the next recording must clear the prior safety lock and show a fresh preview")
    }

    private static func testProgrammaticWebcamSelection() throws {
        let inheritedGUISelection = StudioWebcamCaptureSelection.resolve(
            isProgrammatic: true, requestedProgrammaticDeviceID: nil,
            guiEnabled: true, guiSelectedDeviceID: "gui-camera")
        try assertCondition(inheritedGUISelection == nil, "Loopback recording must never inherit the GUI camera selection")
        let explicit = StudioWebcamCaptureSelection.resolve(
            isProgrammatic: true, requestedProgrammaticDeviceID: "api-camera",
            guiEnabled: false, guiSelectedDeviceID: nil)
        try assertCondition(explicit == "api-camera", "Programmatic recording must accept its explicit camera device ID")
        let gui = StudioWebcamCaptureSelection.resolve(
            isProgrammatic: false, requestedProgrammaticDeviceID: nil,
            guiEnabled: true, guiSelectedDeviceID: "gui-camera")
        try assertCondition(gui == "gui-camera", "GUI camera opt-in must use its selected device")
    }

    private static func testSessionLoader() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("ass-app-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let sessionDir = tmpRoot.appendingPathComponent("sess_unit_1", isDirectory: true)
        let mediaDir = sessionDir.appendingPathComponent("media", isDirectory: true)
        try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        let manifestJSON = """
        {
          "schemaVersion": 1,
          "sessionId": "sess_unit_1",
          "createdAt": "2026-11-29T10:00:00Z",
          "anchorHostTimeNs": 1000000,
          "durationMs": 2000,
          "fps": 60,
          "sourceWidth": 1280,
          "sourceHeight": 720,
          "scaleFactor": 2,
          "window": {
            "windowId": 42,
            "pid": 999,
            "appName": "DemoApp",
            "bundleId": "com.example.DemoApp",
            "title": "Main",
            "bounds": { "x": 10, "y": 20, "w": 640, "h": 360 },
            "isOnScreen": true,
            "layer": 0
          },
          "showsCursor": false,
          "mediaPath": "media/screen.mov",
          "eventsPath": "events.jsonl"
        }
        """
        try manifestJSON.data(using: .utf8)!.write(to: sessionDir.appendingPathComponent("manifest.json"))
        try Data("stub-mov".utf8).write(to: mediaDir.appendingPathComponent("screen.mov"))
        try Data("stub-mp4".utf8).write(to: sessionDir.appendingPathComponent("screen-edited.mp4"))
        try Data("{\"seq\":1,\"phase\":\"mark\",\"geometryEpoch\":1,\"space\":\"window_norm\"}\n{\"seq\":2,\"phase\":\"mark\",\"geometryEpoch\":1,\"space\":\"window_norm\"}\n".utf8).write(to: sessionDir.appendingPathComponent("events.jsonl"))

        let planJSON = """
        {
          "schemaVersion": 1,
          "sessionId": "sess_unit_1",
          "durationMs": 2000,
          "zoomSegments": [
            {
              "id": "seg_1",
              "startMs": 200,
              "endMs": 1400,
              "reason": "Click CTA",
              "keyframes": [
                { "tMs": 200, "x": 0.5, "y": 0.5, "scale": 1.0, "easing": "easeInOutCubic" },
                { "tMs": 600, "x": 0.3, "y": 0.4, "scale": 1.8, "easing": "easeInOutCubic" }
              ]
            }
          ]
        }
        """
        try planJSON.data(using: .utf8)!.write(to: sessionDir.appendingPathComponent("camera_plan.json"))

        let loaded = StudioSessionLoader.loadSessions(in: tmpRoot)
        try assertCondition(loaded.count == 1, "Expected 1 loaded session")
        try assertCondition(loaded[0].sessionId == "sess_unit_1", "Session ID mismatch")
        try assertCondition(loaded[0].eventCount == 2, "Expected 2 events")
        try assertCondition(loaded[0].zoomSegmentCount == 1, "Expected 1 zoom segment")
        try assertCondition(!loaded[0].missingRequestedCameraTrack, "A screen-only session must not show a missing camera warning")
        try StudioWebcamLayout.standard.save(to: sessionDir)
        try assertCondition(StudioSessionLoader.loadSingleSession(at: sessionDir)?.missingRequestedCameraTrack == true,
                            "A requested camera with no saved track should stay visible on reopening the session")
        try assertCondition(loaded[0].preferredPlaybackURL?.lastPathComponent == "screen-edited.mp4", "Expected edited MP4 as preferred playback")
    }

    private static func testRuntimePathResolver() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("ass-resolver-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let fakeScript = tmpDir.appendingPathComponent("export-session.js")
        try Data("// stub".utf8).write(to: fakeScript)

        let customSessions = tmpDir.appendingPathComponent("my-sessions", isDirectory: true)
        let suiteName = "ass.selftest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let resolved = RuntimePathResolver.resolve(
            environment: [
                "EXPORT_SESSION_SCRIPT": fakeScript.path,
                "SESSIONS_DIR": customSessions.path,
            ],
            defaults: defaults,
            fileManager: fm
        )
        try assertCondition(resolved.exportScriptURL?.standardizedFileURL == fakeScript.standardizedFileURL, "Env export script override failed")
        try assertCondition(resolved.sessionsRootURL.standardizedFileURL == customSessions.standardizedFileURL, "Env SESSIONS_DIR override failed")
    }

    private static func testMcpConfig() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("ass-mcp-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: root) }
        let app = root.appendingPathComponent("Moved Studio.app", isDirectory: true)
        let contents = app.appendingPathComponent("Contents", isDirectory: true)
        let entry = contents.appendingPathComponent("Resources/pipeline/mcp/index.js")
        let capture = contents.appendingPathComponent("Helpers/agent-capture")
        let bin = contents.appendingPathComponent("Helpers", isDirectory: true)
        let node = bin.appendingPathComponent("node")
        let ffmpeg = bin.appendingPathComponent("ffmpeg")
        for file in [entry, capture, node, ffmpeg] {
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("test".utf8).write(to: file)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleIdentifier": "test.studio.moved",
            "CFBundlePackageType": "APPL", "ASSMcpEntryPath": "/stale/build-machine/index.js"],
            format: .xml, options: 0)
        try plist.write(to: contents.appendingPathComponent("Info.plist"))
        guard let bundle = Bundle(url: app) else {
            throw NSError(domain: "AppSelfTest", code: 1, userInfo: [NSLocalizedDescriptionKey: "Cannot open relocated bundle"])
        }
        let sessions = root.appendingPathComponent("录制 \"片段\"", isDirectory: true)
        let suite = "ass.selftest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(sessions.path, forKey: RuntimePathResolver.sessionsDirDefaultsKey)
        let paths = RuntimePathResolver.resolve(bundle: bundle, environment: ["PATH": "/usr/bin:/bin"], defaults: defaults)
        let json = try StudioMCPConfiguration.json(for: paths)
        let object = try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]
        let servers = object?["mcpServers"] as? [String: [String: Any]]
        let server = servers?["agent-screen-studio"]
        try assertCondition(server?["command"] as? String == node.standardizedFileURL.path, "MCP must use the resolved Node executable")
        try assertCondition(server?["args"] as? [String] == [entry.standardizedFileURL.path], "MCP must use the relocated bundle")
        try assertCondition(server?["env"] as? [String: String] == [
            "AGENT_CAPTURE_BIN": capture.standardizedFileURL.path,
            "SESSIONS_DIR": sessions.path,
            "FFMPEG_BIN": ffmpeg.standardizedFileURL.path,
        ], "MCP config must preserve escaped paths and local settings")

        try fm.removeItem(at: entry)
        let incomplete = RuntimePathResolver.resolve(bundle: bundle, environment: ["PATH": "/usr/bin:/bin"], defaults: defaults)
        try assertCondition(incomplete.mcpEntryURL == nil, "A missing bundled service must not fall back to a stale build machine path")
        do {
            _ = try StudioMCPConfiguration.json(for: incomplete)
            try assertCondition(false, "Incomplete bundle must not produce a copyable JSON config")
        } catch {
            try assertCondition(error.localizedDescription.contains("包内 MCP 服务"), "Missing bundle error must identify the component")
        }
    }

    private static func testIconGenerator() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("ass-icon-\(UUID().uuidString).iconset", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        try AppIconGenerator.generateIconset(at: tmpDir)
        let sample = tmpDir.appendingPathComponent("icon_512x512@2x.png")
        try assertCondition(fm.fileExists(atPath: sample.path), "Missing 1024px PNG icon")
        let bytes = try Data(contentsOf: sample)
        let pngHeader = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])
        try assertCondition(bytes.prefix(8) == pngHeader, "Generated icon is not a valid PNG")
    }

    private static func testLocalControlServer() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("ass-ctrl-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)

        let descURL = tmpDir.appendingPathComponent("control.json")
        let server = LocalControlServer(descriptorPaths: [descURL]) { req in
            struct Echo: Encodable {
                let ok: Bool
                let method: String
                let path: String
            }
            return .json(Echo(ok: true, method: req.method, path: req.path))
        }
        defer { server.stop() }

        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            var finished = false
            var error: Error?
            var port: UInt16?
            var unauthCode: Int = 0
            var authCode: Int = 0
            var authBody: String = ""

            func markFinished() {
                lock.lock()
                finished = true
                lock.unlock()
            }

            func isFinished() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                return finished
            }
        }
        let box = Box()

        Task.detached {
            defer { box.markFinished() }
            guard let port = await server.start(preferredPort: nil) else {
                box.error = NSError(domain: "AppSelfTest", code: 10, userInfo: [NSLocalizedDescriptionKey: "Control server failed to bind ephemeral loopback port"])
                return
            }
            box.port = port

            do {
                let url = URL(string: "http://127.0.0.1:\(port)/v1/status")!
                let (_, unauthResp) = try await URLSession.shared.data(for: URLRequest(url: url))
                box.unauthCode = (unauthResp as? HTTPURLResponse)?.statusCode ?? 0

                var authedReq = URLRequest(url: url)
                authedReq.setValue("Bearer \(server.token)", forHTTPHeaderField: "Authorization")
                let (data, authResp) = try await URLSession.shared.data(for: authedReq)
                box.authCode = (authResp as? HTTPURLResponse)?.statusCode ?? 0
                box.authBody = String(data: data, encoding: .utf8) ?? ""
            } catch {
                box.error = error
            }
        }

        let deadline = Date().addingTimeInterval(10.0)
        while !box.isFinished() && Date() < deadline {
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02))
        }
        if !box.isFinished() {
            throw NSError(domain: "AppSelfTest", code: 11, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for control server HTTP round-trip"])
        }
        if let err = box.error {
            throw err
        }
        try assertCondition(box.unauthCode == 401, "Expected 401 for unauthenticated request, got \(box.unauthCode)")
        try assertCondition(box.authCode == 200, "Expected 200 for authenticated request, got \(box.authCode)")
        try assertCondition(box.authBody.contains("\"ok\":true"), "Expected ok:true in JSON body, got \(box.authBody)")
        try assertCondition(fm.fileExists(atPath: descURL.path), "Expected control descriptor file to be written")
    }

    private static func testDisplayClickFocusMapper() throws {
        let secondaryDisplay = StudioRectBox(x: -1920, y: 27, w: 1920, h: 1080)
        try assertCondition(
            ClickFocusMapper.mapClickToFocus(quartzPoint: CGPoint(x: 10, y: 500), windowBounds: secondaryDisplay) == nil,
            "Click outside negative secondary display must return nil"
        )
        guard let mapped = ClickFocusMapper.mapClickToFocus(
            quartzPoint: CGPoint(x: -960, y: 567),
            windowBounds: secondaryDisplay
        ) else {
            throw NSError(domain: "AppSelfTest", code: 20, userInfo: [NSLocalizedDescriptionKey: "Center click on secondary display returned nil"])
        }
        try assertCondition(abs(mapped.cursor.x - 0.5) < 0.001, "Expected normalized x == 0.5 on negative display")
        try assertCondition(abs(mapped.cursor.y - 0.5) < 0.001, "Expected normalized y == 0.5 on negative display")
        try assertCondition(mapped.bbox.x >= 0 && mapped.bbox.y >= 0 && mapped.bbox.x + mapped.bbox.w <= 1.0001, "Mapped bbox out of [0,1]")
    }

    private static func testZoomSegmentDecoding() throws {
        let pointsJSON = """
        {
          "id": "zoom_1",
          "startMs": 100,
          "endMs": 1500,
          "reason": "Click Button",
          "points": [
            { "tMs": 100, "x": 0.5, "y": 0.5, "scale": 1.0, "easing": "easeInOutCubic" },
            { "tMs": 450, "x": 0.3, "y": 0.4, "scale": 2.1, "easing": "easeOutExpo" }
          ]
        }
        """
        let decodedPoints = try JSONDecoder().decode(StudioZoomSegment.self, from: Data(pointsJSON.utf8))
        try assertCondition(decodedPoints.points.count == 2, "Expected 2 decoded points")
        try assertCondition(abs(decodedPoints.peakScale - 2.1) < 0.001, "Expected peakScale == 2.1")

        let legacyJSON = """
        {
          "id": "seg_legacy",
          "startMs": 0,
          "endMs": 800,
          "keyframes": [
            { "tMs": 0, "x": 0.5, "y": 0.5, "scale": 1.75, "easing": "spring" }
          ]
        }
        """
        let decodedLegacy = try JSONDecoder().decode(StudioZoomSegment.self, from: Data(legacyJSON.utf8))
        try assertCondition(decodedLegacy.points.count == 1 && abs(decodedLegacy.peakScale - 1.75) < 0.001, "Legacy keyframes fallback failed")
    }

    private static func testDisplaySessionAndTimelineLoader() throws {
        let fm = FileManager.default
        let tmpRoot = fm.temporaryDirectory.appendingPathComponent("ass-v2-loader-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpRoot) }

        let sessionDir = tmpRoot.appendingPathComponent("sess_disp_v2", isDirectory: true)
        let mediaDir = sessionDir.appendingPathComponent("media", isDirectory: true)
        try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)

        let manifestJSON = """
        {
          "schemaVersion": 1,
          "sessionId": "sess_disp_v2",
          "createdAt": "2026-11-30T10:00:00Z",
          "anchorHostTimeNs": 1000000,
          "durationMs": 8000,
          "durationUs": 8000000,
          "fps": 60,
          "sourceWidth": 3840,
          "sourceHeight": 2160,
          "scaleFactor": 1.5,
          "captureMode": "display",
          "display": {
            "displayId": 3,
            "bounds": { "x": -1920, "y": 27, "w": 2560, "h": 1440 },
            "pixelWidth": 5120,
            "pixelHeight": 2880,
            "scaleFactor": 2.0,
            "isMain": false,
            "name": "Studio Display"
          },
          "excludedBundleIds": ["com.agentscreenstudio.app"],
          "window": {
            "windowId": 0,
            "pid": 0,
            "appName": "Display 3",
            "title": "Studio Display",
            "bounds": { "x": -1920, "y": 27, "w": 2560, "h": 1440 },
            "isOnScreen": true,
            "layer": 0
          },
          "showsCursor": false,
          "mediaPath": "media/screen.mov",
          "eventsPath": "events.jsonl"
        }
        """
        try manifestJSON.data(using: .utf8)!.write(to: sessionDir.appendingPathComponent("manifest.json"))
        try Data("stub-mov".utf8).write(to: mediaDir.appendingPathComponent("screen.mov"))
        try Data("{\"seq\":1}\n".utf8).write(to: sessionDir.appendingPathComponent("events.jsonl"))

        let planJSON = """
        {
          "schemaVersion": 1,
          "sessionId": "sess_disp_v2",
          "durationMs": 8000,
          "zoomSegments": [
            {
              "id": "zoom_1",
              "startMs": 500,
              "endMs": 2500,
              "reason": "应用切换: Xcode",
              "points": [
                { "tMs": 500, "x": 0.5, "y": 0.5, "scale": 1.0, "easing": "easeInOutCubic" },
                { "tMs": 800, "x": 0.4, "y": 0.4, "scale": 1.9, "easing": "easeOutExpo" }
              ]
            }
          ]
        }
        """
        try planJSON.data(using: .utf8)!.write(to: sessionDir.appendingPathComponent("camera_plan.json"))

        let timelineJSON = """
        {
          "schemaVersion": 1,
          "sessionId": "sess_disp_v2",
          "source": { "durationMs": 8000, "fps": 60 },
          "clips": [
            { "id": "c1", "sourceStartMs": 400, "sourceEndMs": 3000, "speed": 1.0, "reason": "active" },
            { "id": "c2", "sourceStartMs": 3000, "sourceEndMs": 7000, "speed": 2.0, "reason": "idle_speedup" }
          ],
          "outputDurationMs": 4600
        }
        """
        try timelineJSON.data(using: .utf8)!.write(to: sessionDir.appendingPathComponent("timeline-project.json"))

        guard let summary = StudioSessionLoader.loadSingleSession(at: sessionDir) else {
            throw NSError(domain: "AppSelfTest", code: 21, userInfo: [NSLocalizedDescriptionKey: "Failed to load display session"])
        }
        try assertCondition(summary.isDisplayCapture, "Expected isDisplayCapture == true")
        try assertCondition(summary.manifest.display?.displayId == 3, "Expected displayId == 3")
        try assertCondition(summary.zoomSegmentCount == 1, "Expected 1 zoom segment decoded via 'points'")
        try assertCondition(summary.timelineProject?.clips.count == 2, "Expected 2 timeline clips")
        try assertCondition(summary.timelineProject?.outputDurationMs == 4600, "Expected outputDurationMs == 4600")

        // Also test microsecond-based timeline-project.json format
        let usTimelineJSON = """
        {
          "schemaVersion": 1,
          "sessionId": "sess_disp_v2",
          "sourceDurationUs": 8000000,
          "clips": [
            { "sourceStartUs": 500000, "sourceEndUs": 2500000, "speed": 1.0 },
            { "sourceStartUs": 2500000, "sourceEndUs": 6500000, "speed": 2.0 }
          ]
        }
        """
        let decodedUs = try JSONDecoder().decode(StudioTimelineProject.self, from: Data(usTimelineJSON.utf8))
        try assertCondition(decodedUs.sourceDurationMs == 8000 && decodedUs.clips.count == 2, "Expected Us timeline decoding")
        try assertCondition(decodedUs.outputDurationMs == 4000, "Expected derived Us outputDurationMs == 4000")

        // Fractional millisecond JSON numbers and TimelineClip `kind` field
        let fractionalTimelineJSON = """
        {
          "schemaVersion": 1,
          "sessionId": "sess_disp_v2",
          "sourceDurationMs": 8000.6,
          "outputDurationMs": 3333.333,
          "options": {
            "autoTrimIdle": true,
            "idleSpeedup": 2.0
          },
          "clips": [
            {
              "id": "clip_1",
              "sourceStartMs": 412.5,
              "sourceEndMs": 2412.6,
              "outputStartMs": 0,
              "outputEndMs": 1000.05,
              "speed": 2.0,
              "kind": "idle_speedup"
            }
          ]
        }
        """
        let decodedFrac = try JSONDecoder().decode(StudioTimelineProject.self, from: Data(fractionalTimelineJSON.utf8))
        try assertCondition(decodedFrac.sourceDurationMs == 8001, "Expected rounded sourceDurationMs == 8001, got \(decodedFrac.sourceDurationMs)")
        try assertCondition(decodedFrac.outputDurationMs == 3333, "Expected rounded outputDurationMs == 3333, got \(decodedFrac.outputDurationMs)")
        try assertCondition(decodedFrac.clips.count == 1, "Expected 1 fractional clip")
        try assertCondition(decodedFrac.clips[0].sourceStartMs == 413, "Expected rounded sourceStartMs == 413, got \(decodedFrac.clips[0].sourceStartMs)")
        try assertCondition(decodedFrac.clips[0].sourceEndMs == 2413, "Expected rounded sourceEndMs == 2413, got \(decodedFrac.clips[0].sourceEndMs)")
        try assertCondition(decodedFrac.clips[0].reason == "idle_speedup", "Expected clip kind fallback into reason == 'idle_speedup'")

        // StudioExportResponse decoding with fractional millisecond numbers and omitted optional fields
        let exportRespJSON = """
        {
          "ok": true,
          "sessionId": "sess_disp_v2",
          "timelineProjectPath": "/tmp/sess_disp_v2/timeline-project.json",
          "durationMs": 8000.4,
          "sourceDurationMs": 8000.6,
          "editedDurationMs": 3333.333
        }
        """
        let decodedExportResp = try JSONDecoder().decode(StudioExportResponse.self, from: Data(exportRespJSON.utf8))
        try assertCondition(decodedExportResp.ok, "Expected ok == true")
        try assertCondition(decodedExportResp.durationMs == 8000, "Expected rounded durationMs == 8000")
        try assertCondition(decodedExportResp.sourceDurationMs == 8001, "Expected rounded sourceDurationMs == 8001")
        try assertCondition(decodedExportResp.editedDurationMs == 3333, "Expected rounded editedDurationMs == 3333")
        try assertCondition(decodedExportResp.encodedVideoPath == nil, "Omitted optional encodedVideoPath must decode as nil")
    }

    private static func testClipDraft() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        let sourceURL = dir.appendingPathComponent("source.mov")
        let sourceData = Data([1, 2, 3, 4])
        try sourceData.write(to: sourceURL)
        var draft = try StudioClipDraft.load(from: dir, durationMs: 4000)
        try draft.split(at: 1000)
        try draft.remove(from: 1200, to: 2400)
        let expected = [StudioSourceRange(startMs: 0, endMs: 1000),
                        StudioSourceRange(startMs: 1000, endMs: 1200),
                        StudioSourceRange(startMs: 2400, endMs: 4000)]
        try assertCondition(draft.ranges == expected && draft.keptDurationMs == 2800, "Draft did not remove the source interval")
        try draft.save(to: dir)
        let reopened = try StudioClipDraft.load(from: dir, durationMs: 4000)
        try assertCondition(reopened == draft, "Draft did not survive reopen")
        try assertCondition(reopened.mapSourceToOutputMs(1800) == 1200, "A point in the removed interval must seek to the join")
        try assertCondition(reopened.mapOutputToSourceMs(1200) == 2400, "Playback at the join must jump to the next retained clip")
        try assertCondition(reopened.mapOutputToSourceMs(2800) == 4000, "The preview endpoint must match the last retained frame boundary")
        let removalSucceeded = (try? draft.remove(from: 0, to: 4000)) != nil
        try assertCondition(!removalSucceeded && draft == reopened, "Removing every clip should fail without changing the draft")
        let after = try Data(contentsOf: sourceURL)
        try assertCondition(after == sourceData, "Draft should leave source media untouched")
    }

    private static func testClipScrub() throws {
        var scrub = StudioClipScrubState()
        scrub.beginScrub()
        guard case .seekCoarse(_, let old) = scrub.updateScrub(playerMs: 100, nowNs: 1) else {
            throw CaptureBridgeError.processFailed("The first drag should issue a coarse seek")
        }
        for target in 101...1_000 {
            let action = scrub.updateScrub(playerMs: target, nowNs: UInt64(target) * 100_000)
            try assertCondition(action == .none, "A drag must not enqueue seeks while the player is in flight")
        }
        guard case .seekExact(targetPlayerMs: 1_001, requestId: let final) = scrub.endScrub(playerMs: 1_001, nowNs: 101_000_000) else {
            throw CaptureBridgeError.processFailed("Releasing the scrubber must request the precise final position")
        }
        let late = scrub.completeSeek(requestId: old, nowNs: 102_000_000)
        try assertCondition(late == .none && scrub.isSeekInFlight, "A stale callback must not clear the precise seek")
        _ = scrub.completeSeek(requestId: final, nowNs: 103_000_000)
        try assertCondition(!scrub.isSeekInFlight, "The final request must finish cleanly")
    }

    private static func testBridgeArguments() throws {
        let scriptURL = URL(fileURLWithPath: "/tmp/export-session.js")
        let sessionURL = URL(fileURLWithPath: "/tmp/sess_1")
        let ffmpegURL = URL(fileURLWithPath: "/opt/homebrew/bin/ffmpeg")

        // 1. Default export options stay backward-compatible (no V2-only flags)
        let defaultArgs = CaptureBridge.buildExportArguments(
            exportScriptURL: scriptURL,
            sessionDir: sessionURL,
            ffmpegURL: ffmpegURL,
            options: StudioExportOptions()
        )
        try assertCondition(!defaultArgs.contains("--camera-style"), "Default export args must omit --camera-style")
        try assertCondition(!defaultArgs.contains("--wallpaper"), "Default export args must omit --wallpaper")
        try assertCondition(!defaultArgs.contains("--corner-radius"), "Default export args must omit --corner-radius")
        try assertCondition(!defaultArgs.contains("--motion-blur"), "Default export args must omit --motion-blur")
        try assertCondition(!defaultArgs.contains("--click-effects"), "Default export args must omit --click-effects")
        try assertCondition(!defaultArgs.contains("--click-effect"), "Default export args must omit --click-effect")
        try assertCondition(!defaultArgs.contains("--auto-trim-idle"), "Default export args must omit --auto-trim-idle")
        try assertCondition(!defaultArgs.contains("--idle-speedup"), "Default export args must omit --idle-speedup")

        // 2. Full V2 export options emit aligned CLI flags
        let v2Options = StudioExportOptions(
            resolution: .fhd1080p,
            fps: 60,
            paddingRatio: 0.06,
            backgroundHex: "#111318",
            maxZoom: 2.4,
            cameraStyle: .arc,
            wallpaper: .aurora,
            cornerRadiusPx: 16,
            motionBlurStrength: 0.35,
            autoTrimIdle: true,
            idleSpeedup: 2.0,
            trimStartMs: 250,
            trimEndMs: 9500
        )
        let v2Args = CaptureBridge.buildExportArguments(
            exportScriptURL: scriptURL,
            sessionDir: sessionURL,
            ffmpegURL: ffmpegURL,
            options: v2Options
        )
        func assertFlag(_ flag: String, _ expectedValue: String) throws {
            guard let idx = v2Args.firstIndex(of: flag), idx + 1 < v2Args.count else {
                throw NSError(domain: "AppSelfTest", code: 22, userInfo: [NSLocalizedDescriptionKey: "Missing flag \(flag)"])
            }
            try assertCondition(v2Args[idx + 1] == expectedValue, "Flag \(flag) expected \(expectedValue), got \(v2Args[idx + 1])")
        }
        try assertFlag("--camera-style", "arc")
        try assertFlag("--wallpaper", "aurora")
        try assertFlag("--corner-radius", "16")
        try assertFlag("--motion-blur", "0.35")
        try assertCondition(v2Args.contains("--auto-trim-idle"), "Missing --auto-trim-idle")
        try assertFlag("--idle-speedup", "2.0")
        try assertFlag("--trim-start-ms", "250")
        try assertFlag("--trim-end-ms", "9500")

        var draftOptions = v2Options
        draftOptions.sourceRanges = [StudioSourceRange(startMs: 100, endMs: 500), StudioSourceRange(startMs: 800, endMs: 950)]
        draftOptions.showClickEffects = true
        draftOptions.fastEncode = true
        let draftArgs = CaptureBridge.buildExportArguments(
            exportScriptURL: scriptURL, sessionDir: sessionURL, ffmpegURL: ffmpegURL, options: draftOptions
        )
        let ranges = zip(draftArgs, draftArgs.dropFirst()).compactMap { $0 == "--keep-range" ? $1 : nil }
        try assertCondition(ranges == ["100:500", "800:950"], "Manual export must keep both ranges in order")
        try assertCondition(draftArgs.contains("--click-effects") && draftArgs.contains("--fast-export"), "Missing render switches")
        try assertCondition(!draftArgs.contains("--click-effect"), "Default .ring style should omit --click-effect")
        try assertCondition(!draftArgs.contains("--trim-end-ms") && !draftArgs.contains("--idle-speedup"), "Manual edits should replace auto edits")

        // 2b. Click effect style enum & bridge switch precedence
        try assertCondition(
            StudioClickEffectStyle.studioPresets.map(\.rawValue) == ["press", "refract", "focus", "shutter", "spark"],
            "The mouse inspector must expose both new effects alongside existing presets"
        )
        try assertCondition(
            StudioClickEffectStyle.allCases.allSatisfy { !$0.title.isEmpty },
            "All StudioClickEffectStyle values must expose non-empty title"
        )

        var disabledClickOptions = draftOptions
        disabledClickOptions.showClickEffects = false
        disabledClickOptions.clickEffectStyle = .spotlight
        let disabledClickArgs = CaptureBridge.buildExportArguments(
            exportScriptURL: scriptURL, sessionDir: sessionURL, ffmpegURL: ffmpegURL, options: disabledClickOptions
        )
        try assertCondition(
            !disabledClickArgs.contains("--click-effects") && !disabledClickArgs.contains("--click-effect"),
            "showClickEffects=false must suppress --click-effect even when style != .ring"
        )

        var rippleOptions = draftOptions
        rippleOptions.showClickEffects = true
        rippleOptions.clickEffectStyle = .ripple
        let rippleArgs = CaptureBridge.buildExportArguments(
            exportScriptURL: scriptURL, sessionDir: sessionURL, ffmpegURL: ffmpegURL, options: rippleOptions
        )
        let clickEffects = zip(rippleArgs, rippleArgs.dropFirst()).compactMap { $0 == "--click-effect" ? $1 : nil }
        try assertCondition(
            rippleArgs.contains("--click-effects") && clickEffects == ["ripple"],
            "Enabled non-default clickEffectStyle must pass --click-effect <style>"
        )
        for style in StudioClickEffectStyle.studioPresets {
            var studioOptions = draftOptions
            studioOptions.clickEffectStyle = style
            let args = CaptureBridge.buildExportArguments(
                exportScriptURL: scriptURL, sessionDir: sessionURL, ffmpegURL: ffmpegURL, options: studioOptions
            )
            try assertCondition(zip(args, args.dropFirst()).contains { $0 == "--click-effect" && $1 == style.rawValue },
                                "The selected studio style must reach the packaged exporter")
        }

        // 3. Record arguments for display capture
        let display = StudioDisplayInfo(
            displayId: 3,
            bounds: StudioRectBox(x: -1920, y: 27, w: 1920, h: 1080),
            pixelWidth: 1920,
            pixelHeight: 1080,
            scaleFactor: 1.0,
            isMain: false,
            name: "SSN-24"
        )
        let recordArgs = ActiveCaptureSessionController.buildRecordArguments(
            target: .display(display, excludeBundleIds: ["com.agentscreenstudio.app"], maxPixelWidth: 3840),
            outDir: sessionURL,
            fps: 60,
            hideCursor: true
        )
        try assertCondition(recordArgs.contains("--display-id") && !recordArgs.contains("--window-id"), "Display record args mismatch")
        try assertCondition(!recordArgs.contains(StudioCameraPreviewCLIContract.previewDirectoryArgument),
                            "Live preview directory must remain absent when camera recording is off")
        try assertCondition(recordArgs.contains("--exclude-bundle-id") && recordArgs.contains("com.agentscreenstudio.app"), "Missing excluded bundle id arg")
        try assertCondition(recordArgs.contains("--max-pixel-width") && recordArgs.contains("3840"), "Missing max pixel width arg")
        let allVisibleArgs = ActiveCaptureSessionController.buildRecordArguments(
            target: .display(display, excludeBundleIds: [], maxPixelWidth: 3840), outDir: sessionURL, fps: 60, hideCursor: true
        )
        try assertCondition(!allVisibleArgs.contains("--exclude-bundle-id"), "Default display capture must include every visible app")
    }
}
