import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

enum CaptureBridgeError: Error, LocalizedError {
    case binaryNotFound(String)
    case processFailed(String)
    case invalidOutput(String)

    var errorDescription: String? {
        switch self {
        case .binaryNotFound(let msg),
             .processFailed(let msg),
             .invalidOutput(let msg):
            return msg
        }
    }
}

enum CaptureBridge {
    static func listWebcamDevices(agentCaptureURL: URL) throws -> [StudioWebcamDevice] {
        let process = Process()
        process.executableURL = agentCaptureURL
        process.arguments = ["list-cameras", "--json"]
        let output = Pipe()
        let error = Pipe()
        process.standardOutput = output
        process.standardError = error
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        let stderr = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            let detail = String(decoding: stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            throw CaptureBridgeError.processFailed(detail.isEmpty ? "读取摄像头列表失败。" : detail)
        }
        do {
            return try JSONDecoder().decode([StudioWebcamDevice].self, from: data)
        } catch {
            throw CaptureBridgeError.invalidOutput("摄像头列表格式无效：\(error.localizedDescription)")
        }
    }

    static func checkPermissions() -> StudioPermissionStatus {
        StudioPermissionStatus(
            screenRecording: CGPreflightScreenCaptureAccess(),
            accessibility: AXIsProcessTrusted(),
            microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        )
    }

    @MainActor
    static func requestScreenRecording() -> Bool {
        CGRequestScreenCaptureAccess()
    }

