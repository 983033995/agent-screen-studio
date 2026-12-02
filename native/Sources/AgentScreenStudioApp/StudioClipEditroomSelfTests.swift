import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreVideo
import Foundation

struct StudioClipTestCaseResult: Encodable {
    let name: String
    let passed: Bool
    let detail: String?
}

struct StudioClipTestReport: Encodable {
    let ok: Bool
    let passed: Int
    let failed: Int
    let tests: [StudioClipTestCaseResult]
}

enum StudioClipEditroomSelfTests {
    static func runAllSyncCases() -> [(String, () throws -> Void)] {
        [
            ("editroom_v1_backward_compat_and_corrupt_draft_handling", testV1BackwardCompatibilityAndErrors),
            ("editroom_split_duplicate_reorder_speed_color_transition_persistence", testDraftMutationsAndPersistence),
            ("editroom_color_filter_warmth_cool_mono_pixels", testCoreImageColorFilterMath),
            ("editroom_timeline_mapping_zoom_alignment_and_transition_caps", testTimelineMappingAndCaps),
        ]
    }

    static func runAllAsyncCases() -> [(String, () async throws -> Void)] {
        [
            ("privacy_copy_rechecks_recorded_masks_and_never_falls_back_to_source", testPrivacyCopy),
            ("editroom_privacy_track_preview_save_and_rejection", testPrivacyProtection),
            ("editroom_store_undo_redo_and_coalescing", testStoreUndoRedoAndCoalescing),
            ("editroom_real_mov_composition_audio_sync_and_mp4_export", testRealCompositionAndExport),
            ("editroom_named_audio_lanes_and_mutes", testNamedAudioLanes),
            ("editroom_production_cross_dissolve_keeps_named_audio_sources", testProductionCrossDissolveKeepsNamedAudioSources),
            ("editroom_video_only_mov_export_succeeds_without_audio", testVideoOnlyMovExport),
            ("editroom_store_preview_persistence_export_consistency", testStoreRealPreviewPersistenceAndExport),
        ]
    }

