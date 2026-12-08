import Foundation

enum StudioCameraPlanEditorSelfTests {
    @MainActor
    static func run() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("camera-editor-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        try testManualZoomShapeAndScaleAnchors(sessionDir: dir)
        try testFocusMovePreservesHoldAndFollow(sessionDir: dir)
        try testShortGapDoesNotAddOverlappingMove(sessionDir: dir)

        let plan: [String: Any] = [
            "schemaVersion": 1,
            "sessionId": "camera-editor-test",
            "durationMs": 5000,
            "fps": 30,
            "zoomSegments": [
                segment(id: "auto-left", start: 500, end: 1200, x: 0.2, triggers: ["a1"]),
                segment(id: "auto-right", start: 3000, end: 3800, x: 0.8, triggers: ["a2"]),
            ],
            "cursorTrack": [["tMs": 1000, "x": 0.2, "y": 0.5, "click": true]],
            "masks": [["id": "private", "startMs": 0, "endMs": 4000, "bbox": ["x": 0.1, "y": 0.1, "w": 0.2, "h": 0.2], "style": "solid", "color": "#000000"]],
        ]
        try JSONSerialization.data(withJSONObject: plan, options: [.sortedKeys]).write(to: dir.appendingPathComponent("camera_plan.json"))

        let store = StudioCameraPlanEditorStore(sessionDir: dir, durationMs: 5000, segments: [
            StudioZoomSegment(id: "auto-left", startMs: 500, endMs: 1200, reason: "automatic", points: [
                StudioZoomPoint(tMs: 500, x: 0.2, y: 0.5, scale: 1.0, easing: "easeInOutCubic"),
                StudioZoomPoint(tMs: 1200, x: 0.2, y: 0.5, scale: 1.7, easing: "easeInOutCubic"),
            ]),
            StudioZoomSegment(id: "auto-right", startMs: 3000, endMs: 3800, reason: "automatic", points: [
                StudioZoomPoint(tMs: 3000, x: 0.8, y: 0.5, scale: 1.0, easing: "easeInOutCubic"),
                StudioZoomPoint(tMs: 3800, x: 0.8, y: 0.5, scale: 1.8, easing: "easeInOutCubic"),
            ]),
        ])

        store.select("auto-left")
        store.moveSelected(by: 200)
        store.changeDuration(by: 300)
        store.changeScale(by: 0.2)
        store.setSelectedFocus(x: 0.35, y: 0.65, at: 800)
        guard store.segments.first(where: { $0.id == "auto-right" })?.startMs == 3000 else {
            throw CaptureBridgeError.processFailed("Editing the left camera move changed the independent right move")
        }
        let changed = store.selectedSegment
        store.undo()
        guard store.selectedSegment?.points.first?.x == 0.2 else {
            throw CaptureBridgeError.processFailed("Camera edit undo did not restore the original focus")
        }
        store.redo()
        guard store.selectedSegment == changed else {
            throw CaptureBridgeError.processFailed("Camera edit redo did not restore the edited move")
        }

        store.add(at: 4500)
        guard store.segments.count == 3 else { throw CaptureBridgeError.processFailed("Adding a camera move failed") }
        store.removeSelected()
        guard store.segments.count == 2 else { throw CaptureBridgeError.processFailed("Removing a camera move failed") }
        store.select("auto-left")
        try store.save()

        let saved = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("camera_plan.json"))) as! [String: Any]
        let savedMoves = saved["zoomSegments"] as! [[String: Any]]
        guard savedMoves.first(where: { $0["id"] as? String == "auto-left" })?["startMs"] as? Int == 700,
              savedMoves.first(where: { $0["id"] as? String == "auto-right" })?["startMs"] as? Int == 3000,
              savedMoves.first(where: { $0["id"] as? String == "auto-left" })?["triggerActionIds"] as? [String] == ["a1"],
              saved["masks"] != nil, saved["cursorTrack"] != nil,
              saved["editorCameraPlanOverride"] as? Bool == true,
              !store.isDirty else {
            throw CaptureBridgeError.processFailed("Saving camera edits lost untouched plan data or left dirty state")
        }

        let reopened = StudioCameraPlanEditorStore(sessionDir: dir, durationMs: 5000, segments: try JSONDecoder().decode(StudioCameraPlan.self, from: Data(contentsOf: dir.appendingPathComponent("camera_plan.json"))).zoomSegments)
        guard reopened.segments == store.segments,
              reopened.cameraSample(at: 800).x > 0.2,
              reopened.cameraSample(at: 800).scale > 1 else {
            throw CaptureBridgeError.processFailed("Reopened camera edits do not produce the saved preview transform")
        }
    }

    @MainActor
    private static func testManualZoomShapeAndScaleAnchors(sessionDir: URL) throws {
        let store = StudioCameraPlanEditorStore(sessionDir: sessionDir, durationMs: 1000, segments: [])
        store.add(at: 500)
        guard let segment = store.selectedSegment, segment.points.count == 4,
              let first = segment.points.first, let push = segment.points.dropFirst().first,
              let hold = segment.points.dropFirst(2).first, let last = segment.points.last,
              first.scale == 1, push.scale == 1.8, hold.scale == 1.8, last.scale == 1,
              segment.points.map(\.tMs) == [segment.startMs, segment.startMs + 200, segment.endMs - 200, segment.endMs],
              store.cameraSample(at: segment.startMs + 400).scale == 1.8 else {
            throw CaptureBridgeError.processFailed("New manual camera move must push in, hold, then return to its 1× end anchor")
        }

        store.changeScale(by: -0.1)
        store.changeScale(by: -0.1)
        store.changeScale(by: -0.1)
        store.changeScale(by: -0.1)
        store.changeScale(by: -0.1)
        store.changeScale(by: -0.1)
        store.changeScale(by: -0.1)
        store.changeScale(by: -0.1)
        guard let reduced = store.selectedSegment,
              reduced.points.first?.scale == 1, reduced.points.last?.scale == 1,
              reduced.points.dropFirst().dropLast().allSatisfy({ $0.scale == 1 }) else {
            throw CaptureBridgeError.processFailed("Reducing a manual camera move to 1× must retain its first and last anchors")
        }
        store.changeScale(by: 0.1)
        guard let raised = store.selectedSegment,
              raised.points.first?.scale == 1, raised.points.last?.scale == 1,
              raised.points.dropFirst().dropLast().allSatisfy({ $0.scale > 1 }) else {
            throw CaptureBridgeError.processFailed("A flattened 1× manual camera move must still be able to zoom in again")
        }
    }

    @MainActor
    private static func testFocusMovePreservesHoldAndFollow(sessionDir: URL) throws {
        let selected = StudioZoomSegment(id: "selected", startMs: 100, endMs: 900, reason: "manual", points: [
            StudioZoomPoint(tMs: 100, x: 0.2, y: 0.3, scale: 1, easing: "linear"),
            StudioZoomPoint(tMs: 300, x: 0.4, y: 0.5, scale: 2, easing: "linear"),
            StudioZoomPoint(tMs: 600, x: 0.4, y: 0.5, scale: 2, easing: "linear"),
            StudioZoomPoint(tMs: 900, x: 0.7, y: 0.8, scale: 1, easing: "linear"),
        ])
        let neighbor = StudioZoomSegment(id: "neighbor", startMs: 1000, endMs: 1200, reason: "automatic", points: [
            StudioZoomPoint(tMs: 1000, x: 0.8, y: 0.2, scale: 1, easing: "easeInOutCubic"),
            StudioZoomPoint(tMs: 1200, x: 0.9, y: 0.25, scale: 1.7, easing: "easeInOutCubic"),
        ])
        let store = StudioCameraPlanEditorStore(sessionDir: sessionDir, durationMs: 2000, segments: [selected, neighbor])
        store.select("selected")
        store.setSelectedFocus(x: 0.6, y: 0.7, at: 500)

        guard let changed = store.selectedSegment,
              abs(store.cameraSample(at: 500).x - 0.6) < 0.000_001,
              abs(store.cameraSample(at: 500).y - 0.7) < 0.000_001,
              changed.points[1].x == changed.points[2].x,
              changed.points[1].y == changed.points[2].y,
              abs((changed.points[3].x - changed.points[2].x) - (selected.points[3].x - selected.points[2].x)) < 0.000_001,
              abs((changed.points[3].y - changed.points[2].y) - (selected.points[3].y - selected.points[2].y)) < 0.000_001,
              store.segments.first(where: { $0.id == "neighbor" }) == neighbor else {
            throw CaptureBridgeError.processFailed("Moving a camera focus must preserve its hold and follow path without changing neighboring moves")
        }
    }

    @MainActor
    private static func testShortGapDoesNotAddOverlappingMove(sessionDir: URL) throws {
        let left = StudioZoomSegment(id: "left", startMs: 100, endMs: 200, reason: "automatic", points: [
            StudioZoomPoint(tMs: 100, x: 0.3, y: 0.5, scale: 1, easing: "linear"),
            StudioZoomPoint(tMs: 200, x: 0.3, y: 0.5, scale: 1.5, easing: "linear"),
        ])
        let right = StudioZoomSegment(id: "right", startMs: 250, endMs: 800, reason: "automatic", points: [
            StudioZoomPoint(tMs: 250, x: 0.7, y: 0.5, scale: 1, easing: "linear"),
            StudioZoomPoint(tMs: 800, x: 0.7, y: 0.5, scale: 1.5, easing: "linear"),
        ])
        let store = StudioCameraPlanEditorStore(sessionDir: sessionDir, durationMs: 1000, segments: [left, right])
        store.add(at: 225)
        guard store.segments == [left, right], !store.canUndo else {
            throw CaptureBridgeError.processFailed("Adding a move inside a gap shorter than 100 ms must not create an overlapping camera segment")
        }
    }

    private static func segment(id: String, start: Int, end: Int, x: Double, triggers: [String]) -> [String: Any] {
        ["id": id, "startMs": start, "endMs": end, "reason": "automatic", "triggerActionIds": triggers,
         "points": [["tMs": start, "x": x, "y": 0.5, "scale": 1.0, "easing": "easeInOutCubic"],
                    ["tMs": end, "x": x, "y": 0.5, "scale": 1.7, "easing": "easeInOutCubic"]]]
    }
}