    @MainActor
    static func requestAccessibility() -> Bool {
        let options = [("AXTrustedCheckOptionPrompt" as String): true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    @MainActor
    static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @MainActor
    static func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    static func listWindows() -> [StudioWindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let runningApps = Dictionary(
            NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var results: [StudioWindowInfo] = []
        for entry in rawList {
            guard let windowId = entry[kCGWindowNumber as String] as? UInt32,
                  let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }

            if rect.width < 40 || rect.height < 40 {
                continue
            }

            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            if layer != 0 {
                continue
            }

            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
            guard isOnScreen else {
                continue
            }

            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            let title = (entry[kCGWindowName as String] as? String) ?? ""
            let app = runningApps[pid]
            let appName = app?.localizedName ?? ownerName
            if appName == "Window Server" || appName == "Dock" {
                continue
            }

            results.append(
                StudioWindowInfo(
                    windowId: windowId,
                    pid: pid,
                    appName: appName,
                    bundleId: app?.bundleIdentifier,
                    title: title,
                    bounds: StudioRectBox(
                        x: rect.origin.x,
                        y: rect.origin.y,
                        w: rect.width,
                        h: rect.height
                    ),
                    isOnScreen: isOnScreen,
                    layer: layer
                )
            )
        }
        return results
    }

    static func listDisplays() -> [StudioDisplayInfo] {
        var displayCount: UInt32 = 0
        guard CGGetActiveDisplayList(0, nil, &displayCount) == .success, displayCount > 0 else {
            return []
        }
        var displayIds = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        var actualCount: UInt32 = 0
        guard CGGetActiveDisplayList(displayCount, &displayIds, &actualCount) == .success else {
            return []
        }

        var screensById: [CGDirectDisplayID: NSScreen] = [:]
        for screen in NSScreen.screens {
            if let did = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID {
                screensById[did] = screen
            }
        }

        var results: [StudioDisplayInfo] = []
        for did in displayIds.prefix(Int(actualCount)) {
            let cgBounds = CGDisplayBounds(did)
            guard cgBounds.width > 0, cgBounds.height > 0,
                  cgBounds.origin.x.isFinite, cgBounds.origin.y.isFinite else {
                continue
            }
            let mode = CGDisplayCopyDisplayMode(did)
            let screen = screensById[did]
            let scale: Double
            if let mode, mode.pixelWidth > 0, cgBounds.width > 0 {
                scale = Double(mode.pixelWidth) / Double(cgBounds.width)
            } else if let screen, screen.backingScaleFactor > 0 {
                scale = Double(screen.backingScaleFactor)
            } else {
                scale = 1.0
            }
            let pixelWidth = (mode?.pixelWidth ?? 0) > 0
                ? mode!.pixelWidth
                : max(2, Int((Double(cgBounds.width) * scale).rounded()))
            let pixelHeight = (mode?.pixelHeight ?? 0) > 0
                ? mode!.pixelHeight
                : max(2, Int((Double(cgBounds.height) * scale).rounded()))

            results.append(StudioDisplayInfo(
                displayId: did,
                bounds: StudioRectBox(
                    x: Double(cgBounds.origin.x),
                    y: Double(cgBounds.origin.y),
                    w: Double(cgBounds.width),
                    h: Double(cgBounds.height)
                ),
                pixelWidth: pixelWidth,
                pixelHeight: pixelHeight,
                scaleFactor: scale,
                isMain: CGDisplayIsMain(did) != 0,
                name: screen?.localizedName
            ))
        }
        results.sort { lhs, rhs in
            if lhs.isMain != rhs.isMain {
                return lhs.isMain
            }
            return lhs.displayId < rhs.displayId
        }
        return results
    }

    static func topNonExcludedWindowOwner(
        at quartzPoint: CGPoint,
        excludingBundleIds: Set<String>,
        excludeSelf: Bool = false,
        minimumSize: CGFloat = 40
    ) -> (windowId: UInt32, pid: Int32, bundleId: String?)? {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }
        let runningApps = Dictionary(
            NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let selfPid = ProcessInfo.processInfo.processIdentifier

        for entry in rawList {
            guard let wid = entry[kCGWindowNumber as String] as? UInt32,
                  let pid = entry[kCGWindowOwnerPID as String] as? Int32,
                  let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
                  let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
                continue
            }
            let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
            let alpha = (entry[kCGWindowAlpha as String] as? Double) ?? 1.0
            guard layer == 0, isOnScreen, alpha > 0.01,
                  rect.width >= minimumSize, rect.height >= minimumSize else {
                continue
            }
            guard rect.contains(quartzPoint) else {
                continue
            }
            if excludeSelf && pid == selfPid {
                return nil
            }
            let bundleId = runningApps[pid]?.bundleIdentifier
            if let bundleId, excludingBundleIds.contains(bundleId) {
                return nil
            }
            return (wid, pid, bundleId)
        }
        return nil
    }

    static func lookupSingleWindowBounds(windowId: UInt32, targetPid: Int32) -> StudioRectBox? {
        guard let rawList = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowId)) as? [[String: Any]],
              let entry = rawList.first,
              let pid = entry[kCGWindowOwnerPID as String] as? Int32,
              pid == targetPid,
              let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary),
              rect.width > 0, rect.height > 0 else {
            return nil
        }
        return StudioRectBox(x: rect.origin.x, y: rect.origin.y, w: rect.width, h: rect.height)
    }

    static func lookupAXElementBounds(at quartzPoint: CGPoint, expectedPid: Int32) -> StudioRectBox? {
        guard AXIsProcessTrusted() else {
            return nil
        }
        let systemWide = AXUIElementCreateSystemWide()
        var elementRef: AXUIElement?
        let status = AXUIElementCopyElementAtPosition(
            systemWide,
            Float(quartzPoint.x),
            Float(quartzPoint.y),
            &elementRef
        )
        guard status == .success, let element = elementRef else {
            return nil
        }
        var ownerPid: pid_t = 0
        guard AXUIElementGetPid(element, &ownerPid) == .success, ownerPid == expectedPid else {
            return nil
        }

        var posVal: CFTypeRef?
        var sizeVal: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posVal) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeVal) == .success,
              let posAX = posVal,
              let sizeAX = sizeVal,
              CFGetTypeID(posAX) == AXValueGetTypeID(),
              CFGetTypeID(sizeAX) == AXValueGetTypeID() else {
            return nil
        }

        var point = CGPoint.zero
        var size = CGSize.zero
        let posAxValue = unsafeDowncast(posAX, to: AXValue.self)
        let sizeAxValue = unsafeDowncast(sizeAX, to: AXValue.self)
        guard AXValueGetValue(posAxValue, .cgPoint, &point),
              AXValueGetValue(sizeAxValue, .cgSize, &size),
              size.width > 0, size.height > 0 else {
            return nil
        }
        return StudioRectBox(x: point.x, y: point.y, w: size.width, h: size.height)
    }

    static func buildExportArguments(
        exportScriptURL: URL,
        sessionDir: URL,
        ffmpegURL: URL?,
        options: StudioExportOptions,
        outputName: String = "screen-edited.mp4"
    ) -> [String] {
        let dims = options.resolution.dimensions
        var args = [
            exportScriptURL.path,
            "--session-dir", sessionDir.path,
            "--encode", "true",
            "--output-name", outputName,
            "--width", String(dims.width),
            "--height", String(dims.height),
            "--fps", String(options.fps),
            "--padding-ratio", String(format: "%.3f", options.paddingRatio),
            "--background", options.backgroundHex,
            "--max-zoom", String(format: "%.2f", options.maxZoom)
        ]

        if options.cameraStyle != .cinematic {
            args.append(contentsOf: ["--camera-style", options.cameraStyle.rawValue])
        }
        if options.wallpaper != .none {
            args.append(contentsOf: ["--wallpaper", options.wallpaper.rawValue])
        }
        let clampedRadius = min(24.0, max(0.0, options.cornerRadiusPx))
        if clampedRadius > 0 {
            let formattedRadius = clampedRadius.rounded() == clampedRadius
                ? String(Int(clampedRadius))
                : String(format: "%.1f", clampedRadius)
            args.append(contentsOf: ["--corner-radius", formattedRadius])
        }
        let clampedBlur = min(0.6, max(0.0, options.motionBlurStrength))
        if clampedBlur > 0 {
            args.append(contentsOf: ["--motion-blur", String(format: "%.2f", clampedBlur)])
        }
        if options.showClickEffects {
            args.append("--click-effects")
            if options.clickEffectStyle != .ring {
                args.append(contentsOf: ["--click-effect", options.clickEffectStyle.rawValue])
            }
        }
        if options.fastEncode {
            args.append("--fast-export")
        }
        for source in StudioAudioSource.allCases where options.mutedAudioSources.contains(source) {
            args += ["--mute-audio", source.rawValue]
        }
        if let ranges = options.sourceRanges {
            for range in ranges {
                let bounds = "\(range.startMs):\(range.endMs)"
                let value = range.speed.map { "\(bounds):\($0):none" } ?? bounds
                args.append(contentsOf: ["--keep-range", value])
            }
        } else if options.autoTrimIdle {
            args.append("--auto-trim-idle")
        }
        if options.sourceRanges == nil, options.idleSpeedup > 1.0 {
            args.append(contentsOf: ["--idle-speedup", String(format: "%.1f", options.idleSpeedup)])
        }
        if options.sourceRanges == nil, let trimStart = options.trimStartMs, trimStart >= 0 {
            args.append(contentsOf: ["--trim-start-ms", String(trimStart)])
        }
        if options.sourceRanges == nil, let trimEnd = options.trimEndMs, trimEnd > 0 {
            args.append(contentsOf: ["--trim-end-ms", String(trimEnd)])
        }
        if let ffmpegURL {
            args.append(contentsOf: ["--ffmpeg-bin", ffmpegURL.path])
        }
        return args
    }

    static func runExportPipeline(
        nodeURL: URL,
        exportScriptURL: URL,
        ffmpegURL: URL?,
        sessionDir: URL,
        options: StudioExportOptions,
        outputName: String = "screen-edited.mp4"
    ) async throws -> StudioExportResponse {
        let args = buildExportArguments(
            exportScriptURL: exportScriptURL,
            sessionDir: sessionDir,
            ffmpegURL: ffmpegURL,
            options: options, outputName: outputName
        )
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let proc = Process()
                proc.executableURL = nodeURL
                proc.arguments = args

                var env = ProcessInfo.processInfo.environment
                if let ffmpegURL {
                    env["FFMPEG_BIN"] = ffmpegURL.path
                }
                proc.environment = env

                let stdoutPipe = Pipe()
                let stderrPipe = Pipe()
                proc.standardOutput = stdoutPipe
                proc.standardError = stderrPipe

                do {
                    try proc.run()
                } catch {
                    continuation.resume(throwing: CaptureBridgeError.processFailed("启动导出管线失败: \(error.localizedDescription)"))
                    return
                }

                let stdoutData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
                let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                let trimmedStdout = String(data: stdoutData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let trimmedStderr = String(data: stderrData, encoding: .utf8)?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

                guard let lastLine = trimmedStdout.split(separator: "\n").last.map(String.init),
                      let lineData = lastLine.data(using: .utf8),
                      let decoded = try? JSONDecoder().decode(StudioExportResponse.self, from: lineData) else {
                    let detail = trimmedStderr.isEmpty ? trimmedStdout : trimmedStderr
                    continuation.resume(
                        throwing: CaptureBridgeError.invalidOutput(
                            "导出管线返回无效响应 (exit \(proc.terminationStatus)): \(detail)"
                        )
                    )
                    return
                }

                if proc.terminationStatus != 0 || !decoded.ok {
                    let code = decoded.code ?? "EXPORT_FAILED"
                    let message = decoded.message ?? (trimmedStderr.isEmpty ? "导出失败" : trimmedStderr)
                    continuation.resume(throwing: CaptureBridgeError.processFailed("[\(code)] \(message)"))
                    return
                }

                continuation.resume(returning: decoded)
            }
        }
    }
}

