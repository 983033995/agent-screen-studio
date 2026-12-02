import AppKit
import ApplicationServices
import AVFoundation
import CoreGraphics
import Foundation

struct RawWindowEntry: Sendable, Equatable {
    let windowId: UInt32
    let pid: Int32
    let bounds: RectBox
    let isOnScreen: Bool
    let layer: Int
    let alpha: Double
}

struct AXWindowCandidate: Sendable, Equatable {
    let index: Int
    let title: String?
    let bounds: RectBox
}

enum AXWindowSelection: Sendable, Equatable {
    case matched(Int)
    case none
    case ambiguous
}

enum AXInspectFailure: Error, Equatable {
    case permissionDenied
    case ambiguousWindow(String)
}

struct DisplayWindowCandidate: Sendable, Equatable {
    let windowId: UInt32
    let pid: Int32
    let appName: String
    let bundleId: String?
    let bounds: RectBox
    let isOnScreen: Bool
    let layer: Int
    let alpha: Double
}

struct ResolvedDisplayFocusTarget: Sendable, Equatable {
    let windowId: UInt32
    let pid: Int32
    let appName: String
    let bundleId: String?
    let normalizedBounds: RectBox
}

enum FrontmostWindowSelection: Sendable, Equatable {
    case selected(ResolvedDisplayFocusTarget)
    case excludedAppOnTop(bundleId: String)
    case none
}

enum WindowInspector {
    static func checkPermissions() -> PermissionStatus {
        // Read-only preflight checks; never prompt interactively in headless CLI
        let screen = CGPreflightScreenCaptureAccess()
        let ax = AXIsProcessTrusted()
        return PermissionStatus(screenRecording: screen, accessibility: ax,
                                microphone: AVCaptureDevice.authorizationStatus(for: .audio) == .authorized)
    }

    static func computeDisplayScaleFactor(
        boundsWidth: Double,
        modePixelWidth: Int?,
        backingScaleFactor: Double?
    ) -> Double {
        if let pxW = modePixelWidth, pxW > 0, boundsWidth > 0 {
            let derived = Double(pxW) / boundsWidth
            if derived.isFinite, derived > 0 {
                return derived
            }
        }
        if let backing = backingScaleFactor, backing.isFinite, backing > 0 {
            return backing
        }
        return 1.0
    }

    static func listDisplays() -> [DisplayInfo] {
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

        var results: [DisplayInfo] = []
        for did in displayIds.prefix(Int(actualCount)) {
            if let info = buildDisplayInfo(displayId: did, screen: screensById[did]) {
                results.append(info)
            }
        }
        results.sort { lhs, rhs in
            if lhs.isMain != rhs.isMain {
                return lhs.isMain
            }
            return lhs.displayId < rhs.displayId
        }
        return results
    }

    static func findDisplay(displayId: UInt32, includeScreenInfo: Bool = true) -> DisplayInfo? {
        guard CGDisplayIsOnline(displayId) != 0, CGDisplayIsActive(displayId) != 0 else {
            return nil
        }
        var screen: NSScreen?
        if includeScreenInfo {
            screen = NSScreen.screens.first {
                ($0.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? CGDirectDisplayID) == displayId
            }
        }
        return buildDisplayInfo(displayId: displayId, screen: screen)
    }

    private static func buildDisplayInfo(displayId: CGDirectDisplayID, screen: NSScreen?) -> DisplayInfo? {
        let cgBounds = CGDisplayBounds(displayId)
        guard cgBounds.width > 0, cgBounds.height > 0,
              cgBounds.origin.x.isFinite, cgBounds.origin.y.isFinite,
              cgBounds.width.isFinite, cgBounds.height.isFinite else {
            return nil
        }

        let mode = CGDisplayCopyDisplayMode(displayId)
        let backingScale = screen.map { Double($0.backingScaleFactor) }
        let scale = computeDisplayScaleFactor(
            boundsWidth: Double(cgBounds.width),
            modePixelWidth: mode?.pixelWidth,
            backingScaleFactor: backingScale
        )
        let pixelWidth: Int
        let pixelHeight: Int
        if let mode, mode.pixelWidth > 0, mode.pixelHeight > 0 {
            pixelWidth = mode.pixelWidth
            pixelHeight = mode.pixelHeight
        } else {
            pixelWidth = max(2, Int((Double(cgBounds.width) * scale).rounded()))
            pixelHeight = max(2, Int((Double(cgBounds.height) * scale).rounded()))
        }

        return DisplayInfo(
            displayId: displayId,
            bounds: RectBox(
                x: Double(cgBounds.origin.x),
                y: Double(cgBounds.origin.y),
                w: Double(cgBounds.width),
                h: Double(cgBounds.height)
            ),
            pixelWidth: pixelWidth,
            pixelHeight: pixelHeight,
            scaleFactor: scale,
            isMain: CGDisplayIsMain(displayId) != 0,
            name: screen?.localizedName
        )
    }