    static func runAllAndReport() async -> Int32 {
        var results: [StudioClipTestCaseResult] = []
        var failed = 0

        for (name, fn) in runAllSyncCases() {
            do {
                try fn()
                results.append(StudioClipTestCaseResult(name: name, passed: true, detail: nil))
            } catch {
                failed += 1
                results.append(StudioClipTestCaseResult(name: name, passed: false, detail: error.localizedDescription))
            }
        }

        for (name, fn) in runAllAsyncCases() {
            do {
                try await fn()
                results.append(StudioClipTestCaseResult(name: name, passed: true, detail: nil))
            } catch {
                failed += 1
                results.append(StudioClipTestCaseResult(name: name, passed: false, detail: error.localizedDescription))
            }
        }

        let report = StudioClipTestReport(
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

    private static func assertCondition(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw CaptureBridgeError.processFailed(message)
        }
    }

    // MARK: - Sync Tests

    private static func testV1BackwardCompatibilityAndErrors() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("editroom-v1-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        // 1. Missing file -> default unedited draft
        let missing = try StudioClipDraft.load(from: dir, durationMs: 4000)
        try assertCondition(missing.clips.count == 1 && !missing.isModified, "Missing edit-draft.json should yield unedited draft")
        try assertCondition(missing.keptDurationMs == 4000 && missing.cutDurationMs == 0, "Unedited draft durations mismatch")

        // 2. Legacy null file
        let draftURL = dir.appendingPathComponent("edit-draft.json")
        try Data("null".utf8).write(to: draftURL)
        let nullLoaded = try StudioClipDraft.load(from: dir, durationMs: 4000)
        try assertCondition(nullLoaded == missing, "Legacy null edit-draft.json must load cleanly")

        // 3. Legacy v1 JSON array
        let v1JSON = "[{\"startMs\":0,\"endMs\":1000},{\"startMs\":2400,\"endMs\":4000}]"
        try Data(v1JSON.utf8).write(to: draftURL)
        let v1Loaded = try StudioClipDraft.load(from: dir, durationMs: 4000)
        try assertCondition(v1Loaded.isV1RangeCompatible && !v1Loaded.hasEditroomV2Edits, "v1 array draft must remain v1 compatible")
        try assertCondition(v1Loaded.keptDurationMs == 2600 && v1Loaded.cutDurationMs == 1400, "v1 kept/cut duration mismatch")
        try assertCondition(v1Loaded.mapSourceToOutputMs(1800) == 1000, "Source point in cut gap must map to join")
        try assertCondition(v1Loaded.mapOutputToSourceMs(1000) == 2400, "Join output point must map to start of next clip")

        // Re-saving a v1-compatible draft must preserve v1 array format
        try v1Loaded.save(to: dir)
        let resavedData = try Data(contentsOf: draftURL)
        let decodedAsV1 = try JSONDecoder().decode([StudioSourceRange]?.self, from: resavedData)
        try assertCondition(decodedAsV1?.count == 2, "v1-compatible draft should save in backwards-compatible v1 array format")

        // 4. Corrupt JSON and unsupported v2 version must throw
        try Data("{corrupt".utf8).write(to: draftURL)
        var didThrowCorrupt = false
        do { _ = try StudioClipDraft.load(from: dir, durationMs: 4000) } catch { didThrowCorrupt = true }
        try assertCondition(didThrowCorrupt, "Corrupt edit-draft.json must throw")

        try Data("{\"version\":99,\"clips\":[]}".utf8).write(to: draftURL)
        var didThrowUnsupported = false
        do { _ = try StudioClipDraft.load(from: dir, durationMs: 4000) } catch { didThrowUnsupported = true }
        try assertCondition(didThrowUnsupported, "Unsupported draft version must throw")
    }

    private static func testDraftMutationsAndPersistence() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("editroom-v2-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        var draft = StudioClipDraft(durationMs: 4000)
        try draft.split(at: 1000)
        try assertCondition(draft.clips.count == 2, "Split should yield 2 clips")

        // Duplicate clip 0 -> [0..1000, 0..1000, 1000..4000]
        let dupIndex = try draft.duplicateClip(at: 0)
        try assertCondition(dupIndex == 1 && draft.clips.count == 3, "Duplicate should insert at index 1")
        try assertCondition(draft.clips[0].id != draft.clips[1].id, "Duplicated clip must have distinct UUID")
        try assertCondition(draft.keptDurationMs == 5000, "Duplicating 1000ms clip should yield 5000ms output")

        // Split specifically the second duplicate copy (index 1) at 400ms -> [0..1000, 0..400, 400..1000, 1000..4000]
        try draft.splitClip(at: 1, sourceMs: 400)
        try assertCondition(draft.clips.count == 4, "Splitting duplicated clip should yield 4 clips")
        try assertCondition(draft.clips[0].sourceRange == StudioSourceRange(startMs: 0, endMs: 1000), "First copy must stay intact")
        try assertCondition(draft.clips[1].sourceRange == StudioSourceRange(startMs: 0, endMs: 400), "Split left half mismatch")
        try assertCondition(draft.clips[2].sourceRange == StudioSourceRange(startMs: 400, endMs: 1000), "Split right half mismatch")

        // Reorder last clip [1000..4000] to index 0
        try draft.moveClip(from: 3, to: 0)
        try assertCondition(draft.clips[0].sourceRange == StudioSourceRange(startMs: 1000, endMs: 4000), "Move clip to front failed")

        // Speed 2.0x on clip 0 (3000ms -> 1500ms)
        try draft.setSpeed(2.0, forClipAt: 0)
        try assertCondition(draft.clips[0].outputDurationMs == 1500, "2.0x speed output duration mismatch")

        // Reject speed that produces sub-34ms output
        var tinyDraft = StudioClipDraft(durationMs: 100)
        try tinyDraft.split(at: 50)
        var threwSubFrame = false
        do { try tinyDraft.setSpeed(3.0, forClipAt: 0) } catch { threwSubFrame = true }
        try assertCondition(threwSubFrame, "Speed reducing clip below 34ms output must fail")

        // Color grade & transitions
        try draft.setColorGrade(StudioColorPreset.warm.defaultGrade, forClipAt: 0)
        try draft.setTransitionOut(StudioClipTransition(kind: .crossDissolve, durationMs: 300), forClipAt: 0)
        try draft.setTransitionOut(StudioClipTransition(kind: .fadeToBlack, durationMs: 250), forClipAt: 1)

        // Move clip 0 (with transitionOut) to last slot -> trailing transitionOut must normalize to .none
        var trailingCheck = draft
        try trailingCheck.moveClip(from: 0, to: 3)
        try assertCondition(trailingCheck.clips[3].transitionOut.isNone, "Last clip trailing transitionOut must be cleared")

        // Save v2 & reload round-trip
        try assertCondition(draft.hasEditroomV2Edits && !draft.isV1RangeCompatible, "Draft should serialize as v2")
        try draft.save(to: dir)
        let reopened = try StudioClipDraft.load(from: dir, durationMs: 4000)
        try assertCondition(reopened == draft, "v2 Editroom draft did not survive save/reload round-trip")
        try assertCondition(reopened.clips[0].colorGrade.approxEquals(StudioColorPreset.warm.defaultGrade), "Color grade not persisted")
        try assertCondition(reopened.clips[0].transitionOut == StudioClipTransition(kind: .crossDissolve, durationMs: 300), "Transition not persisted")
    }

    private static func testCoreImageColorFilterMath() throws {
        let context = CIContext(options: [.workingColorSpace: CGColorSpaceCreateDeviceRGB()])
        let extent = CGRect(x: 0, y: 0, width: 8, height: 8)
        let neutralGray = CIImage(color: CIColor(red: 0.5, green: 0.5, blue: 0.5, alpha: 1.0)).cropped(to: extent)

        func sampleRGB(_ img: CIImage) throws -> (r: UInt8, g: UInt8, b: UInt8) {
            var buf = [UInt8](repeating: 0, count: 8 * 8 * 4)
            context.render(img, toBitmap: &buf, rowBytes: 8 * 4, bounds: extent, format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
            return (buf[0], buf[1], buf[2])
        }

        let warmImg = StudioClipColorFilter.apply(grade: StudioColorPreset.warm.defaultGrade, to: neutralGray)
        let warmPx = try sampleRGB(warmImg)
        try assertCondition(warmPx.r > warmPx.b, "Warm preset must shift neutral gray toward red/amber (got R=\(warmPx.r), B=\(warmPx.b))")

        let coolImg = StudioClipColorFilter.apply(grade: StudioColorPreset.cool.defaultGrade, to: neutralGray)
        let coolPx = try sampleRGB(coolImg)
        try assertCondition(coolPx.b > coolPx.r, "Cool preset must shift neutral gray toward blue (got R=\(coolPx.r), B=\(coolPx.b))")

        let red = CIImage(color: CIColor(red: 0.9, green: 0.2, blue: 0.2, alpha: 1.0)).cropped(to: extent)
        let monoImg = StudioClipColorFilter.apply(grade: StudioColorPreset.mono.defaultGrade, to: red)
        let monoPx = try sampleRGB(monoImg)
        try assertCondition(abs(Int(monoPx.r) - Int(monoPx.g)) <= 2 && abs(Int(monoPx.g) - Int(monoPx.b)) <= 2,
                            "Mono preset must desaturate color channels equally (got \(monoPx))")

        let faded = StudioClipColorFilter.fadeAgainstBlack(image: neutralGray, visibility: 0.0)
        let fadedPx = try sampleRGB(faded)
        try assertCondition(fadedPx.r == 0 && fadedPx.g == 0 && fadedPx.b == 0, "Zero visibility fade must produce pure black")
    }

    private static func testTimelineMappingAndCaps() throws {
        var draft = StudioClipDraft(durationMs: 2000)
        try draft.split(at: 1000)
        try draft.setSpeed(2.0, forClipAt: 0) // 500ms output
        try draft.setTransitionOut(StudioClipTransition(kind: .crossDissolve, durationMs: 800), forClipAt: 0)

        // Effective transition is capped at 40% of shorter adjacent clip (40% of 500ms = 200ms)
        let effective = draft.effectiveTransitionMs(at: 0)
        try assertCondition(effective == 200, "Cross-dissolve must cap at 40% of shorter adjacent clip (expected 200, got \(effective))")
        try assertCondition(draft.keptDurationMs == 1300, "Total duration should be 500 + 1000 - 200 = 1300ms (got \(draft.keptDurationMs))")

        // Zoom span mapping across cut + speed + overlap
        let spans = draft.mapSourceSpanToOutputSpans(startMs: 500, endMs: 1500)
        try assertCondition(spans.count == 2, "Zoom span across boundary should map into 2 output spans")
        try assertCondition(spans[0].startOutputMs == 250 && spans[0].endOutputMs == 500, "First zoomed span mismatch: \(spans[0])")
        try assertCondition(spans[1].startOutputMs == 300 && spans[1].endOutputMs == 800, "Second zoomed span mismatch: \(spans[1])")
    }

    // MARK: - Async Tests

    @MainActor
    private static func testStoreUndoRedoAndCoalescing() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("editroom-store-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let session = storeFixtureSession(in: dir)

        let store = StudioClipEditorStore()
        store.loadSession(session)
        try await Task.sleep(for: .milliseconds(80))

        store.seekExact(toSourceMs: 1500)
        store.splitAtPlayhead()
        try assertCondition(store.draft.clips.count == 2, "Store split failed")

        store.duplicateSelectedClip()
        try assertCondition(store.draft.clips.count == 3, "Store duplicate failed")

        // Coalesced color adjustments within 700ms should produce only 1 undo step
        var grade = StudioClipColorGrade.identity
        grade.brightness = 0.1
        store.setClipColorGrade(grade, forClipAt: 1, coalesce: true)
        grade.brightness = 0.25
        store.setClipColorGrade(grade, forClipAt: 1, coalesce: true)

        let undoCountBefore = store.undoStack.count
        store.undo()
        try assertCondition(store.undoStack.count == undoCountBefore - 1, "Coalesced drag must undo in 1 step")
        try assertCondition(store.draft.clips[1].colorGrade.isIdentity, "Undo should revert coalesced color drag")

        store.redo()
        try assertCondition(abs(store.draft.clips[1].colorGrade.brightness - 0.25) < 0.001, "Redo should restore coalesced color drag")
        store.teardown()
    }

    private static func storeFixtureSession(in dir: URL) -> StudioSessionSummary {
        let manifest = StudioSessionManifest(
            schemaVersion: 1,
            sessionId: "sess_store_test",
            createdAt: "2026-12-01T10:00:00Z",
            durationMs: 4000,
            durationUs: 4_000_000,
            fps: 30,
            sourceWidth: 320,
            sourceHeight: 180,
            scaleFactor: 1.0,
            window: StudioWindowInfo(
                windowId: 1,
                pid: 1,
                appName: "TestApp",
                bundleId: "com.test.app",
                title: "TestWindow",
                bounds: StudioRectBox(x: 0, y: 0, w: 320, h: 180),
                isOnScreen: true,
                layer: 0
            ),
            showsCursor: false,
            mediaPath: "media/screen.mov",
            eventsPath: "events.jsonl",
            geometryEpochs: nil,
            captureMode: "window",
            display: nil,
            excludedBundleIds: nil
        )
        return StudioSessionSummary(
            sessionId: "sess_store_test",
            sessionDir: dir,
            manifest: manifest,
            rawVideoURL: dir.appendingPathComponent("media/screen.mov"),
            editedVideoURL: nil,
            cameraPlan: nil,
            timelineProject: nil,
            eventCount: 0,
            zoomSegmentCount: 0
        )
    }

    private static func testPrivacyCopy() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("privacy-copy-test-\(UUID())")
        let session = storeFixtureSession(in: dir)
        try FileManager.default.createDirectory(at: session.rawVideoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("synthetic raw source".utf8).write(to: session.rawVideoURL)
        let eventURL = dir.appendingPathComponent(session.manifest.eventsPath)
        let marker = #"{"seq":3,"phase":"mask","geometryEpoch":1,"space":"window_norm","bbox":{"x":0.1,"y":0.2,"w":0.3,"h":0.4}}"#
        try JSONEncoder().encode(session.manifest).write(to: dir.appendingPathComponent("manifest.json"))
        try Data().write(to: eventURL)
        func load() throws -> StudioSessionSummary {
            guard let value = StudioSessionLoader.loadSingleSession(at: dir) else {
                throw CaptureBridgeError.processFailed("Missing synthetic session")
            }
            return value
        }
        let copy = dir.deletingLastPathComponent().appendingPathComponent("privacy-copy-\(UUID()).mp4")
        defer { try? FileManager.default.removeItem(at: copy) }
        func expectCopyRefusal() async throws {
            do {
                try await StudioMovieExport.copyExistingEdit(in: dir, to: copy)
            } catch is CaptureBridgeError {
                try assertCondition(!FileManager.default.fileExists(atPath: copy.path), "Rejected copy created an output")
                return
            }
            throw CaptureBridgeError.processFailed("Unverified media was copied as a finished movie")
        }
        let rawOnly = try load()
        try assertCondition(rawOnly.preferredPlaybackURL == session.rawVideoURL && rawOnly.editedCopyURL == nil,
                            "Raw playback is available, but it is never an edited copy")
        try await expectCopyRefusal()
        try Data(marker.utf8).write(to: eventURL)
        try await expectCopyRefusal()
        let stale = dir.appendingPathComponent("screen-edited.mp4")
        try Data("synthetic previous edit".utf8).write(to: stale)
        try await expectCopyRefusal()

        // The panel can be open across a privacy edit: copy checks current files again.
        try Data().write(to: eventURL)
        let safe = try load()
        try assertCondition(safe.editedCopyURL == stale, "Unprotected finished edit should be available")
        try await StudioMovieExport.copyExistingEdit(in: dir, to: copy)
        let copied = try Data(contentsOf: copy), expected = try Data(contentsOf: stale)
        try assertCondition(copied == expected, "Copy must use the finished edit bytes")
        try FileManager.default.removeItem(at: copy)
        let trackURL = dir.appendingPathComponent(StudioPrivacyTrack.filename)
        try Data("{broken".utf8).write(to: trackURL)
        try assertCondition(safe.preferredPlaybackURL == nil && safe.editedCopyURL == nil,
                            "New sidecar must invalidate even the original summary")
        try await expectCopyRefusal()
    }

    @MainActor
    private static func testPrivacyProtection() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("privacy-store-\(UUID())")
        let session = storeFixtureSession(in: dir)
        try FileManager.default.createDirectory(at: session.rawVideoURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Encode synthetic pixels in software; this preview test needs no capture or hardware encoder.
        guard let ffmpeg = RuntimePathResolver.resolve().ffmpegURL else { throw CaptureBridgeError.processFailed("ffmpeg required for fixture") }
        let generator = Process()
        generator.executableURL = ffmpeg
        generator.arguments = ["-v", "error", "-f", "lavfi", "-i", "color=red:s=320x180:r=30:d=4",
                               "-c:v", "libx264", "-pix_fmt", "yuv420p", session.rawVideoURL.path]
        try generator.run()
        generator.waitUntilExit()
        try assertCondition(generator.terminationStatus == 0, "Synthetic privacy fixture failed")
        let eventURL = dir.appendingPathComponent(session.manifest.eventsPath)
        let marker = #"{"seq":3,"phase":"mask","geometryEpoch":1,"space":"window_norm","bbox":{"x":0.1,"y":0.2,"w":0.3,"h":0.4}}"#
        try JSONEncoder().encode(session.manifest).write(to: dir.appendingPathComponent("manifest.json"))
        try Data().write(to: eventURL)
        func load() throws -> StudioSessionSummary {
            guard let value = StudioSessionLoader.loadSingleSession(at: dir) else {
                throw CaptureBridgeError.processFailed("Missing synthetic session")
            }
            return value
        }
        let rawOnly = try load()
        let thumbs = StudioSessionThumbnailLoader()
        // Exercise delivery and eviction of a decoded thumbnail without requiring a hardware decoder.
        guard let bitmap = CGContext(data: nil, width: 4, height: 4, bitsPerComponent: 8, bytesPerRow: 16,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw CaptureBridgeError.processFailed("Synthetic thumbnail context failed") }
        bitmap.setFillColor(red: 1, green: 0, blue: 0, alpha: 1)
        bitmap.fill(CGRect(x: 0, y: 0, width: 4, height: 4))
        guard let redImage = bitmap.makeImage() else { throw CaptureBridgeError.processFailed("Synthetic thumbnail failed") }
        thumbs.cacheThumbnail(redImage, for: rawOnly)
        try assertCondition(thumbs.thumbnail(for: rawOnly) != nil, "Fixture must populate the raw thumbnail cache")

        try Data(marker.utf8).write(to: eventURL)
        let masked = try load()
        try assertCondition(masked.preferredPlaybackURL == nil && thumbs.thumbnail(for: masked) == nil,
                            "Recording mask must hide even a previously cached raw thumbnail")
        thumbs.ensureLoaded(for: [masked])
        thumbs.cacheThumbnail(redImage, for: masked)
        try assertCondition(thumbs.thumbnails.isEmpty, "Protected cache entry must be evicted")
        let store = StudioClipEditorStore()
        defer { store.teardown() }
        store.loadSession(session)
        for _ in 0..<150 where store.isLoadingDraft || store.isLoadingMedia { try await Task.sleep(for: .milliseconds(20)) }
        guard let original = store.privacyTrack else { throw CaptureBridgeError.processFailed("Missing captured track") }
        try assertCondition(store.loadedMedia != nil && original.masks.count == 1 && !store.permitsRawFrames, "Valid media with a recorded mask must stay protected")
        var empty = original
        empty.masks = []
        try store.savePrivacy(empty, replacing: original)
        store.setPreviewStitched(true) // may already have queued a raw player item
        var corrected = original
        corrected.masks[0].startMs = 400
        corrected.masks[0].endMs = 900
        corrected.masks[0].bbox = .init(x: 0.6, y: 0.1, w: 0.2, h: 0.2)
        try store.savePrivacy(corrected, replacing: empty)
        store.setPreviewStitched(false)
        store.retryStitchedPreview()
        try await Task.sleep(for: .milliseconds(80))
        try assertCondition(store.privacyTrack == corrected && !store.permitsRawFrames && store.player.currentItem == nil && store.mediaError != nil,
                            "Restored masks must close both previews and invalidate queued raw frames")
        try Data("{broken".utf8).write(to: dir.appendingPathComponent(StudioPrivacyTrack.filename))
        store.reloadPrivacy()
        var rendered = false
        store.exportEditedMP4(render: { _ in rendered = true; return session.rawVideoURL })
        try assertCondition(!rendered && !store.isExportingMP4 && store.privacyReadError != nil && store.actionProblem != nil && !store.permitsRawFrames,
                            "Unreadable track must refuse export and preview")
    }

    private static func testNamedAudioLanes() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("editroom-audio-lanes-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let dualURL = dir.appendingPathComponent("dual.mov")
        let process = Process()
        process.executableURL = RuntimePathResolver.resolve().ffmpegURL ?? URL(fileURLWithPath: "/usr/bin/env")
        let args = ["-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=30:duration=3",
                    "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
                    "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=3",
                    "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "libx264", "-c:a", "aac", dualURL.path]
        process.arguments = process.executableURL?.path == "/usr/bin/env" ? ["ffmpeg"] + args : args
        try process.run()
        process.waitUntilExit()
        try assertCondition(process.terminationStatus == 0, "FFmpeg could not create the dual-track fixture")

        let descriptors = [StudioAudioTrack(source: .system, index: 0), StudioAudioTrack(source: .microphone, index: 1)]
        let asset = AVURLAsset(url: dualURL)
        let ids = try await StudioPlaybackAudio.trackIDs(asset: asset, descriptors: descriptors)
        try assertCondition(Set(ids.values).count == 2, "Raw review must distinguish the original audio tracks")
        var draft = StudioClipDraft(durationMs: 3000)
        try draft.split(at: 1500)
        try draft.setTransitionOut(StudioClipTransition(kind: .crossDissolve, durationMs: 200), forClipAt: 0)
        for muted: Set<StudioAudioSource> in [[], [.system], [.microphone], [.system, .microphone]] {
            let composed = try await StudioClipMediaLoader.buildEditedComposition(url: dualURL, draft: draft, fps: 30,
                audioTracks: descriptors, mutedAudioSources: muted)
            let lanes = try await composed.composition.loadTracks(withMediaType: .audio)
            let expected = Set(ids.filter { !muted.contains($0.key) }.map(\.value))
            let retained = Set(lanes.flatMap(\.segments)
                .filter { !$0.isEmpty }.map(\.sourceTrackID))
            try assertCondition(retained == expected && lanes.count == 2 * expected.count,
                "Both sides of a cross dissolve must use only the retained sources")
            try assertCondition((composed.audioMix?.inputParameters.count ?? 0) == lanes.count,
                "Every retained lane needs the transition ramps")
        }
    }

    private static func testProductionCrossDissolveKeepsNamedAudioSources() async throws {
        let fm = FileManager.default
        let paths = RuntimePathResolver.resolve()
        guard let nodeURL = paths.nodeURL, let exportScriptURL = paths.exportScriptURL,
              let ffmpegURL = paths.ffmpegURL else {
            throw CaptureBridgeError.processFailed("Node.js, FFmpeg, and the built export pipeline are required for the dual-audio production fixture")
        }
        let ffprobeURL = ffmpegURL.deletingLastPathComponent().appendingPathComponent("ffprobe")
        guard fm.isExecutableFile(atPath: ffprobeURL.path) else {
            throw CaptureBridgeError.processFailed("ffprobe is required to inspect production export audio stream names")
        }

        let dir = fm.temporaryDirectory.appendingPathComponent("editroom-production-audio-\(UUID().uuidString)", isDirectory: true)
        let mediaDir = dir.appendingPathComponent("media", isDirectory: true)
        try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let sourceURL = mediaDir.appendingPathComponent("dual.mov")
        let fixture = Process()
        fixture.executableURL = ffmpegURL
        fixture.arguments = [
            "-v", "error", "-f", "lavfi", "-i", "color=size=64x64:rate=30:duration=3",
            "-f", "lavfi", "-i", "sine=frequency=440:sample_rate=48000:duration=3",
            "-f", "lavfi", "-i", "sine=frequency=880:sample_rate=48000:duration=3",
            "-map", "0:v", "-map", "1:a", "-map", "2:a", "-c:v", "libx264", "-c:a", "aac", sourceURL.path,
        ]
        try fixture.run()
        fixture.waitUntilExit()
        try assertCondition(fixture.terminationStatus == 0, "FFmpeg could not create the dual-tone production source")

        let descriptors = [StudioAudioTrack(source: .system, index: 0), StudioAudioTrack(source: .microphone, index: 1)]
        var manifest = StudioSessionManifest(
            schemaVersion: 1,
            sessionId: "sess_production_audio_test",
            createdAt: "2026-12-02T00:00:00Z",
            durationMs: 3000,
            durationUs: 3_000_000,
            fps: 30,
            sourceWidth: 64,
            sourceHeight: 64,
            scaleFactor: 1,
            window: StudioWindowInfo(
                windowId: 1,
                pid: 1,
                appName: "TestApp",
                bundleId: "com.test.app",
                title: "Dual audio test",
                bounds: StudioRectBox(x: 0, y: 0, w: 64, h: 64),
                isOnScreen: true,
                layer: 0
            ),
            showsCursor: false,
            mediaPath: "media/dual.mov",
            eventsPath: "events.jsonl",
            geometryEpochs: nil,
            captureMode: "window",
            display: nil,
            excludedBundleIds: nil
        )
        manifest.audioTracks = descriptors
        try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent("manifest.json"))
        try Data().write(to: dir.appendingPathComponent("events.jsonl"))

        var draft = StudioClipDraft(durationMs: 3000)
        try draft.split(at: 1500)
        try draft.setTransitionOut(StudioClipTransition(kind: .crossDissolve, durationMs: 200), forClipAt: 0)
        try assertCondition(draft.hasVideoCompositionEffects, "Fixture must select the native two-stage production render")

        let expectedHandlers: [[String]] = [["system", "microphone"], ["microphone"], ["system"], []]
        let expectedSources: [Set<StudioAudioSource>] = [[], [.system], [.microphone], [.system, .microphone]]
        for (muted, handlers) in zip(expectedSources, expectedHandlers) {
            var options = StudioExportOptions()
            options.resolution = .hd720p
            options.fps = 30
            options.mutedAudioSources = muted
            let response = try await StudioMovieExport.render(
                nodeURL: nodeURL,
                exportScriptURL: exportScriptURL,
                ffmpegURL: ffmpegURL,
                sessionDir: dir,
                options: options,
                draft: draft
            )
            guard let outputPath = response.encodedVideoPath else {
                throw CaptureBridgeError.processFailed("Production render did not return the final MP4 path")
            }
            let outputURL = URL(fileURLWithPath: outputPath)
            let probe = try runMediaTool(ffprobeURL, arguments: [
                "-v", "error", "-show_entries", "stream=codec_type:stream_tags=handler_name,title",
                "-of", "json", outputURL.path,
            ])
            guard let json = try JSONSerialization.jsonObject(with: probe) as? [String: Any],
                  let streams = json["streams"] as? [[String: Any]] else {
                throw CaptureBridgeError.processFailed("ffprobe returned invalid stream metadata for production output")
            }
            let audio = streams.filter { ($0["codec_type"] as? String) == "audio" }
            let actualHandlers = audio.compactMap { stream -> String? in
                let tags = stream["tags"] as? [String: String]
                return tags?["handler_name"] ?? tags?["title"]
            }
            try assertCondition(actualHandlers == handlers,
                "Final production MP4 must preserve the selected named audio sources; expected \(handlers), got \(actualHandlers)")

            for (index, handler) in handlers.enumerated() {
                let expectedFrequency = handler == "system" ? 440.0 : 880.0
                let decoded = try await decodeTransitionAudio(outputURL, index: index)
                let powers = tonePowers(pcm16le: decoded, frequencies: [440, 880])
                let wantedIndex = expectedFrequency == 440 ? 0 : 1
                let otherIndex = 1 - wantedIndex
                try assertCondition(powers[wantedIndex] > max(1e-9, powers[otherIndex] * 8),
                    "Final \(handler) track must decode its own \(Int(expectedFrequency))Hz tone, got power \(powers)")
            }
        }
    }

    // Decode the delivered audio with macOS itself. The portable FFmpeg is not
    // required to ship a raw PCM muxer just to inspect a fraction of a second.
    private static func decodeTransitionAudio(_ url: URL, index: Int) async throws -> Data {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        guard tracks.indices.contains(index) else { throw CaptureBridgeError.invalidOutput("Missing test audio track") }
        let reader = try AVAssetReader(asset: asset)
        reader.timeRange = CMTimeRange(start: CMTime(value: 1270, timescale: 1000), duration: CMTime(value: 300, timescale: 1000))
        let output = AVAssetReaderTrackOutput(track: tracks[index], outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 48000, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 16, AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ])
        guard reader.canAdd(output) else { throw CaptureBridgeError.invalidOutput("Cannot read test audio track") }
        reader.add(output)
        guard reader.startReading() else { throw CaptureBridgeError.invalidOutput("Cannot start test audio decoder") }
        var decoded = Data()
        while let sample = output.copyNextSampleBuffer(), let block = CMSampleBufferGetDataBuffer(sample) {
            let length = CMBlockBufferGetDataLength(block)
            var packet = Data(count: length)
            let status = packet.withUnsafeMutableBytes { bytes in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: length, destination: bytes.baseAddress!)
            }
            guard status == noErr else { throw CaptureBridgeError.invalidOutput("Cannot read PCM samples") }
            decoded.append(packet)
        }
        guard reader.status == .completed, decoded.count >= 20_000 else {
            throw CaptureBridgeError.invalidOutput("Incomplete decoded transition audio")
        }
        return decoded
    }