enum StudioCaptureTarget: Sendable {
    case window(StudioWindowInfo)
    case display(StudioDisplayInfo, excludeBundleIds: [String], maxPixelWidth: Int, region: CGRect? = nil)
}

struct ObservedClickFocus: Sendable {
    let cursor: StudioPoint2D
    let bbox: StudioRectBox
    let space: String
    let appBundleId: String?
    let appPid: Int32?
    let windowId: UInt32?
}

final class ActiveCaptureSessionController: @unchecked Sendable {
    typealias ReadyHandler = @MainActor @Sendable (_ sessionId: String, _ outDir: String, _ geometryEpoch: Int) -> Void
    typealias StoppedHandler = @MainActor @Sendable (_ manifestPath: String?) -> Void
    typealias FailureHandler = @MainActor @Sendable (_ message: String) -> Void
    typealias AudioWarningHandler = @MainActor @Sendable (_ source: StudioAudioSource, _ interrupted: Bool) -> Void
    typealias CameraWarningHandler = @MainActor @Sendable (_ message: String, _ interrupted: Bool) -> Void
    typealias CameraPreviewWarningHandler = @MainActor @Sendable (_ message: String) -> Void
    typealias AutoFocusHandler = @MainActor @Sendable (_ focus: ObservedClickFocus) -> Void