    static func selectFrontmostWindow(
        candidates: [DisplayWindowCandidate],
        displayBounds: RectBox,
        excludedBundleIds: Set<String>
    ) -> FrontmostWindowSelection {
        for cand in candidates {
            guard cand.layer == 0,
                  cand.isOnScreen,
                  cand.alpha > 0.01,
                  cand.bounds.w >= 40,
                  cand.bounds.h >= 40 else {
                continue
            }
            guard let clippedNorm = clippedNormalizedBounds(elementRect: cand.bounds, windowBounds: displayBounds) else {
                continue
            }
            if let bid = cand.bundleId, excludedBundleIds.contains(bid) {
                return .excludedAppOnTop(bundleId: bid)
            }
            return .selected(ResolvedDisplayFocusTarget(
                windowId: cand.windowId,
                pid: cand.pid,
                appName: cand.appName,
                bundleId: cand.bundleId,
                normalizedBounds: clippedNorm
            ))
        }
        return .none
    }

    static func frontmostDisplayFocusTarget(
        displayBounds: RectBox,
        excludedBundleIds: Set<String>
    ) -> FrontmostWindowSelection {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return .none
        }

        let runningApps = Dictionary(
            NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var candidates: [DisplayWindowCandidate] = []
        candidates.reserveCapacity(rawList.count)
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
            let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
            let app = runningApps[pid]
            let appName = app?.localizedName ?? ownerName
            if appName == "Window Server" || appName == "Dock" {
                continue
            }
            candidates.append(DisplayWindowCandidate(
                windowId: wid,
                pid: pid,
                appName: appName,
                bundleId: app?.bundleIdentifier,
                bounds: RectBox(x: rect.origin.x, y: rect.origin.y, w: rect.width, h: rect.height),
                isOnScreen: isOnScreen,
                layer: layer,
                alpha: alpha
            ))
        }