    private static func runMediaTool(_ executable: URL, arguments: [String]) throws -> Data {
        let process = Process()
        let stdout = Pipe()
        let stderr = Pipe()
        process.executableURL = executable
        process.arguments = arguments
        process.standardOutput = stdout
        process.standardError = stderr
        try process.run()
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        let errors = stderr.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw CaptureBridgeError.processFailed("\(executable.lastPathComponent) failed: \(String(decoding: errors, as: UTF8.self))")
        }
        return output
    }

    private static func tonePowers(pcm16le: Data, frequencies: [Double]) -> [Double] {
        let sampleCount = pcm16le.count / MemoryLayout<Int16>.size
        guard sampleCount > 0 else { return frequencies.map { _ in 0 } }
        return pcm16le.withUnsafeBytes { raw in
            frequencies.map { frequency in
                let coefficient = 2 * cos(2 * Double.pi * frequency / 48_000)
                var previous = 0.0
                var previous2 = 0.0
                for index in 0..<sampleCount {
                    let sample = Double(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: index * 2, as: Int16.self))) / 32768
                    let current = sample + coefficient * previous - previous2
                    previous2 = previous
                    previous = current
                }
                return max(0, previous * previous + previous2 * previous2 - coefficient * previous * previous2)
            }
        }
    }

    private static func testRealCompositionAndExport() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("editroom-media-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let sourceMOV = dir.appendingPathComponent("source.mov")
        try await generateSyntheticMov(url: sourceMOV, includeAudio: true)

        // Verify metadata loader detects audio & duration
        let meta = try await StudioClipMediaLoader.loadMediaMetadata(url: sourceMOV, fallbackFps: 30)
        try assertCondition(meta.hasAudio, "Synthetic MOV should report hasAudio == true")
        try assertCondition(abs(meta.mediaDurationMs - 3000) <= 50, "Synthetic MOV duration expected ~3000ms, got \(meta.mediaDurationMs)")

        // Build complex Editroom draft:
        // Clip 0: [2000..3000] (BLUE), 2.0x speed -> 500ms, Warm grade, crossDissolve 200ms
        // Clip 1: [0..1000] (RED), 1.0x speed -> 1000ms, Mono grade, fadeToBlack 300ms
        // Clip 2: [0..1000] (DUPLICATE RED), 0.5x speed -> 2000ms, Identity grade
        // Expected total output: 500 + 1000 - 200 + 2000 = 3300ms
        var draft = StudioClipDraft(durationMs: 3000)
        try draft.split(at: 2000)
        try draft.split(at: 1000)
        // [0..1000, 1000..2000, 2000..3000] -> remove middle [1000..2000] -> [0..1000, 2000..3000]
        try draft.removeClip(at: 1)
        // Duplicate [0..1000] -> [0..1000, 0..1000, 2000..3000]
        _ = try draft.duplicateClip(at: 0)
        // Move [2000..3000] from index 2 to index 0 -> [2000..3000, 0..1000, 0..1000]
        try draft.moveClip(from: 2, to: 0)

        try draft.setSpeed(2.0, forClipAt: 0)
        try draft.setColorGrade(StudioColorPreset.warm.defaultGrade, forClipAt: 0)
        try draft.setTransitionOut(StudioClipTransition(kind: .crossDissolve, durationMs: 200), forClipAt: 0)

        try draft.setColorGrade(StudioColorPreset.mono.defaultGrade, forClipAt: 1)
        try draft.setTransitionOut(StudioClipTransition(kind: .fadeToBlack, durationMs: 300), forClipAt: 1)

        try draft.setSpeed(0.5, forClipAt: 2)

        try assertCondition(draft.keptDurationMs == 3300, "Expected 3300ms draft output duration, got \(draft.keptDurationMs)")

        // Save and reload draft to test persistence -> export consistency
        try draft.save(to: dir)
        let loadedDraft = try StudioClipDraft.load(from: dir, durationMs: 3000)
        try assertCondition(loadedDraft == draft, "Reloaded draft mismatch")

        // 1. Verify composition structure & A/V duration alignment
        let composed = try await StudioClipMediaLoader.buildEditedComposition(url: sourceMOV, draft: loadedDraft, fps: 30.0)
        try assertCondition(composed.hasAudio, "Edited composition must preserve audio")
        try assertCondition(composed.videoComposition != nil, "Edited composition must attach custom videoComposition")
        try assertCondition(composed.audioMix != nil, "Edited composition must attach audioMix for transitions")

        let compVideoTracks = try await composed.composition.loadTracks(withMediaType: .video)
        let compAudioTracks = try await composed.composition.loadTracks(withMediaType: .audio)
        try assertCondition(!compVideoTracks.isEmpty && !compAudioTracks.isEmpty, "Composition missing video or audio tracks")
        let vEnd = compVideoTracks.map { $0.timeRange.end.seconds }.max() ?? 0
        let aEnd = compAudioTracks.map { $0.timeRange.end.seconds }.max() ?? 0
        try assertCondition(abs(vEnd - aEnd) <= 0.04, "Composition video (\(vEnd)s) and audio (\(aEnd)s) tracks misaligned")
        try assertCondition(abs(vEnd - 3.3) <= 0.04, "Composition duration expected ~3.3s, got \(vEnd)s")

        // 2. Export real MP4 and inspect exported tracks & rendered pixels
        let exportedURL = dir.appendingPathComponent("screen-edited.mp4")
        let exportResult = try await StudioClipExporter.exportEditedMP4(
            sourceURL: sourceMOV,
            draft: loadedDraft,
            fps: 30.0,
            destinationURL: exportedURL
        )
        try assertCondition(fm.fileExists(atPath: exportedURL.path), "Exported MP4 file missing")
        try assertCondition(abs(exportResult.durationMs - 3300) <= 50, "Export duration mismatch: \(exportResult.durationMs)")

        let exportedAsset = AVURLAsset(url: exportedURL, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let (playable, _) = try await exportedAsset.load(.isPlayable, .duration)
        try assertCondition(playable, "Exported MP4 must be playable")
        let expVideoTracks = try await exportedAsset.loadTracks(withMediaType: .video)
        let expAudioTracks = try await exportedAsset.loadTracks(withMediaType: .audio)
        try assertCondition(expVideoTracks.count == 1 && expAudioTracks.count == 1, "Exported MP4 must contain 1 video and 1 audio track")

        let expVideoRange = try await expVideoTracks[0].load(.timeRange)
        let expAudioRange = try await expAudioTracks[0].load(.timeRange)
        try assertCondition(abs(expVideoRange.duration.seconds - 3.3) <= 0.08,
                            "Exported video duration expected ~3.3s, got \(expVideoRange.duration.seconds)s")
        try assertCondition(abs(expVideoRange.duration.seconds - expAudioRange.duration.seconds) <= 0.08,
                            "Exported audio (\(expAudioRange.duration.seconds)s) and video (\(expVideoRange.duration.seconds)s) out of sync")

        // Sample exported pixels at key timeline moments to confirm reorder + color + fadeToBlack!
        let generator = AVAssetImageGenerator(asset: exportedAsset)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        // Clip 0 center (~150ms): BLUE source with warm color grade -> B still > R, G
        let cg0 = try await generator.image(at: CMTime(value: 150, timescale: 1000)).image
        let px0 = sampleCenterRGB(cg0)
        try assertCondition(px0.b > px0.r && px0.b > 150, "Clip 0 (reordered BLUE) pixel mismatch: \(px0)")

        // Cross-dissolve midpoint (~400ms inside [300ms, 500ms) overlap between BLUE and MONO-RED):
        // Blended frame must show intermediate values where neither pure blue nor pure gray dominates alone.
        let cgDissolve = try await generator.image(at: CMTime(value: 400, timescale: 1000)).image
        let pxDissolve = sampleCenterRGB(cgDissolve)
        try assertCondition(pxDissolve.b > pxDissolve.r && pxDissolve.r > 40 && pxDissolve.b < 210,
                            "Cross-dissolve midpoint expected blended blue/gray frame, got \(pxDissolve)")

        // Clip 1 center (~800ms): RED source with MONO color grade -> desaturated R ≈ G ≈ B!
        let cg1 = try await generator.image(at: CMTime(value: 800, timescale: 1000)).image
        let px1 = sampleCenterRGB(cg1)
        try assertCondition(abs(Int(px1.r) - Int(px1.g)) <= 12 && abs(Int(px1.g) - Int(px1.b)) <= 12,
                            "Clip 1 (MONO grade) should be grayscale, got \(px1)")

        // Fade-to-black boundary (~1290ms, right before 1300ms cut) -> dark luminance
        let cgFade = try await generator.image(at: CMTime(value: 1290, timescale: 1000)).image
        let pxFade = sampleCenterRGB(cgFade)
        try assertCondition(pxFade.r < 55 && pxFade.g < 55 && pxFade.b < 55,
                            "Fade-to-black boundary must be darkened, got \(pxFade)")

        // Clip 2 center (~2300ms): Duplicated RED with identity grade -> bright red R >> G, B
        let cg2 = try await generator.image(at: CMTime(value: 2300, timescale: 1000)).image
        let px2 = sampleCenterRGB(cg2)
        try assertCondition(px2.r > 180 && px2.g < 60 && px2.b < 60,
                            "Clip 2 (duplicated RED identity) pixel mismatch: \(px2)")

        // Independently decode the editor composition and encoded movie on both sides
        // of its transitions. H.264 may change channel levels but not cut timing.
        let previewFrames = AVAssetImageGenerator(asset: composed.composition)
        previewFrames.videoComposition = composed.videoComposition
        previewFrames.requestedTimeToleranceBefore = .zero
        previewFrames.requestedTimeToleranceAfter = .zero
        for frame: Int64 in [8, 9, 12, 14, 15, 38, 39, 40] {
            let time = CMTime(value: frame, timescale: 30)
            let preview = try await previewFrames.image(at: time)
            let output = try await generator.image(at: time)
            let p = sampleCenterRGB(preview.image), e = sampleCenterRGB(output.image)
            let error = max(abs(Int(p.r) - Int(e.r)), abs(Int(p.g) - Int(e.g)), abs(Int(p.b) - Int(e.b)))
            try assertCondition(abs(preview.actualTime.seconds - output.actualTime.seconds) <= 1.0 / 30 && error <= 18,
                                "Preview/export differ at frame \(frame): preview \(p), output \(e)")
        }

        // A second render must not change the file being reviewed or the copy saved from it.
        let firstTake = try Data(contentsOf: exportedURL)
        let proof = try StudioMovieProof(renderedMovie: exportedURL)
        try Data("subsequent take".utf8).write(to: exportedURL, options: .atomic)
        let reviewedCopy = dir.appendingPathComponent("reviewed.mp4")
        try await StudioMovieExport.copyMovie(proof.url, to: reviewedCopy, sessionDir: dir.appendingPathComponent("session"))
        let savedTake = try Data(contentsOf: reviewedCopy)
        try assertCondition(savedTake == firstTake, "Saving a reviewed take must copy the checked MP4 bytes without re-rendering")
    }

    private static func testVideoOnlyMovExport() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("editroom-noaudio-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let sourceMOV = dir.appendingPathComponent("video-only.mov")
        try await generateSyntheticMov(url: sourceMOV, includeAudio: false)

        let meta = try await StudioClipMediaLoader.loadMediaMetadata(url: sourceMOV, fallbackFps: 30)
        try assertCondition(!meta.hasAudio, "Video-only MOV must report hasAudio == false")

        var draft = StudioClipDraft(durationMs: 3000)
        try draft.split(at: 1500)
        try draft.setSpeed(1.5, forClipAt: 0)
        try draft.setColorGrade(StudioColorPreset.crisp.defaultGrade, forClipAt: 1)

        let outURL = dir.appendingPathComponent("video-only-edited.mp4")
        let res = try await StudioClipExporter.exportEditedMP4(
            sourceURL: sourceMOV,
            draft: draft,
            fps: 30.0,
            destinationURL: outURL
        )
        try assertCondition(!res.hasAudio && fm.fileExists(atPath: outURL.path), "Video-only export must succeed cleanly")
    }

    @MainActor
    private static func testStoreRealPreviewPersistenceAndExport() async throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("editroom-e2e-\(UUID().uuidString)", isDirectory: true)
        let mediaDir = dir.appendingPathComponent("media", isDirectory: true)
        try fm.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }

        let rawMOV = mediaDir.appendingPathComponent("screen.mov")
        try await generateSyntheticMov(url: rawMOV, includeAudio: true, privacyMarker: true)

        let manifest = StudioSessionManifest(
            schemaVersion: 1,
            sessionId: "sess_e2e_test",
            createdAt: "2026-12-01T10:00:00Z",
            durationMs: 3000,
            durationUs: 3_000_000,
            fps: 30,
            sourceWidth: 320,
            sourceHeight: 180,
            scaleFactor: 1.0,
            window: StudioWindowInfo(
                windowId: 1,
                pid: 1,
                appName: "TestApp",
                bundleId: "com.test.app",
                title: "TestWindow",
                bounds: StudioRectBox(x: 0, y: 0, w: 320, h: 180),
                isOnScreen: true,
                layer: 0
            ),
            showsCursor: false,
            mediaPath: "media/screen.mov",
            eventsPath: "events.jsonl",
            geometryEpochs: nil,
            captureMode: "window",
            display: nil,
            excludedBundleIds: nil
        )
        let session = StudioSessionSummary(
            sessionId: "sess_e2e_test",
            sessionDir: dir,
            manifest: manifest,
            rawVideoURL: rawMOV,
            editedVideoURL: nil,
            cameraPlan: nil,
            timelineProject: nil,
            eventCount: 0,
            zoomSegmentCount: 0
        )

        try Data().write(to: dir.appendingPathComponent("events.jsonl"))
        let store = StudioClipEditorStore()
        defer { store.teardown() }
        store.loadSession(session)

        for _ in 0..<100 where store.isLoadingDraft || store.isLoadingMedia {
            try await Task.sleep(for: .milliseconds(30))
        }
        try assertCondition(store.loadedMedia != nil && store.mediaError == nil, "Store failed to load real MOV metadata")

        store.seekExact(toSourceMs: 1500)
        store.splitAtPlayhead()
        store.duplicateSelectedClip()
        store.moveClip(from: 2, to: 0)
        store.setClipSpeed(1.5, forClipAt: 0)
        store.setClipColorGrade(StudioColorPreset.vivid.defaultGrade, forClipAt: 0)
        store.setTransition(StudioClipTransition(kind: .crossDissolve, durationMs: 250), afterClipAt: 0)

        for _ in 0..<150 where store.isPreparingStitchedPreview {
            try await Task.sleep(for: .milliseconds(30))
        }
        try assertCondition(store.previewStitched, "Editroom action should activate stitched preview")
        try assertCondition(store.mediaError == nil, "Stitched preview failed: \(store.mediaError ?? "")")
        try assertCondition(store.player.currentItem != nil, "Player item must be installed")
        try assertCondition(store.player.currentItem?.videoComposition != nil, "Preview player item must carry videoComposition")
        try assertCondition(store.player.currentItem?.audioMix != nil, "Preview player item must carry audioMix")

        try JSONEncoder().encode(manifest).write(to: dir.appendingPathComponent("manifest.json"))
        let event = #"{"seq":1,"actionId":"demo","phase":"mark","hostTimeNs":1000000000,"ptsUs":650000,"geometryEpoch":1,"space":"window_norm","bbox":{"x":0.1,"y":0.3,"w":0.2,"h":0.12},"cursor":{"x":0.2,"y":0.36},"click":true}"#
        try Data((event + "\n").utf8).write(to: dir.appendingPathComponent("events.jsonl"))
        let rawFrames = AVAssetImageGenerator(asset: AVURLAsset(url: rawMOV))
        let firstRaw = try await rawFrames.image(at: .zero).image
        try assertCondition(try fixturePixels(firstRaw).marker > 0, "Synthetic source is missing its bright magenta privacy marker")
        // Capture a pending stitched rebuild, then add a mask. Neither switching back to
        // source nor retrying the stitched item may reinstall unprotected frames.
        store.setPreviewStitched(false)
        store.setPreviewStitched(true)
        guard let original = store.privacyTrack else { throw CaptureBridgeError.processFailed("Missing privacy track") }
        var protected = original
        protected.masks = [StudioPrivacyMask(id: "marker", startMs: 0, endMs: 3000,
                                              bbox: StudioRectBox(x: 0.07, y: 0.23, w: 0.20, h: 0.24))]
        try store.savePrivacy(protected, replacing: original)
        store.setPreviewStitched(false)
        store.retryStitchedPreview()
        await Task.yield()
        try assertCondition(!store.permitsRawFrames && store.player.currentItem == nil && store.mediaError != nil,
                            "Protected source, filmstrip and stitched preview must stay closed after edits and retry")
        let paths = RuntimePathResolver.resolve()
        guard let node = paths.nodeURL, let script = paths.exportScriptURL else {
            throw CaptureBridgeError.processFailed("Node.js and the built export pipeline are required for the combined export fixture")
        }
        var reviewed: StudioMovieProof?
        store.exportEditedMP4(render: { draft in
            var options = StudioExportOptions()
            options.resolution = .hd720p
            options.fps = 30
            options.cameraStyle = .pulse
            options.showClickEffects = true
            options.clickEffectStyle = .shutter
            let res = try await StudioMovieExport.render(nodeURL: node, exportScriptURL: script,
                ffmpegURL: paths.ffmpegURL, sessionDir: dir, options: options, draft: draft)
            try assertCondition(res.zoomSegmentCount == 1 && res.editedDurationMs == Int64(draft.keptDurationMs),
                                "Full production render must preserve camera and edited duration")
            return URL(fileURLWithPath: res.encodedVideoPath!)
        }, onRendered: { reviewed = $0 })
        for _ in 0..<400 where store.isExportingMP4 {
            try await Task.sleep(for: .milliseconds(30))
        }
        try assertCondition(!store.isExportingMP4 && store.actionProblem == nil,
                            "Store export failed: \(store.actionProblem ?? "timed out")")
        let exportedURL = dir.appendingPathComponent("screen-edited.mp4")
        try assertCondition(fm.fileExists(atPath: exportedURL.path), "screen-edited.mp4 was not exported")
        try assertCondition(!store.hasUnsavedChanges, "Export should save pending draft cleanly")
        guard let reviewed else { throw CaptureBridgeError.processFailed("Successful proof callback was not delivered") }
        let proofBytes = try Data(contentsOf: reviewed.url), exportBytes = try Data(contentsOf: exportedURL)
        try assertCondition(proofBytes == exportBytes, "Proof player must receive the exact production export")
        let encoded = AVURLAsset(url: reviewed.url)
        let frames = AVAssetImageGenerator(asset: encoded)
        frames.maximumSize = CGSize(width: 160, height: 90)
        frames.requestedTimeToleranceBefore = .zero
        frames.requestedTimeToleranceAfter = .zero
        let frameCount = Int((try await encoded.load(.duration).seconds * 30).rounded(.down))
        try assertCondition(frameCount > 30, "Production proof is unexpectedly short")
        for index in 0..<frameCount {
            let image = try await frames.image(at: CMTime(value: Int64(index), timescale: 30)).image
            let pixels = try fixturePixels(image)
            try assertCondition(pixels.marker == 0, "Privacy marker visible in production proof frame \(index)")
            // The camera may correctly centre on the mask. The rest of the frame
            // must still contain the source colours, including during transitions.
            try assertCondition(pixels.picture > 200, "Surrounding picture missing from frame \(index): \(pixels.picture) coloured pixels")
        }

        let persisted = try StudioClipDraft.load(from: dir, durationMs: 3000)
        try assertCondition(persisted == store.draft, "Persisted edit-draft.json must match active store draft")
        try store.savePrivacy(original, replacing: protected)
        try assertCondition(store.permitsRawFrames, "Explicit deletion must restore preview eligibility")

    }

    // MARK: - Synthetic MOV Generator & Pixel Reader

    private static func sampleCenterRGB(_ cgImage: CGImage) -> (r: UInt8, g: UInt8, b: UInt8) {
        let w = cgImage.width
        let h = cgImage.height
        let bytesPerRow = w * 4
        var raw = [UInt8](repeating: 0, count: h * bytesPerRow)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &raw,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: bytesPerRow,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        ) else {
            return (0, 0, 0)
        }
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        let cx = w / 2
        let cy = h / 2
        let offset = cy * bytesPerRow + cx * 4
        return (raw[offset], raw[offset + 1], raw[offset + 2])
    }

    private static func fixturePixels(_ image: CGImage) throws -> (marker: Int, picture: Int) {
        let w = 160, h = 90
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(data: &bytes, width: w, height: h, bitsPerComponent: 8,
            bytesPerRow: w * 4, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw CaptureBridgeError.processFailed("Could not sample fixture pixels") }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var marker = 0, picture = 0
        for i in stride(from: 0, to: bytes.count, by: 4) {
            let r = Int(bytes[i]), g = Int(bytes[i+1]), b = Int(bytes[i+2])
            if r > 190 && g < 70 && b > 190 { marker += 1 }
            if max(r, g, b) - min(r, g, b) > 85 { picture += 1 }
        }
        return (marker, picture)
    }

    private static func generateSyntheticMov(url: URL, includeAudio: Bool, privacyMarker: Bool = false) async throws {
        let width = 320
        let height = 180
        let fps = 30
        let totalFrames = 90 // 3.0s

        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let videoSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
        videoInput.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: videoInput,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
        )
        writer.add(videoInput)

        var audioInput: AVAssetWriterInput?
        var audioFormat: CMAudioFormatDescription?
        if includeAudio {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: 44100,
                mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
                mBytesPerPacket: 2,
                mFramesPerPacket: 1,
                mBytesPerFrame: 2,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 16,
                mReserved: 0
            )
            var desc: CMAudioFormatDescription?
            CMAudioFormatDescriptionCreate(
                allocator: kCFAllocatorDefault,
                asbd: &asbd,
                layoutSize: 0,
                layout: nil,
                magicCookieSize: 0,
                magicCookie: nil,
                extensions: nil,
                formatDescriptionOut: &desc
            )
            audioFormat = desc
            let aInput = AVAssetWriterInput(mediaType: .audio, outputSettings: nil, sourceFormatHint: desc)
            aInput.expectsMediaDataInRealTime = false
            writer.add(aInput)
            audioInput = aInput
        }

        guard writer.startWriting() else {
            throw writer.error ?? CaptureBridgeError.processFailed("AVAssetWriter failed to start writing")
        }
        writer.startSession(atSourceTime: .zero)

        let videoQueue = DispatchQueue(label: "editroom.test.mov.video")
        let audioQueue = DispatchQueue(label: "editroom.test.mov.audio")

        final class WriterFeedState: @unchecked Sendable {
            let lock = NSLock()
            var videoFrame = 0
            var audioFrame = 0
            var videoDone = false
            var audioDone: Bool
            var firstError: Error?

            init(hasAudio: Bool) {
                self.audioDone = !hasAudio
            }
        }

        let state = WriterFeedState(hasAudio: audioInput != nil)

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let finishIfReady: @Sendable () -> Void = {
                state.lock.lock()
                let done = state.videoDone && state.audioDone
                let err = state.firstError
                state.lock.unlock()
                guard done else { return }
                if let err {
                    continuation.resume(throwing: err)
                } else {
                    continuation.resume()
                }
            }

            let adaptorBox = SendableAdaptorBox(adaptor: adaptor, input: videoInput, writer: writer)
            videoInput.requestMediaDataWhenReady(on: videoQueue) {
                while adaptorBox.input.isReadyForMoreMediaData {
                    state.lock.lock()
                    let frameIdx = state.videoFrame
                    let aborted = state.firstError != nil || state.videoDone
                    if !aborted && frameIdx < totalFrames {
                        state.videoFrame += 1
                    }
                    state.lock.unlock()

                    if aborted {
                        adaptorBox.input.markAsFinished()
                        state.lock.lock()
                        state.videoDone = true
                        state.lock.unlock()
                        finishIfReady()
                        return
                    }

                    if frameIdx >= totalFrames {
                        adaptorBox.input.markAsFinished()
                        state.lock.lock()
                        state.videoDone = true
                        state.lock.unlock()
                        finishIfReady()
                        return
                    }

                    let pts = CMTime(value: Int64(frameIdx), timescale: Int32(fps))
                    var pb: CVPixelBuffer?
                    CVPixelBufferCreate(
                        kCFAllocatorDefault,
                        width,
                        height,
                        kCVPixelFormatType_32BGRA,
                        [kCVPixelBufferCGImageCompatibilityKey: true, kCVPixelBufferCGBitmapContextCompatibilityKey: true] as CFDictionary,
                        &pb
                    )
                    guard let buffer = pb else {
                        state.lock.lock()
                        state.firstError = state.firstError ?? CaptureBridgeError.processFailed("Failed to allocate pixel buffer")
                        state.videoDone = true
                        state.lock.unlock()
                        adaptorBox.input.markAsFinished()
                        finishIfReady()
                        return
                    }

                    let r: UInt8
                    let g: UInt8
                    let b: UInt8
                    if frameIdx < 30 {
                        r = 240; g = 20; b = 20
                    } else if frameIdx < 60 {
                        r = 20; g = 240; b = 20
                    } else {
                        r = 20; g = 20; b = 240
                    }

                    CVPixelBufferLockBaseAddress(buffer, [])
                    if let base = CVPixelBufferGetBaseAddress(buffer) {
                        let bytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
                        for y in 0..<height {
                            let row = base.advanced(by: y * bytesPerRow).assumingMemoryBound(to: UInt8.self)
                            for x in 0..<width {
                                let px = x * 4
                                row[px] = b
                                row[px + 1] = g
                                row[px + 2] = r
                                row[px + 3] = 255
                                if privacyMarker && (32..<80).contains(x) && (45..<80).contains(y) {
                                    row[px] = 255; row[px + 1] = 0; row[px + 2] = 255
                                }
                            }
                        }
                    }
                    CVPixelBufferUnlockBaseAddress(buffer, [])

                    if !adaptorBox.adaptor.append(buffer, withPresentationTime: pts) {
                        state.lock.lock()
                        state.firstError = state.firstError ?? adaptorBox.writer.error ?? CaptureBridgeError.processFailed("adaptor.append failed at frame \(frameIdx)")
                        state.videoDone = true
                        state.lock.unlock()
                        adaptorBox.input.markAsFinished()
                        finishIfReady()
                        return
                    }
                }
            }

            if let audioInput, let audioFormat {
                let samplesPerFrame = 44100 / fps // 1470
                let audioBox = SendableAudioInputBox(input: audioInput, format: audioFormat, writer: writer)
                audioInput.requestMediaDataWhenReady(on: audioQueue) {
                    while audioBox.input.isReadyForMoreMediaData {
                        state.lock.lock()
                        let frameIdx = state.audioFrame
                        let aborted = state.firstError != nil || state.audioDone
                        if !aborted && frameIdx < totalFrames {
                            state.audioFrame += 1
                        }
                        state.lock.unlock()

                        if aborted || frameIdx >= totalFrames {
                            audioBox.input.markAsFinished()
                            state.lock.lock()
                            state.audioDone = true
                            state.lock.unlock()
                            finishIfReady()
                            return
                        }

                        let sampleOffset = frameIdx * samplesPerFrame
                        let audioPts = CMTime(value: Int64(sampleOffset), timescale: 44100)
                        var pcm = [Int16](repeating: 0, count: samplesPerFrame)
                        for i in 0..<samplesPerFrame {
                            let t = Double(sampleOffset + i) / 44100.0
                            let freq = frameIdx < 30 ? 440.0 : (frameIdx < 60 ? 554.37 : 659.25)
                            pcm[i] = Int16(sin(2.0 * Double.pi * freq * t) * 12000.0)
                        }

                        let byteCount = samplesPerFrame * 2
                        var blockBuffer: CMBlockBuffer?
                        CMBlockBufferCreateWithMemoryBlock(
                            allocator: kCFAllocatorDefault,
                            memoryBlock: nil,
                            blockLength: byteCount,
                            blockAllocator: kCFAllocatorDefault,
                            customBlockSource: nil,
                            offsetToData: 0,
                            dataLength: byteCount,
                            flags: 0,
                            blockBufferOut: &blockBuffer
                        )
                        guard let block = blockBuffer else {
                            state.lock.lock()
                            state.firstError = state.firstError ?? CaptureBridgeError.processFailed("Failed to allocate audio block buffer")
                            state.audioDone = true
                            state.lock.unlock()
                            audioBox.input.markAsFinished()
                            finishIfReady()
                            return
                        }
                        CMBlockBufferAssureBlockMemory(block)
                        pcm.withUnsafeBytes { rawBuf in
                            if let addr = rawBuf.baseAddress {
                                CMBlockBufferReplaceDataBytes(with: addr, blockBuffer: block, offsetIntoDestination: 0, dataLength: byteCount)
                            }
                        }
                        var sampleBuffer: CMSampleBuffer?
                        CMAudioSampleBufferCreateReadyWithPacketDescriptions(
                            allocator: kCFAllocatorDefault,
                            dataBuffer: block,
                            formatDescription: audioBox.format,
                            sampleCount: samplesPerFrame,
                            presentationTimeStamp: audioPts,
                            packetDescriptions: nil,
                            sampleBufferOut: &sampleBuffer
                        )
                        if let sampleBuffer {
                            if !audioBox.input.append(sampleBuffer) {
                                state.lock.lock()
                                state.firstError = state.firstError ?? audioBox.writer.error ?? CaptureBridgeError.processFailed("audioInput.append failed at frame \(frameIdx)")
                                state.audioDone = true
                                state.lock.unlock()
                                audioBox.input.markAsFinished()
                                finishIfReady()
                                return
                            }
                        }
                    }
                }
            }
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw writer.error ?? CaptureBridgeError.processFailed("Failed to write synthetic MOV")
        }
    }
}

private final class SendableAdaptorBox: @unchecked Sendable {
    let adaptor: AVAssetWriterInputPixelBufferAdaptor
    let input: AVAssetWriterInput
    let writer: AVAssetWriter

    init(adaptor: AVAssetWriterInputPixelBufferAdaptor, input: AVAssetWriterInput, writer: AVAssetWriter) {
        self.adaptor = adaptor
        self.input = input
        self.writer = writer
    }
}

private final class SendableAudioInputBox: @unchecked Sendable {
    let input: AVAssetWriterInput
    let format: CMAudioFormatDescription
    let writer: AVAssetWriter

    init(input: AVAssetWriterInput, format: CMAudioFormatDescription, writer: AVAssetWriter) {
        self.input = input
        self.format = format
        self.writer = writer
    }
}