    private final class EventMonitorTokenBox: @unchecked Sendable {
        let token: Any
        init(_ token: Any) {
            self.token = token
        }
    }

    private let process: Process
    private let stdinHandle: FileHandle
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private let writeLock = NSLock()
    private let stateLock = NSLock()
    private var stdoutBuffer = Data()
    private var stderrTail: [String] = []
    private var reqSeq = 0
    private var finished = false
    private var globalMonitor: EventMonitorTokenBox?
    private var localMonitor: EventMonitorTokenBox?
    private var pendingResults: [String: CheckedContinuation<Data, Error>] = [:]

    private let captureTarget: StudioCaptureTarget
    private let onReady: ReadyHandler
    private let onStopped: StoppedHandler
    private let onFailure: FailureHandler
    private let onAudioWarning: AudioWarningHandler
    private let onCameraWarning: CameraWarningHandler
    private let onCameraPreviewWarning: CameraPreviewWarningHandler

    deinit {
        stateLock.lock()
        let globalBox = globalMonitor
        let localBox = localMonitor
        globalMonitor = nil
        localMonitor = nil
        stateLock.unlock()
        if globalBox != nil || localBox != nil {
            DispatchQueue.main.async {
                if let globalBox {
                    NSEvent.removeMonitor(globalBox.token)
                }
                if let localBox {
                    NSEvent.removeMonitor(localBox.token)
                }
            }
        }
    }

    static func effectiveCaptureBounds(for display: StudioDisplayInfo, region: CGRect?) -> StudioRectBox {
        guard let region else { return display.bounds }
        return StudioRectBox(x: display.bounds.x + region.minX, y: display.bounds.y + region.minY,
                             w: region.width, h: region.height)
    }