        return selectFrontmostWindow(
            candidates: candidates,
            displayBounds: displayBounds,
            excludedBundleIds: excludedBundleIds
        )
    }

    static func listWindows(appFilter: String?) -> [WindowInfo] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let runningApps = Dictionary(
            NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        var results: [WindowInfo] = []
        for entry in rawList {
            guard let info = parseWindowInfo(entry: entry, runningApps: runningApps) else {
                continue
            }
            if let filter = appFilter?.lowercased(), !filter.isEmpty {
                let hay = "\(info.appName) \(info.bundleId ?? "") \(info.title)".lowercased()
                if !hay.contains(filter) {
                    continue
                }
            }
            results.append(info)
        }
        return results
    }

    static func findWindow(windowId: UInt32) -> WindowInfo? {
        return findWindowSingle(windowId: windowId) ?? listWindows(appFilter: nil).first(where: { $0.windowId == windowId })
    }

    static func findWindowSingle(windowId: UInt32) -> WindowInfo? {
        guard let rawList = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(windowId)) as? [[String: Any]],
              let entry = rawList.first else {
            return nil
        }
        let pid = entry[kCGWindowOwnerPID as String] as? Int32
        var runningApps: [Int32: NSRunningApplication] = [:]
        if let pid, let app = NSRunningApplication(processIdentifier: pid) {
            runningApps[pid] = app
        }
        guard let info = parseWindowInfo(entry: entry, runningApps: runningApps),
              info.isOnScreen else {
            return nil
        }
        return info
    }

    private static func parseWindowInfo(
        entry: [String: Any],
        runningApps: [Int32: NSRunningApplication]
    ) -> WindowInfo? {
        guard let windowId = entry[kCGWindowNumber as String] as? UInt32,
              let pid = entry[kCGWindowOwnerPID as String] as? Int32,
              let boundsDict = entry[kCGWindowBounds as String] as? [String: Any],
              let rect = CGRect(dictionaryRepresentation: boundsDict as CFDictionary) else {
            return nil
        }

        // Skip tiny helper/status windows
        if rect.width < 40 || rect.height < 40 {
            return nil
        }

        let layer = (entry[kCGWindowLayer as String] as? Int) ?? 0
        if layer != 0 {
            return nil
        }

        let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? Bool) ?? false
        let ownerName = (entry[kCGWindowOwnerName as String] as? String) ?? ""
        let title = (entry[kCGWindowName as String] as? String) ?? ""
        let app = runningApps[pid]
        let appName = app?.localizedName ?? ownerName
        let bundleId = app?.bundleIdentifier

        return WindowInfo(
            windowId: windowId,
            pid: pid,
            appName: appName,
            bundleId: bundleId,
            title: title,
            bounds: RectBox(x: rect.origin.x, y: rect.origin.y, w: rect.width, h: rect.height),
            isOnScreen: isOnScreen,
            layer: layer
        )
    }

    static func isApplicationFrontmost(pid: Int32) -> Bool {
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
    }

    static func rawOnScreenWindows() -> [RawWindowEntry] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let rawList = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return []
        }
        var entries: [RawWindowEntry] = []
        entries.reserveCapacity(rawList.count)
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
            entries.append(RawWindowEntry(
                windowId: wid,
                pid: pid,
                bounds: RectBox(x: rect.origin.x, y: rect.origin.y, w: rect.width, h: rect.height),
                isOnScreen: isOnScreen,
                layer: layer,
                alpha: alpha
            ))
        }
        return entries
    }

    static func isPointOccluded(_ point: Point2D, targetWindowId: UInt32, in entries: [RawWindowEntry]) -> Bool {
        let cgPoint = CGPoint(x: point.x, y: point.y)
        for entry in entries {
            if entry.windowId == targetWindowId {
                return false
            }
            // Exclude desktop elements (<0) and high system overlays (>=1000), transparent, off-screen, or tiny items;
            // DO include same-PID windows stacked ahead of targetWindowId!
            if entry.layer < 0 || entry.layer >= 1000 || !entry.isOnScreen || entry.alpha <= 0.01 {
                continue
            }
            if entry.bounds.w < 40 || entry.bounds.h < 40 {
                continue
            }
            let rect = CGRect(x: entry.bounds.x, y: entry.bounds.y, width: entry.bounds.w, height: entry.bounds.h)
            if rect.contains(cgPoint) {
                return true
            }
        }
        // Target window itself was not found in the on-screen window list
        return true
    }

    static func isPointOccluded(_ point: Point2D, targetWindowId: UInt32) -> Bool {
        return isPointOccluded(point, targetWindowId: targetWindowId, in: rawOnScreenWindows())
    }

    static func isAnotherSamePidWindowAhead(
        targetWindowId: UInt32,
        ownerPid: Int32,
        in entries: [RawWindowEntry]
    ) -> Bool {
        for entry in entries {
            if entry.windowId == targetWindowId {
                return false
            }
            if entry.pid == ownerPid &&
               entry.layer == 0 &&
               entry.isOnScreen &&
               entry.alpha > 0.01 &&
               entry.bounds.w >= 40 &&
               entry.bounds.h >= 40 {
                return true
            }
        }
        return true
    }

    private static func asAXValue(_ ref: CFTypeRef) -> AXValue? {
        guard CFGetTypeID(ref) == AXValueGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: AXValue.self)
    }

    private static func asAXElement(_ ref: CFTypeRef) -> AXUIElement? {
        guard CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    private static func axStringAttr(_ el: AXUIElement, _ attr: String) -> String? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &value)
        guard err == .success else { return nil }
        return value as? String
    }

    private static func axRectAttr(_ el: AXUIElement) -> RectBox? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posCF = posRef,
              let sizeCF = sizeRef,
              let posAX = asAXValue(posCF),
              let sizeAX = asAXValue(sizeCF) else {
            return nil
        }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX, .cgPoint, &point),
              AXValueGetValue(sizeAX, .cgSize, &size),
              size.width > 0, size.height > 0 else {
            return nil
        }
        return RectBox(x: point.x, y: point.y, w: size.width, h: size.height)
    }

    private static func axElementArrayAttr(_ el: AXUIElement, _ attr: String) -> [AXUIElement] {
        var ref: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(el, attr as CFString, &ref)
        guard err == .success, let arr = ref as? [AXUIElement] else {
            return []
        }
        return arr
    }

    private static func boundsMatch(_ a: RectBox, _ b: RectBox, tolerance: Double = 8.0) -> Bool {
        return abs(a.x - b.x) <= tolerance &&
            abs(a.y - b.y) <= tolerance &&
            abs(a.w - b.w) <= tolerance &&
            abs(a.h - b.h) <= tolerance
    }

    static func selectTargetWindowIndex(
        candidates: [AXWindowCandidate],
        targetBounds: RectBox,
        targetTitle: String?
    ) -> AXWindowSelection {
        let wbCG = CGRect(x: targetBounds.x, y: targetBounds.y, width: targetBounds.w, height: targetBounds.h)
        let normalizedTargetTitle = targetTitle?.trimmingCharacters(in: .whitespacesAndNewlines)

        struct ScoredCandidate {
            let index: Int
            let score: Double
            let titleMatched: Bool
        }

        var scored: [ScoredCandidate] = []
        for cand in candidates {
            let winCG = CGRect(x: cand.bounds.x, y: cand.bounds.y, width: cand.bounds.w, height: cand.bounds.h)
            let inter = winCG.intersection(wbCG)
            guard !inter.isNull, !inter.isEmpty, inter.width > 0, inter.height > 0 else {
                continue
            }
            let interArea = Double(inter.width * inter.height)
            let unionArea = Double(winCG.width * winCG.height + wbCG.width * wbCG.height) - interArea
            let iou = unionArea > 0 ? interArea / unionArea : 0
            guard iou >= 0.5 else {
                continue
            }
            let originDelta = abs(cand.bounds.x - targetBounds.x) + abs(cand.bounds.y - targetBounds.y)
            let sizeDelta = abs(cand.bounds.w - targetBounds.w) + abs(cand.bounds.h - targetBounds.h)
            let titleMatched: Bool
            if let t = normalizedTargetTitle, !t.isEmpty,
               let candT = cand.title?.trimmingCharacters(in: .whitespacesAndNewlines),
               candT == t {
                titleMatched = true
            } else {
                titleMatched = false
            }
            let score = iou * 1000.0 - originDelta * 0.01 - sizeDelta * 0.01 + (titleMatched ? 500.0 : 0.0)
            scored.append(ScoredCandidate(index: cand.index, score: score, titleMatched: titleMatched))
        }

        guard !scored.isEmpty else {
            return .none
        }

        scored.sort { $0.score > $1.score }
        if scored.count >= 2 {
            let first = scored[0]
            let second = scored[1]
            let uniquelyDisambiguatedByTitle = first.titleMatched && !second.titleMatched
            if !uniquelyDisambiguatedByTitle && abs(first.score - second.score) < 50.0 {
                return .ambiguous
            }
        }

        return .matched(scored[0].index)
    }

    static func verifyPointerTarget(
        at point: Point2D,
        targetWindowId: UInt32,
        ownerPid: Int32,
        expectedBounds: RectBox,
        expectedTitle: String?
    ) -> String? {
        if isPointOccluded(point, targetWindowId: targetWindowId) {
            return "Target coordinate is occluded by another window"
        }

        if AXIsProcessTrusted() {
            let systemWide = AXUIElementCreateSystemWide()
            var hitRef: AXUIElement?
            let err = AXUIElementCopyElementAtPosition(systemWide, Float(point.x), Float(point.y), &hitRef)
            if err == .success, let hitEl = hitRef {
                var hitPid: pid_t = 0
                if AXUIElementGetPid(hitEl, &hitPid) == .success, hitPid != ownerPid {
                    return "Pointer hit-test resolved to another process (pid \(hitPid))"
                }
                var winRef: CFTypeRef?
                if AXUIElementCopyAttributeValue(hitEl, kAXWindowAttribute as CFString, &winRef) == .success,
                   let winCF = winRef,
                   let hitWindow = asAXElement(winCF),
                   let hitWinBox = axRectAttr(hitWindow) {
                    if !boundsMatch(hitWinBox, expectedBounds, tolerance: 8.0) {
                        return "Pointer hit-test resolved to a different window of the target application"
                    }
                    if let expectedT = expectedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !expectedT.isEmpty,
                       let hitTitle = axStringAttr(hitWindow, kAXTitleAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !hitTitle.isEmpty,
                       hitTitle != expectedT {
                        return "Pointer hit-test resolved to a differently titled window"
                    }
                }
            }
        }

        return nil
    }

    static func verifyWindowKeyboardFocus(
        targetWindowId: UInt32,
        ownerPid: Int32,
        expectedBounds: RectBox,
        expectedTitle: String?
    ) -> String? {
        guard isApplicationFrontmost(pid: ownerPid) else {
            return "Target application is not frontmost for keyboard input"
        }

        let entries = rawOnScreenWindows()
        if isAnotherSamePidWindowAhead(targetWindowId: targetWindowId, ownerPid: ownerPid, in: entries) {
            return "Bound window is not the frontmost window of the target application"
        }

        guard AXIsProcessTrusted() else {
            return "Accessibility permission is required to confirm keyboard window focus"
        }

        let appEl = AXUIElementCreateApplication(ownerPid)
        var focusedRef: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(appEl, kAXFocusedWindowAttribute as CFString, &focusedRef)
        guard err == .success, let focusedCF = focusedRef, let focusedWin = asAXElement(focusedCF) else {
            return "Unable to confirm focused window via Accessibility"
        }

        guard let focusedBounds = axRectAttr(focusedWin),
              boundsMatch(focusedBounds, expectedBounds, tolerance: 4.0) else {
            return "Focused window bounds do not match bound recording window"
        }

        if let expectedT = expectedTitle?.trimmingCharacters(in: .whitespacesAndNewlines),
           !expectedT.isEmpty,
           let focusedTitle = axStringAttr(focusedWin, kAXTitleAttribute as String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !focusedTitle.isEmpty,
           focusedTitle != expectedT {
            return "Focused window title does not match bound recording window"
        }

        // Disambiguate against stacked identical-bounds windows of the same application
        let axWindows = axElementArrayAttr(appEl, kAXWindowsAttribute as String)
        if !axWindows.isEmpty {
            let candidates = axWindows.enumerated().compactMap { idx, winEl -> AXWindowCandidate? in
                guard let box = axRectAttr(winEl) else { return nil }
                return AXWindowCandidate(index: idx, title: axStringAttr(winEl, kAXTitleAttribute as String), bounds: box)
            }
            switch selectTargetWindowIndex(candidates: candidates, targetBounds: expectedBounds, targetTitle: expectedTitle) {
            case .matched(let idx):
                if !CFEqual(focusedWin, axWindows[idx]) {
                    return "Focused AX window does not match bound recording window"
                }
            case .ambiguous:
                return "Bound window focus is ambiguous across overlapping windows of the same app"
            case .none:
                return "Unable to match focused AX window to bound recording window"
            }
        }

        return nil
    }

    static func clippedNormalizedBounds(elementRect: RectBox, windowBounds: RectBox) -> RectBox? {
        guard windowBounds.w > 0, windowBounds.h > 0, elementRect.w > 0, elementRect.h > 0 else {
            return nil
        }
        let elCG = CGRect(x: elementRect.x, y: elementRect.y, width: elementRect.w, height: elementRect.h)
        let winCG = CGRect(x: windowBounds.x, y: windowBounds.y, width: windowBounds.w, height: windowBounds.h)
        let inter = elCG.intersection(winCG)
        guard !inter.isNull, !inter.isEmpty, inter.width > 0, inter.height > 0 else {
            return nil
        }
        return RectBox(
            x: max(0.0, min(1.0, (inter.origin.x - winCG.origin.x) / winCG.width)),
            y: max(0.0, min(1.0, (inter.origin.y - winCG.origin.y) / winCG.height)),
            w: max(0.0, min(1.0, inter.width / winCG.width)),
            h: max(0.0, min(1.0, inter.height / winCG.height))
        )
    }

    static func inspectAccessibilityStrict(
        pid: Int32,
        windowBounds: RectBox?,
        windowTitle: String? = nil,
        query: String?,
        maxDepth: Int = 6,
        limit: Int = 150
    ) -> Result<[AXNodeInfo], AXInspectFailure> {
        guard AXIsProcessTrusted() else {
            return .failure(.permissionDenied)
        }

        let appElement = AXUIElementCreateApplication(pid)
        var collected: [AXNodeInfo] = []
        var visitedCount = 0
        let normalizedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func walk(_ el: AXUIElement, depth: Int) {
            if depth > maxDepth || collected.count >= limit || visitedCount > 3000 {
                return
            }
            visitedCount += 1

            let role = axStringAttr(el, kAXRoleAttribute as String) ?? "AXUnknown"
            let box = axRectAttr(el)

            // If scanning from appElement fallback and encountering another AXWindow outside target bounds, prune subtree
            if let wb = windowBounds, depth > 0, role == (kAXWindowRole as String), let box {
                if clippedNormalizedBounds(elementRect: box, windowBounds: wb) == nil {
                    return
                }
            }

            let subrole = axStringAttr(el, kAXSubroleAttribute as String)
            let title = axStringAttr(el, kAXTitleAttribute as String)
            let desc = axStringAttr(el, kAXDescriptionAttribute as String)
            let identifier = axStringAttr(el, kAXIdentifierAttribute as String)

            if let box {
                let norm: RectBox?
                let hasValidPlacement: Bool
                if let wb = windowBounds {
                    norm = clippedNormalizedBounds(elementRect: box, windowBounds: wb)
                    hasValidPlacement = norm != nil
                } else {
                    norm = nil
                    hasValidPlacement = true
                }

                if hasValidPlacement {
                    let matches: Bool
                    if let q = normalizedQuery, !q.isEmpty {
                        let text = [role, subrole, title, desc, identifier]
                            .compactMap { $0 }
                            .joined(separator: " ")
                            .lowercased()
                        matches = text.contains(q)
                    } else {
                        matches = (title != nil || desc != nil || identifier != nil)
                    }

                    if matches {
                        collected.append(AXNodeInfo(
                            role: role,
                            subrole: subrole,
                            title: title,
                            description: desc,
                            identifier: identifier,
                            bounds: box,
                            normalizedBounds: norm
                        ))
                    }
                }
            }

            for child in axElementArrayAttr(el, kAXChildrenAttribute as String) {
                if collected.count >= limit { break }
                walk(child, depth: depth + 1)
            }
        }

        if let wb = windowBounds {
            let axWindows = axElementArrayAttr(appElement, kAXWindowsAttribute as String)
            if !axWindows.isEmpty {
                let candidates = axWindows.enumerated().compactMap { idx, winEl -> AXWindowCandidate? in
                    guard let box = axRectAttr(winEl) else { return nil }
                    return AXWindowCandidate(index: idx, title: axStringAttr(winEl, kAXTitleAttribute as String), bounds: box)
                }
                switch selectTargetWindowIndex(candidates: candidates, targetBounds: wb, targetTitle: windowTitle) {
                case .matched(let idx):
                    walk(axWindows[idx], depth: 0)
                    return .success(collected)
                case .ambiguous:
                    return .failure(.ambiguousWindow("Multiple AX windows ambiguously match the bound recording window"))
                case .none:
                    return .success([])
                }
            }
        }

        walk(appElement, depth: 0)
        return .success(collected)
    }

    static func inspectAccessibility(
        pid: Int32,
        windowBounds: RectBox?,
        windowTitle: String? = nil,
        query: String?,
        maxDepth: Int = 6,
        limit: Int = 150
    ) -> [AXNodeInfo] {
        switch inspectAccessibilityStrict(
            pid: pid,
            windowBounds: windowBounds,
            windowTitle: windowTitle,
            query: query,
            maxDepth: maxDepth,
            limit: limit
        ) {
        case .success(let nodes):
            return nodes
        case .failure:
            return []
        }
    }
}