    static func buildRecordArguments(
        target: StudioCaptureTarget,
        outDir: URL,
        fps: Int,
        hideCursor: Bool,
        audio: StudioCaptureAudioOptions = .init(),
        cameraDeviceID: String? = nil,
        cameraPreviewDirectory: URL? = nil
    ) -> [String] {
        var args = ["record"]
        switch target {
        case .window(let win):
            args.append(contentsOf: ["--window-id", String(win.windowId)])
        case .display(let display, let excludeBundleIds, let maxPixelWidth, let targetRegion):
            args.append(contentsOf: ["--display-id", String(display.displayId)])
            if let region = targetRegion {
                // The picker produces integral logical points; CLI rejects invalid or out-of-display bounds.
                let components = [region.origin.x, region.origin.y, region.size.width, region.size.height]
                args += ["--region", components.map { String(format: "%.0f", Double($0)) }.joined(separator: ",")]
            }
            for bid in excludeBundleIds {
                let trimmed = bid.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    args.append(contentsOf: ["--exclude-bundle-id", trimmed])
                }
            }
            args.append(contentsOf: ["--max-pixel-width", String(max(2, maxPixelWidth))])
        }
        args.append(contentsOf: [
            "--out", outDir.path,
            "--fps", String(fps),
            "--hide-cursor", hideCursor ? "true" : "false"
        ])
        args += audio.arguments
        if let cameraDeviceID, !cameraDeviceID.isEmpty {
            args += ["--camera-device", cameraDeviceID]
        }
        if cameraDeviceID != nil, let cameraPreviewDirectory {
            args += [StudioCameraPreviewCLIContract.previewDirectoryArgument, cameraPreviewDirectory.path]
        }
        return args
    }

    convenience init(
        agentCaptureURL: URL,
        windowInfo: StudioWindowInfo,
        outDir: URL,
        fps: Int,
        hideCursor: Bool,
        onReady: @escaping ReadyHandler,
        onStopped: @escaping StoppedHandler,
        onFailure: @escaping FailureHandler
    ) throws {
        try self.init(
            agentCaptureURL: agentCaptureURL,
            target: .window(windowInfo),
            outDir: outDir,
            fps: fps,
            hideCursor: hideCursor,
            onReady: onReady,
            onStopped: onStopped,
            onFailure: onFailure
        )
    }

    init(
        agentCaptureURL: URL,
        target: StudioCaptureTarget,
        outDir: URL,
        fps: Int,
        hideCursor: Bool,
        audio: StudioCaptureAudioOptions = .init(),
        cameraDeviceID: String? = nil,
        cameraPreviewDirectory: URL? = nil,
        onReady: @escaping ReadyHandler,
        onStopped: @escaping StoppedHandler,
        onFailure: @escaping FailureHandler,
        onAudioWarning: @escaping AudioWarningHandler = { _, _ in },
        onCameraWarning: @escaping CameraWarningHandler = { _, _ in },
        onCameraPreviewWarning: @escaping CameraPreviewWarningHandler = { _ in }
    ) throws {
        self.captureTarget = target
        self.onReady = onReady
        self.onStopped = onStopped
        self.onFailure = onFailure
        self.onAudioWarning = onAudioWarning
        self.onCameraWarning = onCameraWarning
        self.onCameraPreviewWarning = onCameraPreviewWarning

        let proc = Process()
        proc.executableURL = agentCaptureURL
        proc.arguments = Self.buildRecordArguments(
            target: target,
            outDir: outDir,
            fps: fps,
            hideCursor: hideCursor,
            audio: audio,
            cameraDeviceID: cameraDeviceID,
            cameraPreviewDirectory: cameraPreviewDirectory
        )

        let stdinPipe = Pipe()
        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        proc.standardInput = stdinPipe
        proc.standardOutput = stdoutPipe
        proc.standardError = stderrPipe

        self.process = proc
        self.stdinHandle = stdinPipe.fileHandleForWriting
        self.stdoutHandle = stdoutPipe.fileHandleForReading
        self.stderrHandle = stderrPipe.fileHandleForReading

        attachHandlers()
        try proc.run()
    }

    static func targetExcludesSelf(_ excludeBundleIds: [String]) -> Bool {
        let excludedSet = Set(excludeBundleIds)
        if excludedSet.contains("com.agentscreenstudio.app") {
            return true
        }
        if let ownBundleId = Bundle.main.bundleIdentifier, !ownBundleId.isEmpty, excludedSet.contains(ownBundleId) {
            return true
        }
        return false
    }

    static func targetAllowsSelfClicks(_ target: StudioCaptureTarget, selfPid: Int32) -> Bool {
        switch target {
        case .window(let win):
            return win.pid == selfPid
        case .display(_, let excludeBundleIds, _, _):
            return !targetExcludesSelf(excludeBundleIds)
        }
    }

    private static func handleObservedClickCGEvent(
        _ cgEvent: CGEvent,
        target: StudioCaptureTarget,
        childPid: Int32,
        selfPid: Int32,
        resolveFocusBox: Bool,
        onClick: @escaping AutoFocusHandler
    ) {
        // The capture CLI emits its own event for automation clicks.
        guard cgEvent.getIntegerValueField(.eventSourceUnixProcessID) != Int64(childPid) else { return }
        let quartzPt = cgEvent.location
        switch target {
        case .window(let win):
            guard let owner = CaptureBridge.topNonExcludedWindowOwner(
                at: quartzPt,
                excludingBundleIds: [],
                excludeSelf: false,
                minimumSize: 1
            ),
                  owner.windowId == win.windowId, owner.pid == win.pid,
                  let bounds = CaptureBridge.lookupSingleWindowBounds(windowId: win.windowId, targetPid: win.pid) else {
                return
            }
            // Avoid synchronous AX IPC onto our own process from the main thread to prevent self-deadlock.
            let shouldProbeAX = resolveFocusBox && win.pid != selfPid
            let elBounds = shouldProbeAX ? CaptureBridge.lookupAXElementBounds(at: quartzPt, expectedPid: win.pid) : nil
            guard let mapped = ClickFocusMapper.mapClickToFocus(
                quartzPoint: quartzPt,
                windowBounds: bounds,
                elementBounds: elBounds
            ) else {
                return
            }
            let focus = ObservedClickFocus(
                cursor: mapped.cursor,
                bbox: mapped.bbox,
                space: "window_norm",
                appBundleId: win.bundleId,
                appPid: win.pid,
                windowId: win.windowId
            )
            Task { @MainActor in
                onClick(focus)
            }

        case .display(let display, let excludeBundleIds, _, let region):
            let excludedSet = Set(excludeBundleIds)
            let excludesSelf = Self.targetExcludesSelf(excludeBundleIds)
            guard let owner = CaptureBridge.topNonExcludedWindowOwner(
                at: quartzPt,
                excludingBundleIds: excludedSet,
                excludeSelf: excludesSelf
            ) else {
                return
            }
            let shouldProbeAX = resolveFocusBox && owner.pid != selfPid
            let elBounds = shouldProbeAX ? CaptureBridge.lookupAXElementBounds(at: quartzPt, expectedPid: owner.pid) : nil
            let captureBounds = Self.effectiveCaptureBounds(for: display, region: region)
            guard let mapped = ClickFocusMapper.mapClickToFocus(
                quartzPoint: quartzPt,
                windowBounds: captureBounds,
                elementBounds: elBounds
            ) else {
                return
            }
            let focus = ObservedClickFocus(
                cursor: mapped.cursor,
                bbox: mapped.bbox,
                space: "display_norm",
                appBundleId: owner.bundleId,
                appPid: owner.pid,
                windowId: owner.windowId
            )
            Task { @MainActor in
                onClick(focus)
            }
        }
    }

    @MainActor
    func installClickObserver(resolveFocusBox: Bool, onClick: @escaping AutoFocusHandler) {
        removeClickObserver()
        let target = captureTarget
        let childPid = process.processIdentifier
        let selfPid = ProcessInfo.processInfo.processIdentifier

        let globalToken = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            guard let cgEvent = event.cgEvent else { return }
            Self.handleObservedClickCGEvent(
                cgEvent,
                target: target,
                childPid: childPid,
                selfPid: selfPid,
                resolveFocusBox: resolveFocusBox,
                onClick: onClick
            )
        }

        let localToken: Any?
        if Self.targetAllowsSelfClicks(target, selfPid: selfPid) {
            localToken = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
                if let cgEvent = event.cgEvent {
                    Self.handleObservedClickCGEvent(
                        cgEvent,
                        target: target,
                        childPid: childPid,
                        selfPid: selfPid,
                        resolveFocusBox: resolveFocusBox,
                        onClick: onClick
                    )
                }
                return event
            }
        } else {
            localToken = nil
        }

        stateLock.lock()
        globalMonitor = globalToken.map(EventMonitorTokenBox.init)
        localMonitor = localToken.map(EventMonitorTokenBox.init)
        stateLock.unlock()
    }

    @MainActor
    func removeClickObserver() {
        stateLock.lock()
        let globalBox = globalMonitor
        let localBox = localMonitor
        globalMonitor = nil
        localMonitor = nil
        stateLock.unlock()
        if let globalBox {
            NSEvent.removeMonitor(globalBox.token)
        }
        if let localBox {
            NSEvent.removeMonitor(localBox.token)
        }
    }

    func sendFocusEvent(
        actionId: String,
        phase: String,
        bbox: StudioRectBox? = nil,
        cursor: StudioPoint2D? = nil,
        click: Bool? = nil,
        semanticLabel: String? = nil,
        space: String? = nil,
        appBundleId: String? = nil,
        appPid: Int32? = nil,
        windowId: UInt32? = nil,
        origin: String? = nil
    ) {
        var payload: [String: Any] = [
            "requestId": nextRequestId(),
            "op": "event",
            "actionId": actionId,
            "phase": phase
        ]
        if let bbox {
            payload["bbox"] = ["x": bbox.x, "y": bbox.y, "w": bbox.w, "h": bbox.h]
        }
        if let cursor {
            payload["cursor"] = ["x": cursor.x, "y": cursor.y]
        }
        if let click {
            payload["click"] = click
        }
        if let semanticLabel {
            payload["semanticLabel"] = semanticLabel
        }
        if let space {
            payload["space"] = space
        }
        if let appBundleId {
            payload["appBundleId"] = appBundleId
        }
        if let appPid {
            payload["appPid"] = appPid
        }
        if let windowId {
            payload["windowId"] = windowId
        }
        if let origin {
            payload["origin"] = origin
        }
        writeJsonLine(payload)
    }

    func sendStop() {
        writeJsonLine([
            "requestId": nextRequestId(),
            "op": "stop"
        ])
    }

    func sendCommandAndAwaitRawResult(
        _ fields: [String: Any],
        timeoutSeconds: Double = 15.0
    ) async throws -> Data {
        let reqId = nextRequestId()
        var payload = fields
        payload["requestId"] = reqId

        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              var line = String(data: jsonData, encoding: .utf8) else {
            throw CaptureBridgeError.invalidOutput("Failed to encode JSONL command payload")
        }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else {
            throw CaptureBridgeError.invalidOutput("Failed to encode UTF-8 JSONL command")
        }

        return try await withCheckedThrowingContinuation { continuation in
            stateLock.lock()
            let alreadyFinished = finished
            if !alreadyFinished {
                pendingResults[reqId] = continuation
            }
            stateLock.unlock()

            if alreadyFinished {
                continuation.resume(throwing: CaptureBridgeError.processFailed("录制进程已结束"))
                return
            }

            let timeoutNs = UInt64(max(1.0, timeoutSeconds) * 1_000_000_000.0)
            Task.detached { [weak self] in
                try? await Task.sleep(nanoseconds: timeoutNs)
                guard let self else { return }
                let timedOut = self.popPendingResult(for: reqId)
                timedOut?.resume(throwing: CaptureBridgeError.processFailed("等待 \(reqId) 响应超时 (\(Int(timeoutSeconds))s)"))
            }

            writeLock.lock()
            defer { writeLock.unlock() }
            do {
                try stdinHandle.write(contentsOf: lineData)
            } catch {
                let removed = popPendingResult(for: reqId)
                removed?.resume(throwing: CaptureBridgeError.processFailed("写入控制命令失败: \(error.localizedDescription)"))
            }
        }
    }

    private func popPendingResult(for reqId: String) -> CheckedContinuation<Data, Error>? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return pendingResults.removeValue(forKey: reqId)
    }

    private func failAllPendingResults(message: String) {
        stateLock.lock()
        let pending = pendingResults
        pendingResults.removeAll()
        stateLock.unlock()
        if pending.isEmpty { return }
        let err = CaptureBridgeError.processFailed(message)
        for (_, cont) in pending {
            cont.resume(throwing: err)
        }
    }

    func terminateIfRunning() {
        if process.isRunning {
            process.terminate()
        }
    }

    private func nextRequestId() -> String {
        writeLock.lock()
        reqSeq += 1
        let id = "gui_\(reqSeq)"
        writeLock.unlock()
        return id
    }

    private func writeJsonLine(_ payload: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys]),
              var line = String(data: data, encoding: .utf8) else {
            return
        }
        line.append("\n")
        guard let lineData = line.data(using: .utf8) else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            try stdinHandle.write(contentsOf: lineData)
        } catch {
            // Child pipe may already be closed during stop/failure
        }
    }

    private func attachHandlers() {
        stdoutHandle.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            self.consumeStdoutChunk(chunk)
        }

        stderrHandle.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            guard let self else { return }
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            if let text = String(data: chunk, encoding: .utf8) {
                self.stateLock.lock()
                for line in text.split(separator: "\n") {
                    self.stderrTail.append(String(line))
                    if self.stderrTail.count > 12 {
                        self.stderrTail.removeFirst()
                    }
                }
                self.stateLock.unlock()
            }
        }

        process.terminationHandler = { [weak self] proc in
            guard let self else { return }
            self.stdoutHandle.readabilityHandler = nil
            self.stderrHandle.readabilityHandler = nil

            let remaining = self.stdoutHandle.readDataToEndOfFile()
            if !remaining.isEmpty {
                self.consumeStdoutChunk(remaining)
            }

            self.stateLock.lock()
            let alreadyFinished = self.finished
            let tail = self.stderrTail.joined(separator: " | ")
            self.finished = true
            self.stateLock.unlock()

            if !alreadyFinished {
                let code = proc.terminationStatus
                let reason = proc.terminationReason == .uncaughtSignal ? "signal" : "exit"
                let detail = tail.isEmpty ? "" : ": \(tail)"
                let msg = "录制进程异常结束 (\(reason) \(code))\(detail)"
                self.failAllPendingResults(message: msg)
                Task { @MainActor in
                    self.onFailure(msg)
                }
            } else {
                self.failAllPendingResults(message: "录制进程已退出")
            }
        }
    }

    private func consumeStdoutChunk(_ chunk: Data) {
        var lines: [String] = []
        stateLock.lock()
        stdoutBuffer.append(chunk)
        while let nlIdx = stdoutBuffer.firstIndex(of: 0x0A) {
            let lineData = stdoutBuffer[..<nlIdx]
            stdoutBuffer.removeSubrange(...nlIdx)
            if let line = String(data: lineData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !line.isEmpty {
                lines.append(line)
            }
        }
        stateLock.unlock()

        for line in lines {
            handleJsonLine(line)
        }
    }

    private func handleJsonLine(_ line: String) {
        guard let data = line.data(using: .utf8),
              let envelope = try? JSONDecoder().decode(StudioRecordLineEnvelope.self, from: data) else {
            return
        }

        switch envelope.type {
        case "ready":
            let sessionId = envelope.sessionId ?? "session"
            let outDir = envelope.outDir ?? ""
            let epoch = envelope.geometryEpoch ?? 1
            DispatchQueue.main.async {
                self.onReady(sessionId, outDir, epoch)
            }
        case "stopped":
            stateLock.lock()
            finished = true
            stateLock.unlock()
            let manifestPath = envelope.manifestPath
            DispatchQueue.main.async {
                self.onStopped(manifestPath)
            }
        case "result":
            if let reqId = envelope.requestId {
                stateLock.lock()
                let cont = pendingResults.removeValue(forKey: reqId)
                stateLock.unlock()
                cont?.resume(returning: data)
            }
        case "audio_warning":
            guard let source = envelope.source, let status = envelope.status,
                  status == "interrupted" || status == "resumed" else { return }
            DispatchQueue.main.async { self.onAudioWarning(source, status == "interrupted") }
        case "camera_warning":
            guard let message = envelope.message,
                  let interrupted = envelope.interrupted else { return }
            DispatchQueue.main.async { self.onCameraWarning(message, interrupted) }
        case "camera_preview_warning":
            guard let message = envelope.message else { return }
            DispatchQueue.main.async { self.onCameraPreviewWarning(message) }
        case "fatal":
            stateLock.lock()
            finished = true
            stateLock.unlock()
            let code = envelope.error?.code ?? "CAPTURE_FATAL"
            let msg = envelope.error?.message ?? "未知录制错误"
            failAllPendingResults(message: "[\(code)] \(msg)")
            DispatchQueue.main.async {
                self.onFailure("[\(code)] \(msg)")
            }
        default:
            break
        }
    }
}
