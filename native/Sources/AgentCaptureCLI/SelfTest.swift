import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import Darwin
import Foundation

struct SelfTestCaseResult: Codable, Sendable {
    let name: String
    let passed: Bool
    let detail: String?
}

private final class CameraPreviewSampleCount: @unchecked Sendable {
    private let lock = NSLock()
    private var stored = 0

    func increment() {
        lock.lock()
        stored += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

private final class StopWriterReadinessSequence: @unchecked Sendable {
    private let lock = NSLock()
    private let values: [Bool]
    private var index = 0

    init(_ values: [Bool]) { self.values = values }

    func next() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !values.isEmpty else { return true }
        let value = values[min(index, values.count - 1)]
        index += 1
        return value
    }
}

struct SelfTestReport: Codable, Sendable {
    let ok: Bool
    let passed: Int
    let failed: Int
    let tests: [SelfTestCaseResult]
}

private final class CapturedFatalState: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [(code: String, message: String)] = []

    func append(code: String, message: String) {
        lock.lock()
        entries.append((code: code, message: message))
        lock.unlock()
    }

    func snapshot() -> [(code: String, message: String)] {
        lock.lock()
        defer { lock.unlock() }
        return entries
    }
}

private final class CameraGateWinnerState: @unchecked Sendable {
    private let lock = NSLock()
    private var winner = false

    func set(_ value: Bool) {
        lock.lock()
        winner = value
        lock.unlock()
    }

    func get() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return winner
    }
}

enum SelfTester {
    private struct AssertionFailure: Error {
        let message: String
    }

    private static func expect(_ condition: Bool, _ message: String) throws {
        if !condition {
            throw AssertionFailure(message: message)
        }
    }

    private static func testAudioCliFlags() throws {
        for target in [["--window-id", "10"], ["--display-id", "1"],
                       ["--display-id", "1", "--region", "0,0,200,200"]] {
            let base = target + ["--out", "/tmp/s"]
            for (flags, expected) in [
                ([], CaptureAudioOptions()),
                (["--system-audio"], CaptureAudioOptions(system: true)),
                (["--microphone", "device"], CaptureAudioOptions(microphoneID: "device")),
                (["--microphone", "device", "--system-audio"], CaptureAudioOptions(system: true, microphoneID: "device")),
            ] {
                let options = try parseRecordCliArgs(base + flags).get()
                try expect(options.audio == expected, "Audio flags must stay independent in each target mode")
            }
            if case .success = parseRecordCliArgs(base + ["--microphone", "--system-audio"]) {
                throw AssertionFailure(message: "Missing device must not consume the system audio flag")
            }
        }
    }

    private static func testAudioInterruption() throws {
        var microphone = CaptureAudioRecorder.Delivery()
        var system = CaptureAudioRecorder.Delivery()
        let threshold = CaptureAudioRecorder.interruptionNs
        try expect(microphone.check(at: threshold * 2) == nil, "Waiting for first sample is handled by the start deadline")
        try expect(microphone.didAppend(at: 10) == nil && system.didAppend(at: 20) == nil, "Initial samples are not recoveries")
        try expect(microphone.check(at: threshold + 9) == nil, "Do not warn before the threshold")
        try expect(microphone.check(at: threshold + 10) == .interrupted, "Warn when the source stops delivering samples")
        try expect(system.check(at: threshold + 10) == nil, "One source's failure must not affect the other source")
        try expect(microphone.check(at: threshold + 11) == nil, "Warn just once per interruption")
        try expect(microphone.didAppend(at: threshold + 12) == .resumed, "Only a successful append clears the warning")
        try expect(microphone.didAppend(at: threshold + 13) == nil, "Do not repeat recovery")
        try expect(microphone.check(at: 2 * threshold + 13) == .interrupted, "Detect a later interruption again")
    }

    private static func testCameraCliOptionAndSyncOffset() throws {
        let base = ["--window-id", "10", "--out", "/tmp/s"]
        let defaults = try parseRecordCliArgs(base).get()
        try expect(defaults.cameraDeviceID == nil, "Camera capture must remain off by default")
        let selected = try parseRecordCliArgs(base + ["--camera-device", "camera-1"]).get()
        try expect(selected.cameraDeviceID == "camera-1", "Explicit camera device ID must be preserved")
        if case .success = parseRecordCliArgs(base + ["--camera-device", "--system-audio"]) {
            throw AssertionFailure(message: "A missing camera ID must not consume the next option")
        }
        if case .success = parseRecordCliArgs(base + ["--camera-device", "camera-1", "--camera-device", "camera-2"]) {
            throw AssertionFailure(message: "Duplicate camera device IDs must be rejected")
        }

        let screenPTS = CMTime(value: 100, timescale: 100)
        try expect(CaptureCameraTimeline.isAtOrAfterScreenAnchor(cameraPTS: screenPTS, screenPTS: screenPTS),
                   "A camera sample exactly at the screen anchor is writable")
        try expect(!CaptureCameraTimeline.isAtOrAfterScreenAnchor(
            cameraPTS: CMTime(value: 99, timescale: 100), screenPTS: screenPTS
        ), "Camera preroll before the screen anchor must be dropped")
        try expect(!CaptureCameraTimeline.isAtOrAfterScreenAnchor(cameraPTS: screenPTS, screenPTS: nil),
                   "Camera samples received before the screen anchor must be preview-only")
        try expect(CaptureCameraTimeline.offsetMs(cameraPTS: CMTime(value: 225, timescale: 100), screenPTS: screenPTS) == 1_250,
                   "Camera offset must use the source clock delta in milliseconds")
        try expect(CaptureCameraTimeline.offsetMs(cameraPTS: screenPTS, screenPTS: screenPTS) == 0,
                   "The first video frame maps to exactly zero")
        try expect(CaptureCameraTimeline.offsetMs(cameraPTS: CMTime(value: 99, timescale: 100), screenPTS: screenPTS) == nil,
                   "A pre-anchor camera frame cannot create a track with a negative start")
        try expect(CaptureCameraTimeline.hostTime(cameraPTS: .invalid, synchronizationClock: CMClockGetHostTimeClock()) == nil,
                   "Invalid camera timestamps must not enter the host clock timeline")
        let hostClock = CMClockGetHostTimeClock()
        let now = CMClockGetTime(hostClock)
        try expect(CaptureCameraTimeline.hostTime(cameraPTS: now, synchronizationClock: hostClock) == now,
                   "Camera timestamps already on the host clock remain unchanged")
        try expect(CaptureCameraFormatPolicy.selectedPixelFormat(from: [
            kCVPixelFormatType_32BGRA, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
        ]) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                   "Use the preferred compatible bi-planar format")
        try expect(CaptureCameraFormatPolicy.selectedPixelFormat(from: [kCVPixelFormatType_32BGRA]) == kCVPixelFormatType_32BGRA,
                   "Fall back to a supported RGB camera format")
        try expect(CaptureCameraFormatPolicy.selectedPixelFormat(from: [0x12345678]) == nil,
                   "Leave output format negotiation to AVFoundation when no preferred format is available")
        try expect(CaptureCameraRecoveryPolicy.delaySeconds(after: 1) == 0.5 &&
                   CaptureCameraRecoveryPolicy.delaySeconds(after: 2) == 1.0 &&
                   CaptureCameraRecoveryPolicy.delaySeconds(after: 3) == 2.0 &&
                   CaptureCameraRecoveryPolicy.delaySeconds(after: 4) == nil,
                   "Automatic recovery must be bounded with exponential delays")
    }

    private static func makeCameraSample(at pts: CMTime) throws -> CMSampleBuffer {
        let width = 64
        let height = 48
        var pixelBuffer: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &pixelBuffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer,
              CVPixelBufferLockBaseAddress(pixelBuffer, []) == kCVReturnSuccess,
              let base = CVPixelBufferGetBaseAddress(pixelBuffer)?.assumingMemoryBound(to: UInt8.self) else {
            throw AssertionFailure(message: "Could not allocate and lock synthetic camera pixels")
        }
        for row in 0..<height {
            for column in 0..<width {
                let offset = row * CVPixelBufferGetBytesPerRow(pixelBuffer) + column * 4
                base[offset] = 0x40
                base[offset + 1] = 0x80
                base[offset + 2] = 0xD0
                base[offset + 3] = 0xFF
            }
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])

        var format: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixelBuffer, formatDescriptionOut: &format
        ) == noErr, let format else {
            throw AssertionFailure(message: "Could not create synthetic camera format")
        }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: pixelBuffer,
            formatDescription: format,
            sampleTiming: &timing,
            sampleBufferOut: &sample
        ) == noErr, let sample else {
            throw AssertionFailure(message: "Could not create synthetic camera sample buffer")
        }
        return sample
    }

    private static func testCameraRecorderSyntheticSampleAndMovie() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ass-camera-writer-selftest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let output = root.appendingPathComponent("camera.mov")
        let previewCount = CameraPreviewSampleCount()
        let hostClock = CMClockGetHostTimeClock()
        let recorder = CaptureCameraRecorder(
            testOutputURL: output,
            synchronizationClock: hostClock,
            onPreviewSample: { _ in previewCount.increment() },
            warning: { _ in }
        )
        let screenAnchor = CMClockGetTime(hostClock)
        recorder.anchorToScreenFirstFrame(screenAnchor)

        let preroll = try makeCameraSample(at: CMTimeSubtract(screenAnchor, CMTime(value: 1, timescale: 30)))
        await recorder.appendSyntheticSampleForSelfTest(preroll)
        try expect(previewCount.value == 0, "Pre-anchor pixels must not be published as recorded live video")
        try expect(!FileManager.default.fileExists(atPath: output.path), "Preroll must not create a camera movie")

        for index in 0..<12 {
            let pts = CMTimeAdd(screenAnchor, CMTime(value: Int64(index), timescale: 30))
            await recorder.appendSyntheticSampleForSelfTest(try makeCameraSample(at: pts))
            try await Task.sleep(for: .milliseconds(15))
        }
        let track = await recorder.stop(screenFirstPTS: screenAnchor, timeout: 4)
        try expect(track?.mediaPath == "media/camera.mov", "Accepted synthetic frames must produce cameraTrack")
        try expect(track?.startOffsetMs == 0, "The first accepted video frame must align to the screen anchor")
        try expect(previewCount.value > 0, "The live preview callback must run only after a writer append")
        let asset = AVURLAsset(url: output)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        let duration = try await asset.load(.duration)
        try expect(tracks.count == 1 && duration.seconds > 0.1, "The production writer must produce a readable camera.mov")
    }

    private static func testCameraStopDeadlineResolvesBeforeHungQueueAndOnlyOnce() async throws {
        let queue = DispatchQueue(label: "agent.capture.camera.finish-gate-self-test")
        queue.suspend()
        let lateAttemptWon = CameraGateWinnerState()
        let lateTrack = RecordingCameraTrack(mediaPath: "media/camera.mov", startOffsetMs: 0)
        let result = await withCheckedContinuation { (continuation: CheckedContinuation<RecordingCameraTrack?, Never>) in
            let gate = CameraFinishGate(continuation)
            queue.async {
                lateAttemptWon.set(gate.resolve(lateTrack))
            }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(30)) {
                _ = gate.resolve(nil)
                queue.resume()
            }
        }
        try expect(result == nil, "The camera deadline must resume with no track before hung queue cleanup")
        await withCheckedContinuation { done in queue.async { done.resume() } }
        try expect(!lateAttemptWon.get(), "A late finish must not publish a camera track after timeout won")
    }

    private static func testStaticScreenStopTailAndWriterBackpressure() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ass-screen-writer-stop-selftest-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        func record(
            _ name: String,
            readiness: StopWriterReadinessSequence?,
            withAudio: Bool = false, withCamera: Bool = false
        ) async throws -> (manifest: SessionManifest, videoDuration: Double, audioDuration: Double?) {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            let win = WindowInfo(
                windowId: 1, pid: 1, appName: "Synthetic", bundleId: "test.synthetic",
                title: name, bounds: RectBox(x: 0, y: 0, w: 64, h: 48), isOnScreen: true, layer: 0
            )
            let engine = try ScreenCaptureEngine(windowInfo: win, outDir: dir, fps: 30, showsCursor: false)
            let hostNow = CMClockGetTime(CMClockGetHostTimeClock())
            let firstPTS = CMTimeSubtract(hostNow, CMTime(value: 3, timescale: 10))
            engine.seedSessionForSelfTest(
                anchorNs: MonotonicClock.nowNs() - 300_000_000,
                firstPTS: firstPTS,
                sourceWidth: 64,
                sourceHeight: 48,
                scaleFactor: 1
            )
            let audioSample = try withAudio ? StopAudioFixture.sample(at: firstPTS) : nil
            try engine.seedStaticVideoWriterForSelfTest(
                width: 64, height: 48, firstPTS: firstPTS, audioSample: audioSample
            )
            engine.setStreamStopOverrideForSelfTest {}
            if let readiness {
                engine.setStopWriterReadyOverrideForSelfTest { readiness.next() }
            }
            if withCamera {
                let recorder = CaptureCameraRecorder(testOutputURL: dir.appendingPathComponent("media/camera.mov"),
                                                    synchronizationClock: CMClockGetHostTimeClock(), warning: { _ in })
                engine.useCameraRecorderForSelfTest(recorder)
                recorder.anchorToScreenFirstFrame(firstPTS)
                for index in 0..<3 {
                    let pts = firstPTS + CMTime(value: 250, timescale: 1000) + CMTime(value: Int64(index), timescale: 30)
                    await recorder.appendSyntheticSampleForSelfTest(try makeCameraSample(at: pts))
                    try await Task.sleep(for: .milliseconds(16))
                }
            }
            let stopped = try await engine.stop()
            if withCamera {
                let persisted = try JSONDecoder().decode(SessionManifest.self, from: Data(contentsOf: URL(fileURLWithPath: stopped.manifestPath)))
                try expect(persisted.cameraTrack?.startOffsetMs == 250 && persisted.durationMs > 250,
                           "The delayed webcam must overlap the saved static screen")
                let cameraVideos = try await AVURLAsset(url: dir.appendingPathComponent("media/camera.mov")).loadTracks(withMediaType: .video)
                try expect(cameraVideos.count == 1, "The persisted independent webcam track must open")
            }
            guard let video = try await AVURLAsset(url: dir.appendingPathComponent("media/screen.mov"))
                .loadTracks(withMediaType: .video).first else {
                throw AssertionFailure(message: "Static-screen stop must preserve a readable video track")
            }
            let asset = AVURLAsset(url: dir.appendingPathComponent("media/screen.mov"))
            let duration = CMTimeGetSeconds(try await video.load(.timeRange).duration)
            let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
            let audioDuration: Double?
            if let audioTrack {
                audioDuration = CMTimeGetSeconds(try await audioTrack.load(.timeRange).duration)
            } else {
                audioDuration = nil
            }
            return (stopped.manifest, duration, audioDuration)
        }

        let staticScreen = try await record("static-no-audio", readiness: nil, withCamera: true)
        try expect(staticScreen.videoDuration > 0.25,
                   "A static screen without audio must be held through stop; expected >250ms, got \(staticScreen.videoDuration)s")
        try expect(staticScreen.manifest.durationMs >= 250,
                   "The manifest must use the held static-screen video duration")

        let transient = try await record("transient-backpressure", readiness: StopWriterReadinessSequence([false, false, false, true]), withAudio: true)
        try expect(transient.videoDuration > 0.25 && transient.manifest.durationMs >= 250,
                   "A temporarily busy video input must retry its held frame and preserve stop-time duration")
        try expect((transient.audioDuration ?? 0) >= 0.20,
                   "The synthetic AAC track must remain present after temporary video backpressure")

        let persistent = try await record("persistent-backpressure", readiness: StopWriterReadinessSequence([false]), withAudio: true)
        try expect(FileManager.default.fileExists(atPath: root.appendingPathComponent("persistent-backpressure/manifest.json").path),
                   "Persistent stop-time backpressure must not cancel the already-written recording")
        try expect(persistent.videoDuration > 0 && persistent.manifest.durationMs > 0,
                   "Persistent backpressure must still finalize the existing video sample and truthful duration")
        try expect((persistent.audioDuration ?? 0) >= 0.20,
                   "Persistent video backpressure must preserve the already-written synthetic AAC track")
        try expect(abs(Int64((persistent.videoDuration * 1000).rounded()) - persistent.manifest.durationMs) <= 1,
                   "The manifest duration must match the finalized video track after backpressure fallback")

        try expect(ScreenCaptureEngine.cameraTrackForScreenDuration(
            RecordingCameraTrack(mediaPath: "media/camera.mov", startOffsetMs: Int(clamping: persistent.manifest.durationMs)),
            durationMs: persistent.manifest.durationMs
        ) == nil, "A camera track beginning after the finalized screen video must not be referenced by the manifest")
    }

    static func runAll() async -> SelfTestReport {
        let syncCases: [(String, () throws -> Void)] = [
            ("first_frame_anchor_compensates_delay", testFirstFrameAnchorDelay),
            ("first_frame_anchor_accepts_small_presentation_lead", testFirstFramePresentationLead),
            ("abnormal_first_frame_clock_rejects", testAbnormalFirstFrameClockRejects),
            ("same_pid_occlusion_and_focus_guard", testSamePidOcclusionAndFocus),
            ("ax_window_disambiguation_and_ambiguity", testAXWindowSelection),
            ("ax_clipped_normalized_bounds", testClippedNormalizedBounds),
            ("geometry_transition_and_unresolved_mapping", testGeometryTransition),
            ("fullscreen_window_auxiliary_band_mapping", testFullscreenWindowAuxiliaryBandMapping),
            ("normalized_window_frame_strips_auxiliary_pixels", testNormalizedWindowFrame),
            ("partial_input_reports_partial_and_none_effects", testPartialInputActionEffect),
            ("engine_epoch_stale_and_non_overwrite", testEngineEpochAndEvents),
            ("oversized_jsonl_line_discards_tail_and_preserves_next_line", testOversizedJsonlLineDiscardsTail),
            ("invalid_mask_event_is_rejected_without_persisting", testInvalidMaskEventIsRejectedWithoutPersisting),
            ("type_text_rechecks_focus_and_session_before_each_chunk", testTypeTextRechecksFocusAndSessionBeforeEachChunk),
            ("display_coord_normalization_and_negative_secondary_clipping", testDisplayCoordNormalizationAndNegativeClipping),
            ("display_max_pixel_width_scaling_and_scale_factor", testDisplayMaxPixelWidthScaling),
            ("display_cli_arg_parsing_and_mutual_exclusion", testDisplayCliArgParsing),
            ("audio_cli_flags_are_explicit_and_independent", testAudioCliFlags),
            ("camera_capture_is_opt_in_and_uses_screen_clock_offset", testCameraCliOptionAndSyncOffset),
            ("audio_interruption_emits_once_then_resumes", testAudioInterruption),
            ("display_mode_geometry_and_auto_app_switch_debounce", testDisplayGeometryAndAutoAppSwitchDebounce),
            ("display_region_cli_parsing_and_bounds_validation", testDisplayRegionCliParsingAndBoundsValidation),
            ("display_region_source_rect_dimensions_focus_and_metadata", testDisplayRegionSourceRectDimensionsFocusAndMetadata),
            ("camera_and_click_style_enum_schema_parity", testCameraAndClickStyleSchemaParity)
        ]

        let asyncCases: [(String, () async throws -> Void)] = [
            ("camera_preview_publisher_synthetic_sample_no_device", CameraPreviewPublisherSelfTest.run),
            ("camera_recorder_synthetic_sample_anchor_preview_and_movie", testCameraRecorderSyntheticSampleAndMovie),
            ("static_screen_stop_extends_and_writer_backpressure_preserves_movie", testStaticScreenStopTailAndWriterBackpressure),
            ("camera_stop_deadline_precedes_hung_queue_and_resolves_once", testCameraStopDeadlineResolvesBeforeHungQueueAndOnlyOnce),
            ("pending_geometry_blocks_input_until_frame_commits", testPendingGeometryUntilFrameCommits),
            ("interleaved_stale_frame_preserves_newer_pending_geometry", testInterleavedStaleFramePreservesPending),
            ("stale_sampled_frame_before_pending_observation_is_rejected", testStaleSampledFrameBeforePendingRejected),
            ("frame_callback_first_observing_translation_defers_to_pending_until_next_frame", testFrameCallbackFirstMoveRegistersPending),
            ("unresolved_geometry_emits_fatal_and_fails_stop", testUnresolvedGeometryFatalAndStopFailure),
            ("post_move_reverify_blocks_scroll_and_click_with_partial_effect", testPostMoveReverifyBlocksScrollAndClick),
            ("event_sink_write_partial_and_sync_failures_abort_manifest", testEventSinkWritePartialAndSyncFailuresAbortManifest),
            ("event_sink_rollback_failure_marks_log_corrupted_and_aborts_manifest", testEventSinkRollbackFailureMarksCorrupted),
            ("async_fatal_defers_exit_until_in_flight_act_emits_partial_result", testAsyncFatalDefersExitUntilInFlightActEmitsPartialResult),
            ("atomic_step_gate_blocks_dispatch_when_fatal_arrives_before_dispatch", testAtomicStepGateBlocksDispatchWhenFatalArrivesBeforeDispatch),
            ("display_mode_rejects_inspect_and_act_with_unsupported_capture_mode", testDisplayModeRejectsInspectAndAct)
        ]

        var results: [SelfTestCaseResult] = []
        var passCount = 0
        var failCount = 0

        for (name, fn) in syncCases {
            do {
                try fn()
                passCount += 1
                results.append(SelfTestCaseResult(name: name, passed: true, detail: nil))
            } catch let err as AssertionFailure {
                failCount += 1
                results.append(SelfTestCaseResult(name: name, passed: false, detail: err.message))
            } catch {
                failCount += 1
                results.append(SelfTestCaseResult(name: name, passed: false, detail: error.localizedDescription))
            }
        }

        for (name, fn) in asyncCases {
            do {
                try await fn()
                passCount += 1
                results.append(SelfTestCaseResult(name: name, passed: true, detail: nil))
            } catch let err as AssertionFailure {
                failCount += 1
                results.append(SelfTestCaseResult(name: name, passed: false, detail: err.message))
            } catch {
                failCount += 1
                results.append(SelfTestCaseResult(name: name, passed: false, detail: error.localizedDescription))
            }
        }

        return SelfTestReport(
            ok: failCount == 0,
            passed: passCount,
            failed: failCount,
            tests: results
        )
    }

    private static func testFirstFrameAnchorDelay() throws {
        let firstPTS = CMTime(value: 100_000_000_000, timescale: 1_000_000_000)
        // Simulate 45ms delay between sample capture (100.000s) and append completion (100.045s)
        let hostClockNow = CMTime(value: 100_045_000_000, timescale: 1_000_000_000)
        let continuousNowNs: UInt64 = 500_045_000_000

        let anchorNs = try MonotonicClock.resolveFirstFrameAnchorNs(
            framePTS: firstPTS,
            hostClockNow: hostClockNow,
            continuousNowNs: continuousNowNs
        )
        try expect(anchorNs == 500_000_000_000, "Expected compensated anchor 500000000000, got \(anchorNs)")

        let frameAt1s = CMTime(value: 101_000_000_000, timescale: 1_000_000_000)
        let eventContinuousAt1s: UInt64 = 501_000_000_000
        let frameUs = MonotonicClock.framePtsUs(framePTS: frameAt1s, firstPTS: firstPTS)
        let eventUs = MonotonicClock.ptsUs(eventContinuousNs: eventContinuousAt1s, anchorContinuousNs: anchorNs)
        try expect(frameUs == 1_000_000 && eventUs == 1_000_000, "Expected 0 drift (1000000us), got frame=\(frameUs), event=\(eventUs)")
    }

    private static func testFirstFramePresentationLead() throws {
        let hostNow = CMTime(value: 100_000_000_000, timescale: 1_000_000_000)
        let firstPTS = CMTime(value: 100_002_006_750, timescale: 1_000_000_000)
        let continuousNow: UInt64 = 500_000_000_000
        let anchor = try MonotonicClock.resolveFirstFrameAnchorNs(
            framePTS: firstPTS, hostClockNow: hostNow, continuousNowNs: continuousNow
        )
        try expect(anchor == 500_002_006_750, "The captured frame leads the callback by 2.00675ms; preserve the signed offset")
        try expect(MonotonicClock.ptsUs(eventContinuousNs: continuousNow, anchorContinuousNs: anchor) == 0,
                   "An event before the first frame must still start at media time zero")
        let frameAt1s = CMTimeAdd(firstPTS, CMTime(value: 1, timescale: 1))
        let frameUs = MonotonicClock.framePtsUs(framePTS: frameAt1s, firstPTS: firstPTS)
        let eventUs = MonotonicClock.ptsUs(eventContinuousNs: 501_002_006_750, anchorContinuousNs: anchor)
        try expect(frameUs == 1_000_000 && eventUs == frameUs, "The lead must not introduce frame/event drift")
    }

    private static func testAbnormalFirstFrameClockRejects() throws {
        let hostNow = CMTime(value: 100_000_000_000, timescale: 1_000_000_000)
        let contNow: UInt64 = 500_000_000_000

        // 1. Invalid / indefinite PTS must throw instead of silently falling back
        var threwInvalid = false
        do {
            _ = try MonotonicClock.resolveFirstFrameAnchorNs(
                framePTS: .invalid,
                hostClockNow: hostNow,
                continuousNowNs: contNow
            )
        } catch {
            threwInvalid = true
        }
        try expect(threwInvalid, "Invalid frame PTS must throw")

        // 2. A substantial PTS lead still indicates a clock mismatch.
        let futurePTS = CMTime(value: 100_100_000_000, timescale: 1_000_000_000)
        var threwNegativeDelta = false
        do {
            _ = try MonotonicClock.resolveFirstFrameAnchorNs(
                framePTS: futurePTS,
                hostClockNow: hostNow,
                continuousNowNs: contNow
            )
        } catch {
            threwNegativeDelta = true
        }
        try expect(threwNegativeDelta, "A 100ms presentation lead must throw")

        // 3. Delay >= 5.0s must throw instead of silently falling back
        let stalePTS = CMTime(value: 94_900_000_000, timescale: 1_000_000_000)
        var threwStale = false
        do {
            _ = try MonotonicClock.resolveFirstFrameAnchorNs(
                framePTS: stalePTS,
                hostClockNow: hostNow,
                continuousNowNs: contNow
            )
        } catch {
            threwStale = true
        }
        try expect(threwStale, "Stale >= 5s frame delay must throw")
    }

    private static func testSamePidOcclusionAndFocus() throws {
        let siblingAhead = RawWindowEntry(
            windowId: 202,
            pid: 500,
            bounds: RectBox(x: 100, y: 100, w: 300, h: 300),
            isOnScreen: true,
            layer: 0,
            alpha: 1.0
        )
        let boundWin = RawWindowEntry(
            windowId: 101,
            pid: 500,
            bounds: RectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0,
            alpha: 1.0
        )

        let occludedEntries = [siblingAhead, boundWin]
        try expect(WindowInspector.isPointOccluded(Point2D(x: 200, y: 200), targetWindowId: 101, in: occludedEntries), "Same-PID sibling window ahead must occlude (200,200)")
        try expect(!WindowInspector.isPointOccluded(Point2D(x: 600, y: 200), targetWindowId: 101, in: occludedEntries), "Uncovered point (600,200) must not be occluded")
        try expect(WindowInspector.isAnotherSamePidWindowAhead(targetWindowId: 101, ownerPid: 500, in: occludedEntries), "Must detect same-PID window ahead")

        let frontEntries = [boundWin, siblingAhead]
        try expect(!WindowInspector.isPointOccluded(Point2D(x: 200, y: 200), targetWindowId: 101, in: frontEntries), "Frontmost bound window must not be occluded")
        try expect(!WindowInspector.isAnotherSamePidWindowAhead(targetWindowId: 101, ownerPid: 500, in: frontEntries), "Frontmost bound window must pass same-PID focus order check")
        try expect(WindowInspector.isPointOccluded(Point2D(x: 200, y: 200), targetWindowId: 999, in: occludedEntries), "Missing window must fail closed")
    }

    private static func testAXWindowSelection() throws {
        let target = RectBox(x: 100, y: 100, w: 800, h: 600)
        let stackedSameTitle = [
            AXWindowCandidate(index: 0, title: "Notes", bounds: target),
            AXWindowCandidate(index: 1, title: "Notes", bounds: target)
        ]
        try expect(
            WindowInspector.selectTargetWindowIndex(candidates: stackedSameTitle, targetBounds: target, targetTitle: "Notes") == .ambiguous,
            "Stacked identical-title AX windows must return .ambiguous"
        )

        let stackedDistinctTitles = [
            AXWindowCandidate(index: 0, title: "Scratchpad", bounds: target),
            AXWindowCandidate(index: 1, title: "Main Note", bounds: target)
        ]
        try expect(
            WindowInspector.selectTargetWindowIndex(candidates: stackedDistinctTitles, targetBounds: target, targetTitle: "Main Note") == .matched(1),
            "Distinct title must disambiguate stacked AX windows"
        )

        let disjoint = [
            AXWindowCandidate(index: 0, title: "Main Note", bounds: RectBox(x: 1200, y: 100, w: 800, h: 600))
        ]
        try expect(
            WindowInspector.selectTargetWindowIndex(candidates: disjoint, targetBounds: target, targetTitle: "Main Note") == .none,
            "Disjoint AX window must return .none"
        )
    }

    private static func testClippedNormalizedBounds() throws {
        let win = RectBox(x: 100, y: 100, w: 800, h: 600)
        let disjoint = RectBox(x: 1000, y: 100, w: 120, h: 40)
        try expect(WindowInspector.clippedNormalizedBounds(elementRect: disjoint, windowBounds: win) == nil, "Disjoint element must yield nil")

        let partial = RectBox(x: 50, y: 250, w: 150, h: 60)
        guard let clipped = WindowInspector.clippedNormalizedBounds(elementRect: partial, windowBounds: win) else {
            throw AssertionFailure(message: "Partial overlap must yield clipped bounds")
        }
        try expect(abs(clipped.x - 0.0) < 1e-6, "Clipped x mismatch")
        try expect(abs(clipped.y - 0.25) < 1e-6, "Clipped y mismatch")
        try expect(abs(clipped.w - (100.0 / 800.0)) < 1e-6, "Clipped w mismatch")
        try expect(abs(clipped.h - (60.0 / 600.0)) < 1e-6, "Clipped h mismatch")
    }

    private static func testGeometryTransition() throws {
        let initial = RectBox(x: 100, y: 100, w: 800, h: 600)
        let moved = RectBox(x: 320, y: 180, w: 800, h: 600)

        let moveCheck = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: initial,
            initialScaleFactor: 2.0,
            currentBounds: initial,
            currentScaleFactor: 2.0,
            liveBounds: moved,
            liveScaleFactor: 2.0,
            frameContentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
            frameContentScale: 1.0,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: 1600,
            expectedSourceHeight: 1200
        )
        try expect(moveCheck.isResolved && moveCheck.epochChanged && moveCheck.newBounds == moved, "Pure translation must resolve and increment epoch")

        let resized = RectBox(x: 100, y: 100, w: 960, h: 600)
        let resizeCheck = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: initial,
            initialScaleFactor: 2.0,
            currentBounds: initial,
            currentScaleFactor: 2.0,
            liveBounds: resized,
            liveScaleFactor: 2.0,
            frameContentRect: nil,
            frameContentScale: nil,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: 1600,
            expectedSourceHeight: 1200
        )
        try expect(!resizeCheck.isResolved && resizeCheck.epochChanged, "Resize must mark unresolved mapping")

        let crossScaleCheck = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: initial,
            initialScaleFactor: 2.0,
            currentBounds: initial,
            currentScaleFactor: 2.0,
            liveBounds: moved,
            liveScaleFactor: 1.0,
            frameContentRect: nil,
            frameContentScale: nil,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: 1600,
            expectedSourceHeight: 1200
        )
        try expect(!crossScaleCheck.isResolved, "Cross-scale change must mark unresolved mapping")

        let missingWindowCheck = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: initial,
            initialScaleFactor: 2.0,
            currentBounds: initial,
            currentScaleFactor: 2.0,
            liveBounds: nil,
            liveScaleFactor: nil,
            frameContentRect: nil,
            frameContentScale: nil,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: 1600,
            expectedSourceHeight: 1200
        )
        try expect(!missingWindowCheck.isResolved, "Missing window must mark unresolved mapping")
    }

    private static func testFullscreenWindowAuxiliaryBandMapping() throws {
        let main = RectBox(x: 1710, y: 27, w: 1920, h: 1080)
        let top = RectBox(x: 1710, y: -5, w: 1920, h: 32)
        let bottom = RectBox(x: 1710, y: 1107, w: 1920, h: 32)
        let contentScale = Double(Float(1080.0 / 1112.0))
        let contentRect = CGRect(x: (1920.0 - 1920.0 * contentScale) / 2, y: 0,
                                 width: 1920.0 * contentScale, height: 1080)

        func check(_ auxiliary: [RectBox], backingScale: Int = 1, rect: CGRect? = nil) -> FrameGeometryCheckResult {
            ScreenCaptureEngine.evaluateGeometryTransition(
                initialBounds: main,
                initialScaleFactor: Double(backingScale),
                currentBounds: main,
                currentScaleFactor: Double(backingScale),
                liveBounds: main,
                liveScaleFactor: Double(backingScale),
                frameContentRect: rect ?? contentRect,
                frameContentScale: contentScale,
                pixelWidth: 1920 * backingScale,
                pixelHeight: 1080 * backingScale,
                expectedSourceWidth: 1920 * backingScale,
                expectedSourceHeight: 1080 * backingScale,
                auxiliaryBounds: { auxiliary }
            )
        }

        for backingScale in [1, 2] {
            let result = check([top], backingScale: backingScale)
            guard result.isResolved, let crop = result.sourceCropRectPx else {
                throw AssertionFailure(message: result.failureReason ?? "Expected a crop for the auxiliary band")
            }
            let scale = Double(backingScale)
            try expect(!result.epochChanged && result.newBounds == main, "Only the composite surface changed")
            try expect(abs(crop.minX - contentRect.minX * scale) < 0.01, "Horizontal letterbox must be removed")
            try expect(abs(crop.minY - 32 * contentScale * scale) < 0.01, "Crop must start below the toolbar")
            try expect(abs(crop.width - 1920 * contentScale * scale) < 0.01, "Crop width must cover the main window")
            try expect(abs(crop.height - 1080 * contentScale * scale) < 0.01, "Crop height must cover the main window")
        }
        try expect(!check([]).isResolved, "An unexplained composite cannot be accepted")
        try expect(!check([top, bottom]).isResolved, "An ambiguous crop origin cannot be accepted")
        try expect(!check([top], rect: contentRect.offsetBy(dx: -80, dy: 0)).isResolved,
                   "A crop that would truncate the main window cannot be accepted")
    }

    private static func testNormalizedWindowFrame() throws {
        let width = 24
        let height = 18
        var input: CVPixelBuffer?
        let attributes = [kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()] as CFDictionary
        let status = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, attributes, &input)
        guard status == kCVReturnSuccess, let input else {
            throw AssertionFailure(message: "Could not allocate the synthetic frame")
        }
        func writePattern() throws {
            guard CVPixelBufferLockBaseAddress(input, []) == kCVReturnSuccess else {
                throw AssertionFailure(message: "Could not lock the synthetic frame")
            }
            defer { CVPixelBufferUnlockBaseAddress(input, []) }
            guard let base = CVPixelBufferGetBaseAddress(input)?.assumingMemoryBound(to: UInt8.self) else {
                throw AssertionFailure(message: "Synthetic frame has no base address")
            }
            for y in 0..<height {
                for x in 0..<width {
                    let pixel = base.advanced(by: y * CVPixelBufferGetBytesPerRow(input) + x * 4)
                    let inside = (5..<20).contains(x) && (4..<16).contains(y)
                    pixel[0] = inside && y < 10 ? 255 : 0
                    pixel[1] = inside && y >= 10 ? 255 : 0
                    pixel[2] = inside ? 0 : 255
                    pixel[3] = 255
                }
            }
        }
        try writePattern()

        let crop = CGRect(x: 4.25, y: 3.5, width: 16, height: 12.75)
        guard let output = ScreenCaptureEngine.normalizeWindowFrame(
            input, crop: crop, width: width, height: height, pool: nil, context: CIContext()
        ) else {
            throw AssertionFailure(message: "Could not normalize the synthetic frame")
        }
        try expect(CVPixelBufferGetWidth(output) == width && CVPixelBufferGetHeight(output) == height,
                   "Normalized frame must keep the configured canvas")
        guard CVPixelBufferLockBaseAddress(output, .readOnly) == kCVReturnSuccess else {
            throw AssertionFailure(message: "Could not lock the normalized frame")
        }
        defer { CVPixelBufferUnlockBaseAddress(output, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(output)?.assumingMemoryBound(to: UInt8.self) else {
            throw AssertionFailure(message: "Normalized frame has no base address")
        }
        for y in [0, height - 1] {
            for x in [0, width - 1] {
                let pixel = base.advanced(by: y * CVPixelBufferGetBytesPerRow(output) + x * 4)
                let colorIndex = y == 0 ? 0 : 1
                try expect(pixel[colorIndex] >= 253 && pixel[2] <= 2 && pixel[3] >= 253,
                           "Corner (\(x), \(y)) has the wrong color or leaks the auxiliary band")
            }
        }
    }

    private static func testPartialInputActionEffect() throws {
        // 32 ASCII chars -> 2 chunks (16 + 16)
        let longText = "abcdefghijklmnopqrstuvwxyz012345"

        // Case 1: chunk 0 fails before posting any event -> actionEffect == ActionEffect.none (serializes as "none")
        let noneRes = InputDriver.typeText(longText) { _, _ in false }
        try expect(!noneRes.ok && noneRes.actionEffect == ActionEffect.none, "Failure on first chunk must report actionEffect = .none")
        let noneEncoded = JSONOut.encodeLine(noneRes) ?? ""
        try expect(noneEncoded.contains("\"actionEffect\":\"none\""), "Encoded ActionResult must serialize explicit \"actionEffect\":\"none\"")

        // Case 2: chunk 0 succeeds, chunk 1 fails -> actionEffect == ActionEffect.partial
        let partialRes = InputDriver.typeText(longText) { chunkIdx, _ in chunkIdx == 0 }
        try expect(!partialRes.ok && partialRes.actionEffect == ActionEffect.partial, "Failure after first chunk posted must report actionEffect = .partial")
        let partialErrEncoded = JSONOut.encodeLine(RecordErrorPayload(code: "INPUT_FAILED", message: partialRes.detail ?? "", actionEffect: partialRes.actionEffect)) ?? ""
        try expect(partialErrEncoded.contains("\"actionEffect\":\"partial\""), "Encoded RecordErrorPayload must serialize \"actionEffect\":\"partial\"")

        // Case 3: all chunks succeed -> actionEffect == ActionEffect.applied
        let appliedRes = InputDriver.typeText(longText) { _, _ in true }
        try expect(appliedRes.ok && appliedRes.actionEffect == ActionEffect.applied, "Full text post must report actionEffect = .applied")
    }

    private static func testEngineEpochAndEvents() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-selftest-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let initialWin = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )
        let engine = try ScreenCaptureEngine(windowInfo: initialWin, outDir: tmpDir, fps: 60, showsCursor: false)

        // Second init into same directory must fail with SESSION_EXISTS
        do {
            _ = try ScreenCaptureEngine(windowInfo: initialWin, outDir: tmpDir, fps: 60, showsCursor: false)
            throw AssertionFailure(message: "Expected SESSION_EXISTS on duplicate outDir initialization")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "SESSION_EXISTS", "Expected SESSION_EXISTS, got \(capErr.errorCode)")
        }

        // Stale epoch event must be rejected
        do {
            _ = try engine.appendEvent(
                actionId: "a1",
                phase: .preFocus,
                expectedGeometryEpoch: 99,
                bbox: RectBox(x: 0.1, y: 0.1, w: 0.2, h: 0.1),
                cursor: nil,
                click: nil,
                semanticLabel: "bad"
            )
            throw AssertionFailure(message: "Expected STALE_GEOMETRY on mismatched epoch")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "STALE_GEOMETRY", "Expected STALE_GEOMETRY, got \(capErr.errorCode)")
        }

        // Valid event appends and writes hostTimeNsStr
        let (_, ev) = try engine.appendEvent(
            actionId: "a1",
            phase: .preFocus,
            expectedGeometryEpoch: 1,
            bbox: RectBox(x: 0.1, y: 0.1, w: 0.2, h: 0.1),
            cursor: nil,
            click: nil,
            semanticLabel: "btn"
        )
        try expect(ev.hostTimeNsStr == String(ev.hostTimeNs), "hostTimeNsStr must match hostTimeNs")
    }

    private static func testPendingGeometryUntilFrameCommits() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-pending-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let initialWin = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )
        let engine = try ScreenCaptureEngine(windowInfo: initialWin, outDir: tmpDir, fps: 60, showsCursor: false)
        let firstPTS = CMTime(value: 100_000_000_000, timescale: 1_000_000_000)
        engine.seedSessionForSelfTest(
            anchorNs: 500_000_000_000,
            firstPTS: firstPTS,
            sourceWidth: 1600,
            sourceHeight: 1200,
            scaleFactor: 2.0
        )

        let movedWin = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 260, y: 180, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )

        // 1. Monitor observes translation at anchor + 500ms -> MUST throw GEOMETRY_PENDING_FRAME and NOT advance epoch yet
        do {
            _ = try engine.observeLiveGeometry(
                movedWin,
                notifyOnUnresolved: false,
                observedAtContinuousNs: 500_500_000_000
            )
            throw AssertionFailure(message: "Expected GEOMETRY_PENDING_FRAME on newly observed move")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "GEOMETRY_PENDING_FRAME", "Expected GEOMETRY_PENDING_FRAME, got \(capErr.errorCode)")
        }

        let stateBeforeFrame = engine.currentGeometryStateForSelfTest()
        try expect(stateBeforeFrame.epoch == 1, "Epoch must stay 1 until frame commits")
        try expect(stateBeforeFrame.pending?.observedBounds == movedWin.bounds, "Pending transition must record moved bounds")
        try expect(stateBeforeFrame.epochs.count == 1, "geometryEpochs must not append before frame confirmation")

        // 2. Events during pending frame confirmation must be rejected with GEOMETRY_PENDING_FRAME
        do {
            _ = try engine.appendEvent(
                actionId: "during_pending",
                phase: .mark,
                expectedGeometryEpoch: 1,
                bbox: RectBox(x: 0.1, y: 0.1, w: 0.2, h: 0.1),
                cursor: nil,
                click: nil,
                semanticLabel: "blocked"
            )
            throw AssertionFailure(message: "Expected GEOMETRY_PENDING_FRAME while waiting for frame")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "GEOMETRY_PENDING_FRAME", "Expected GEOMETRY_PENDING_FRAME on event, got \(capErr.errorCode)")
        }

        // 3. Frame arrives, takes snapshot with matching observationSeq, validates mapping, and succeeds commit
        let frameSnap = engine.beginFrameGeometrySnapshot()
        let check = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: frameSnap.initialBounds,
            initialScaleFactor: frameSnap.initialScaleFactor,
            currentBounds: frameSnap.currentBounds,
            currentScaleFactor: frameSnap.currentScaleFactor,
            liveBounds: movedWin.bounds,
            liveScaleFactor: 2.0,
            frameContentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
            frameContentScale: 1.0,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: frameSnap.sourceWidth,
            expectedSourceHeight: frameSnap.sourceHeight
        )
        let frame2PTS = CMTime(value: 101_250_000_000, timescale: 1_000_000_000)
        let frame2PtsUs = MonotonicClock.framePtsUs(framePTS: frame2PTS, firstPTS: firstPTS)
        let committed = engine.commitAppendedFrameGeometry(
            pts: frame2PTS,
            framePtsUs: frame2PtsUs,
            check: check,
            expectedObservationSeq: frameSnap.observationSeq
        )
        try expect(committed, "Matching observationSeq frame commit must succeed")

        let stateAfterFrame = engine.currentGeometryStateForSelfTest()
        try expect(stateAfterFrame.epoch == 2, "Epoch must advance to 2 after frame confirmation")
        try expect(stateAfterFrame.pending == nil, "Pending transition must clear after frame confirmation")
        try expect(stateAfterFrame.epochs.count == 2 && stateAfterFrame.epochs[1].startPtsUs == 1_250_000, "Epoch 2 must use exact framePtsUs")

        // 4. Subsequent event with new epoch 2 succeeds
        let (ep, _) = try engine.appendEvent(
            actionId: "after_frame",
            phase: .mark,
            expectedGeometryEpoch: 2,
            bbox: RectBox(x: 0.2, y: 0.2, w: 0.1, h: 0.1),
            cursor: nil,
            click: nil,
            semanticLabel: "confirmed"
        )
        try expect(ep == 2, "Confirmed event must record epoch 2")
    }

    private static func testInterleavedStaleFramePreservesPending() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let posA = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )
        let posB = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 420, y: 240, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )

        let engine = try ScreenCaptureEngine(windowInfo: posA, outDir: tmpDir, fps: 60, showsCursor: false)
        let firstPTS = CMTime(value: 100_000_000_000, timescale: 1_000_000_000)
        engine.seedSessionForSelfTest(
            anchorNs: 500_000_000_000,
            firstPTS: firstPTS,
            sourceWidth: 1600,
            sourceHeight: 1200,
            scaleFactor: 2.0
        )

        // Step 1: Frame callback A begins snapshot while window is still at A (observationSeq == 0)
        let staleFrameASnap = engine.beginFrameGeometrySnapshot()
        let staleCheckA = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: staleFrameASnap.initialBounds,
            initialScaleFactor: staleFrameASnap.initialScaleFactor,
            currentBounds: staleFrameASnap.currentBounds,
            currentScaleFactor: staleFrameASnap.currentScaleFactor,
            liveBounds: posA.bounds,
            liveScaleFactor: 2.0,
            frameContentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
            frameContentScale: 1.0,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: staleFrameASnap.sourceWidth,
            expectedSourceHeight: staleFrameASnap.sourceHeight
        )
        try expect(!staleCheckA.epochChanged, "Stale frame A observed unchanged bounds A")

        // Step 2: Before frame A commits, window moves to B at anchor + 900ms and monitor records B as pending (observationSeq advances 0 -> 1)
        do {
            _ = try engine.observeLiveGeometry(
                posB,
                notifyOnUnresolved: false,
                observedAtContinuousNs: 500_900_000_000
            )
            throw AssertionFailure(message: "Expected GEOMETRY_PENDING_FRAME for position B")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "GEOMETRY_PENDING_FRAME", "Expected GEOMETRY_PENDING_FRAME, got \(capErr.errorCode)")
        }
        // Repeated steady monitor poll at B must NOT spuriously bump observationSeq again
        do {
            _ = try engine.observeLiveGeometry(
                posB,
                notifyOnUnresolved: false,
                observedAtContinuousNs: 501_050_000_000
            )
        } catch {}

        let pendingState = engine.currentGeometryStateForSelfTest()
        try expect(pendingState.observationSeq == 1, "Pending transition B must advance observationSeq to 1")
        try expect(pendingState.pending?.observedBounds == posB.bounds, "Pending bounds must be B")

        // Step 3: Stale frame A finishes append and attempts commit with old expectedObservationSeq == 0
        let frameAPTS = CMTime(value: 100_800_000_000, timescale: 1_000_000_000)
        let staleCommitted = engine.commitAppendedFrameGeometry(
            pts: frameAPTS,
            framePtsUs: MonotonicClock.framePtsUs(framePTS: frameAPTS, firstPTS: firstPTS),
            check: staleCheckA,
            expectedObservationSeq: staleFrameASnap.observationSeq
        )
        try expect(!staleCommitted, "Stale frame A commit must NOT supersede newer pending observation B")

        let afterStaleState = engine.currentGeometryStateForSelfTest()
        try expect(afterStaleState.epoch == 1, "Epoch must remain 1 after stale frame A commit")
        try expect(afterStaleState.pending?.observedBounds == posB.bounds, "Pending transition B MUST remain intact after stale frame A commit")

        // Step 4: Events must STILL be blocked with GEOMETRY_PENDING_FRAME (even if window were checked again)
        do {
            _ = try engine.appendEvent(
                actionId: "ev_after_stale_a",
                phase: .mark,
                expectedGeometryEpoch: 1,
                bbox: RectBox(x: 0.1, y: 0.1, w: 0.1, h: 0.1),
                cursor: nil,
                click: nil,
                semanticLabel: "still_blocked"
            )
            throw AssertionFailure(message: "Expected GEOMETRY_PENDING_FRAME while B still unconfirmed")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "GEOMETRY_PENDING_FRAME", "Expected GEOMETRY_PENDING_FRAME, got \(capErr.errorCode)")
        }

        // Step 5: Next frame B snapshots (observationSeq == 1), evaluates B, and commits epoch 2 at frame B's PTS
        let frameBSnap = engine.beginFrameGeometrySnapshot()
        let checkB = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: frameBSnap.initialBounds,
            initialScaleFactor: frameBSnap.initialScaleFactor,
            currentBounds: frameBSnap.currentBounds,
            currentScaleFactor: frameBSnap.currentScaleFactor,
            liveBounds: posB.bounds,
            liveScaleFactor: 2.0,
            frameContentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
            frameContentScale: 1.0,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: frameBSnap.sourceWidth,
            expectedSourceHeight: frameBSnap.sourceHeight
        )
        let frameBPTS = CMTime(value: 101_500_000_000, timescale: 1_000_000_000)
        let committedB = engine.commitAppendedFrameGeometry(
            pts: frameBPTS,
            framePtsUs: MonotonicClock.framePtsUs(framePTS: frameBPTS, firstPTS: firstPTS),
            check: checkB,
            expectedObservationSeq: frameBSnap.observationSeq
        )
        try expect(committedB, "Frame B with matching observationSeq == 1 must commit")

        let afterFrameBState = engine.currentGeometryStateForSelfTest()
        try expect(afterFrameBState.epoch == 2, "Epoch must advance to 2 after frame B commits")
        try expect(afterFrameBState.bounds == posB.bounds, "Bounds must update to B")
        try expect(afterFrameBState.pending == nil, "Pending transition must clear after frame B commits")
        try expect(afterFrameBState.epochs.count == 2 && afterFrameBState.epochs[1].startPtsUs == 1_500_000, "Epoch 2 must align to frame B ptsUs")

        let (confirmedEpoch, _) = try engine.appendEvent(
            actionId: "ev_after_b",
            phase: .mark,
            expectedGeometryEpoch: 2,
            bbox: RectBox(x: 0.2, y: 0.2, w: 0.1, h: 0.1),
            cursor: nil,
            click: nil,
            semanticLabel: "unblocked"
        )
        try expect(confirmedEpoch == 2, "Event after frame B confirmation must record epoch 2")
    }

    private static func testStaleSampledFrameBeforePendingRejected() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-stalesample-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let posA = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )
        let posB = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 380, y: 220, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )

        let engine = try ScreenCaptureEngine(windowInfo: posA, outDir: tmpDir, fps: 60, showsCursor: false)
        let firstPTS = CMTime(value: 100_000_000_000, timescale: 1_000_000_000)
        let anchorNs: UInt64 = 500_000_000_000
        engine.seedSessionForSelfTest(
            anchorNs: anchorNs,
            firstPTS: firstPTS,
            sourceWidth: 1600,
            sourceHeight: 1200,
            scaleFactor: 2.0
        )

        // 1. Old frame was sampled at t = 100ms while window was still at A (callback delayed)
        let oldSamplePTS = CMTime(value: 100_100_000_000, timescale: 1_000_000_000)
        let oldSamplePtsUs = MonotonicClock.framePtsUs(framePTS: oldSamplePTS, firstPTS: firstPTS)
        try expect(oldSamplePtsUs == 100_000, "Old frame ptsUs must be 100_000")

        // 2. At t = 120ms, window moves to B and monitor registers pending transition (observedAtContinuousNs = anchor + 120ms)
        let moveObservedAtNs = anchorNs + 120_000_000
        do {
            _ = try engine.observeLiveGeometry(
                posB,
                notifyOnUnresolved: false,
                observedAtContinuousNs: moveObservedAtNs
            )
            throw AssertionFailure(message: "Expected GEOMETRY_PENDING_FRAME when move observed at 120ms")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "GEOMETRY_PENDING_FRAME", "Expected GEOMETRY_PENDING_FRAME, got \(capErr.errorCode)")
        }

        // 3. Delayed callback for old frame (sampled at 100ms) starts at t = 130ms:
        //    even though it reads seq == 1 and live bounds B, its sample time (anchor + 100ms) < pending.observedAtContinuousNs (anchor + 120ms)
        let delayedSnap = engine.beginFrameGeometrySnapshot()
        let delayedCheckReadingB = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: delayedSnap.initialBounds,
            initialScaleFactor: delayedSnap.initialScaleFactor,
            currentBounds: delayedSnap.currentBounds,
            currentScaleFactor: delayedSnap.currentScaleFactor,
            liveBounds: posB.bounds,
            liveScaleFactor: 2.0,
            frameContentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
            frameContentScale: 1.0,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: delayedSnap.sourceWidth,
            expectedSourceHeight: delayedSnap.sourceHeight
        )
        let committedOldFrame = engine.commitAppendedFrameGeometry(
            pts: oldSamplePTS,
            framePtsUs: oldSamplePtsUs,
            check: delayedCheckReadingB,
            expectedObservationSeq: delayedSnap.observationSeq
        )
        try expect(!committedOldFrame, "Frame sampled before pending.observedAtContinuousNs must be rejected")

        let afterOldState = engine.currentGeometryStateForSelfTest()
        try expect(afterOldState.epoch == 1, "Epoch must remain 1 after pre-move sampled frame")
        try expect(afterOldState.pending?.observedBounds == posB.bounds, "Pending transition B must stay intact")

        // Events remain blocked with GEOMETRY_PENDING_FRAME
        do {
            _ = try engine.appendEvent(
                actionId: "ev_while_old_rejected",
                phase: .mark,
                expectedGeometryEpoch: 1,
                bbox: RectBox(x: 0.1, y: 0.1, w: 0.1, h: 0.1),
                cursor: nil,
                click: nil,
                semanticLabel: "blocked"
            )
            throw AssertionFailure(message: "Expected GEOMETRY_PENDING_FRAME while awaiting post-move frame")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "GEOMETRY_PENDING_FRAME", "Expected GEOMETRY_PENDING_FRAME, got \(capErr.errorCode)")
        }

        // 4. Fresh frame sampled at t = 140ms (>= 120ms) arrives, checks B, and commits epoch 2
        let freshSamplePTS = CMTime(value: 100_140_000_000, timescale: 1_000_000_000)
        let freshSamplePtsUs = MonotonicClock.framePtsUs(framePTS: freshSamplePTS, firstPTS: firstPTS)
        let freshSnap = engine.beginFrameGeometrySnapshot()
        let freshCheckB = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: freshSnap.initialBounds,
            initialScaleFactor: freshSnap.initialScaleFactor,
            currentBounds: freshSnap.currentBounds,
            currentScaleFactor: freshSnap.currentScaleFactor,
            liveBounds: posB.bounds,
            liveScaleFactor: 2.0,
            frameContentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
            frameContentScale: 1.0,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: freshSnap.sourceWidth,
            expectedSourceHeight: freshSnap.sourceHeight
        )
        let committedFreshFrame = engine.commitAppendedFrameGeometry(
            pts: freshSamplePTS,
            framePtsUs: freshSamplePtsUs,
            check: freshCheckB,
            expectedObservationSeq: freshSnap.observationSeq
        )
        try expect(committedFreshFrame, "Fresh frame sampled after pending observation must commit")

        let confirmedState = engine.currentGeometryStateForSelfTest()
        try expect(confirmedState.epoch == 2, "Epoch must advance to 2 on fresh post-move frame")
        try expect(confirmedState.pending == nil, "Pending transition must clear on fresh post-move frame")
        try expect(confirmedState.epochs.count == 2 && confirmedState.epochs[1].startPtsUs == 140_000, "Epoch 2 startPtsUs must equal 140_000")
    }

    private static func testFrameCallbackFirstMoveRegistersPending() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-framefirst-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let posA = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )
        let posB = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 450, y: 260, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )

        let engine = try ScreenCaptureEngine(windowInfo: posA, outDir: tmpDir, fps: 60, showsCursor: false)
        let firstPTS = CMTime(value: 100_000_000_000, timescale: 1_000_000_000)
        let anchorNs: UInt64 = 500_000_000_000
        engine.seedSessionForSelfTest(
            anchorNs: anchorNs,
            firstPTS: firstPTS,
            sourceWidth: 1600,
            sourceHeight: 1200,
            scaleFactor: 2.0
        )

        // 1. Frame 1 was sampled at t = 100ms while window was still at A; window then moved to B,
        //    and the frame callback itself discovers B BEFORE monitor timer runs (pending == nil!).
        let oldFramePTS = CMTime(value: 100_100_000_000, timescale: 1_000_000_000)
        let oldFramePtsUs = MonotonicClock.framePtsUs(framePTS: oldFramePTS, firstPTS: firstPTS)
        let snap1 = engine.beginFrameGeometrySnapshot()
        let check1 = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: snap1.initialBounds,
            initialScaleFactor: snap1.initialScaleFactor,
            currentBounds: snap1.currentBounds,
            currentScaleFactor: snap1.currentScaleFactor,
            liveBounds: posB.bounds,
            liveScaleFactor: 2.0,
            frameContentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
            frameContentScale: 1.0,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: snap1.sourceWidth,
            expectedSourceHeight: snap1.sourceHeight
        )
        try expect(check1.epochChanged, "Frame 1 callback should observe move to B")

        let observedAtNs = anchorNs + 130_000_000 // callback observed B at anchor + 130ms
        let committed1 = engine.commitAppendedFrameGeometry(
            pts: oldFramePTS,
            framePtsUs: oldFramePtsUs,
            check: check1,
            expectedObservationSeq: snap1.observationSeq,
            observedAtContinuousNs: observedAtNs
        )
        try expect(!committed1, "Frame callback first discovering move must register pending instead of committing old frame")

        let afterFrame1 = engine.currentGeometryStateForSelfTest()
        try expect(afterFrame1.epoch == 1, "Epoch must remain 1 after first-discovery frame")
        try expect(afterFrame1.bounds == posA.bounds, "Committed bounds must remain A")
        try expect(afterFrame1.observationSeq == 1, "observationSeq must advance to 1")
        try expect(afterFrame1.pending?.observedBounds == posB.bounds, "Pending bounds must be B")
        try expect(afterFrame1.pending?.observedAtContinuousNs == observedAtNs, "Pending observation timestamp must equal observedAtNs")
        try expect(afterFrame1.epochs.count == 1, "geometryEpochs must not emit B at old frame PTS")

        // Events remain blocked with GEOMETRY_PENDING_FRAME
        do {
            _ = try engine.appendEvent(
                actionId: "ev_while_frame_first_pending",
                phase: .mark,
                expectedGeometryEpoch: 1,
                bbox: RectBox(x: 0.1, y: 0.1, w: 0.1, h: 0.1),
                cursor: nil,
                click: nil,
                semanticLabel: "blocked"
            )
            throw AssertionFailure(message: "Expected GEOMETRY_PENDING_FRAME while B pending after frame discovery")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "GEOMETRY_PENDING_FRAME", "Expected GEOMETRY_PENDING_FRAME, got \(capErr.errorCode)")
        }

        // 2. A second queued frame sampled at t = 115ms (< 125ms) arrives -> STILL rejected
        let staleFrame2PTS = CMTime(value: 100_115_000_000, timescale: 1_000_000_000)
        let snap2 = engine.beginFrameGeometrySnapshot()
        let check2 = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: snap2.initialBounds,
            initialScaleFactor: snap2.initialScaleFactor,
            currentBounds: snap2.currentBounds,
            currentScaleFactor: snap2.currentScaleFactor,
            liveBounds: posB.bounds,
            liveScaleFactor: 2.0,
            frameContentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
            frameContentScale: 1.0,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: snap2.sourceWidth,
            expectedSourceHeight: snap2.sourceHeight
        )
        let committed2 = engine.commitAppendedFrameGeometry(
            pts: staleFrame2PTS,
            framePtsUs: MonotonicClock.framePtsUs(framePTS: staleFrame2PTS, firstPTS: firstPTS),
            check: check2,
            expectedObservationSeq: snap2.observationSeq,
            observedAtContinuousNs: anchorNs + 130_000_000
        )
        try expect(!committed2, "Pre-observation queued frame at 115ms must still be rejected")

        // 3. Fresh post-observation frame sampled at t = 140ms (>= 125ms) arrives and confirms B
        let freshFrame3PTS = CMTime(value: 100_140_000_000, timescale: 1_000_000_000)
        let snap3 = engine.beginFrameGeometrySnapshot()
        let check3 = ScreenCaptureEngine.evaluateGeometryTransition(
            initialBounds: snap3.initialBounds,
            initialScaleFactor: snap3.initialScaleFactor,
            currentBounds: snap3.currentBounds,
            currentScaleFactor: snap3.currentScaleFactor,
            liveBounds: posB.bounds,
            liveScaleFactor: 2.0,
            frameContentRect: CGRect(x: 0, y: 0, width: 800, height: 600),
            frameContentScale: 1.0,
            pixelWidth: 1600,
            pixelHeight: 1200,
            expectedSourceWidth: snap3.sourceWidth,
            expectedSourceHeight: snap3.sourceHeight
        )
        let committed3 = engine.commitAppendedFrameGeometry(
            pts: freshFrame3PTS,
            framePtsUs: MonotonicClock.framePtsUs(framePTS: freshFrame3PTS, firstPTS: firstPTS),
            check: check3,
            expectedObservationSeq: snap3.observationSeq,
            observedAtContinuousNs: anchorNs + 145_000_000
        )
        try expect(committed3, "Post-observation frame sampled at 140ms must confirm B and commit epoch 2")

        let confirmed = engine.currentGeometryStateForSelfTest()
        try expect(confirmed.epoch == 2 && confirmed.bounds == posB.bounds && confirmed.pending == nil, "Epoch 2 at B must be confirmed")
        try expect(confirmed.epochs.count == 2 && confirmed.epochs[1].startPtsUs == 140_000, "Epoch 2 startPtsUs must equal 140_000")

        let (ep, _) = try engine.appendEvent(
            actionId: "ev_after_frame_first_confirm",
            phase: .mark,
            expectedGeometryEpoch: 2,
            bbox: RectBox(x: 0.2, y: 0.2, w: 0.1, h: 0.1),
            cursor: nil,
            click: nil,
            semanticLabel: "confirmed"
        )
        try expect(ep == 2, "Event after confirmation must record epoch 2")
    }

    private static func testUnresolvedGeometryFatalAndStopFailure() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-fatal-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let initialWin = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )
        let engine = try ScreenCaptureEngine(windowInfo: initialWin, outDir: tmpDir, fps: 60, showsCursor: false)
        let fatalState = CapturedFatalState()
        engine.setOnFatal { code, message in
            fatalState.append(code: code, message: message)
        }
        engine.seedSessionForSelfTest(
            anchorNs: 500_000_000_000,
            firstPTS: CMTime(value: 100_000_000_000, timescale: 1_000_000_000),
            sourceWidth: 1600,
            sourceHeight: 1200,
            scaleFactor: 2.0
        )

        let resizedWin = WindowInfo(
            windowId: 101,
            pid: 500,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 100, y: 100, w: 1040, h: 600),
            isOnScreen: true,
            layer: 0
        )

        do {
            _ = try engine.observeLiveGeometry(resizedWin, notifyOnUnresolved: true)
            throw AssertionFailure(message: "Expected GEOMETRY_MAPPING_UNRESOLVED on resize")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "GEOMETRY_MAPPING_UNRESOLVED", "Expected GEOMETRY_MAPPING_UNRESOLVED, got \(capErr.errorCode)")
        }

        let fatals = fatalState.snapshot()
        try expect(fatals.count == 1 && fatals[0].code == "GEOMETRY_MAPPING_UNRESOLVED", "Fatal callback must fire once with GEOMETRY_MAPPING_UNRESOLVED")

        // stop() must fail explicitly and MUST NOT write a completed manifest.json
        do {
            _ = try await engine.stop()
            throw AssertionFailure(message: "Expected stop() to fail on truncated/unresolved geometry session")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == "GEOMETRY_MAPPING_UNRESOLVED", "Expected stop() error GEOMETRY_MAPPING_UNRESOLVED, got \(capErr.errorCode)")
        }
        let manifestURL = tmpDir.appendingPathComponent("manifest.json")
        try expect(!fm.fileExists(atPath: manifestURL.path), "manifest.json must NOT be written for truncated/unresolved session")
    }

    private final class PostMoveProbeState: @unchecked Sendable {
        private let lock = NSLock()
        private var liveWindow: WindowInfo
        private var moveCallCount: Int = 0
        private var verifyCallCount: Int = 0
        private var dispatchCallCount: Int = 0
        private let occludedAfterMove: Bool
        private let windowAfterMove: WindowInfo?

        init(
            initialWindow: WindowInfo,
            occludedAfterMove: Bool = false,
            windowAfterMove: WindowInfo? = nil
        ) {
            self.liveWindow = initialWindow
            self.occludedAfterMove = occludedAfterMove
            self.windowAfterMove = windowAfterMove
        }

        func currentWindow() -> WindowInfo {
            lock.lock()
            defer { lock.unlock() }
            return liveWindow
        }

        func verifyTarget() -> String? {
            lock.lock()
            defer { lock.unlock() }
            verifyCallCount += 1
            if occludedAfterMove && moveCallCount > 0 {
                return "Target point occluded by overlapping window"
            }
            return nil
        }

        private static func makeAppliedResult(action: String) -> ActionResult {
            ActionResult(
                ok: true,
                action: action,
                hostTimeNs: 500_000_000_000,
                hostTimeNsStr: "500000000000",
                point: Point2D(x: 220, y: 220),
                detail: nil,
                actionEffect: ActionEffect.applied
            )
        }

        func performMove() -> ActionResult {
            lock.lock()
            defer { lock.unlock() }
            moveCallCount += 1
            if let nextWin = windowAfterMove {
                liveWindow = nextWin
            }
            return Self.makeAppliedResult(action: "move")
        }

        func performDispatch(action: String) -> ActionResult {
            lock.lock()
            defer { lock.unlock() }
            dispatchCallCount += 1
            return Self.makeAppliedResult(action: action)
        }

        func counts() -> (verify: Int, move: Int, dispatch: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (verifyCallCount, moveCallCount, dispatchCallCount)
        }
    }

    private static func testPostMoveReverifyBlocksScrollAndClick() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-post-move-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let initialWin = WindowInfo(
            windowId: 202,
            pid: 600,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )
        let movedWin = WindowInfo(
            windowId: 202,
            pid: 600,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 260, y: 180, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )

        func runCase(
            action: String,
            occludedAfterMove: Bool = false,
            windowAfterMove: WindowInfo? = nil
        ) async throws -> (PointerActOutcome, (verify: Int, move: Int, dispatch: Int)) {
            let subDir = tmpDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let engine = try ScreenCaptureEngine(windowInfo: initialWin, outDir: subDir, fps: 60, showsCursor: false)
            engine.seedSessionForSelfTest(
                anchorNs: 500_000_000_000,
                firstPTS: CMTime(value: 100_000_000_000, timescale: 1_000_000_000),
                sourceWidth: 1600,
                sourceHeight: 1200,
                scaleFactor: 2.0
            )
            let initialGeom = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)
            let probe = PostMoveProbeState(
                initialWindow: initialWin,
                occludedAfterMove: occludedAfterMove,
                windowAfterMove: windowAfterMove
            )
            let outcome = await executeVerifiedPointerAction(
                engine: engine,
                boundWindowId: initialWin.windowId,
                boundPid: initialWin.pid,
                initialGeom: initialGeom,
                initialTitle: initialWin.title,
                screenPt: Point2D(x: 220, y: 220),
                normPt: Point2D(x: 0.15, y: 0.2),
                needsMove: true,
                moveDurationMs: 120,
                lookupLiveWindow: { probe.currentWindow() },
                verifyTarget: { _, _, _, _, _ in probe.verifyTarget() },
                moveExecutor: { _, _ in CheckedActionOutcome(result: probe.performMove()) },
                finalDispatcher: { _ in probe.performDispatch(action: action) }
            )
            return (outcome, probe.counts())
        }

        let blockedScenarios: [(label: String, action: String, occluded: Bool, moved: WindowInfo?, expectedCode: String)] = [
            ("scroll moved during travel", "scroll", false, movedWin, "GEOMETRY_PENDING_FRAME"),
            ("scroll occluded during travel", "scroll", true, nil, "TARGET_OCCLUDED"),
            ("click moved during travel", "click", false, movedWin, "GEOMETRY_PENDING_FRAME"),
            ("click occluded during travel", "click", true, nil, "TARGET_OCCLUDED")
        ]

        for scenario in blockedScenarios {
            let (outcome, counts) = try await runCase(
                action: scenario.action,
                occludedAfterMove: scenario.occluded,
                windowAfterMove: scenario.moved
            )
            try expect(!outcome.ok, "\(scenario.label): must be blocked")
            try expect(counts.move == 1, "\(scenario.label): expected cursor move once")
            try expect(counts.verify >= 1, "\(scenario.label): expected verifyTarget hook execution")
            try expect(counts.dispatch == 0, "\(scenario.label): must NOT dispatch final input")
            try expect(outcome.errorCode == scenario.expectedCode, "\(scenario.label): expected \(scenario.expectedCode), got \(outcome.errorCode ?? "nil")")
            try expect(outcome.errorActionEffect == ActionEffect.partial, "\(scenario.label): expected ActionEffect.partial")
            let errLine = JSONOut.encodeLine(RecordErrorPayload(
                code: outcome.errorCode ?? "ERR",
                message: outcome.errorMessage ?? "",
                actionEffect: outcome.errorActionEffect
            ))
            try expect(errLine?.contains("\"actionEffect\":\"partial\"") == true, "\(scenario.label): JSON must encode actionEffect=partial")
        }

        let (okOutcome, okCounts) = try await runCase(action: "scroll")
        try expect(okOutcome.ok, "Control scroll must succeed when geometry and visibility remain stable")
        try expect(okCounts.move == 1 && okCounts.dispatch == 1 && okCounts.verify >= 1, "Control scroll must move, re-verify, and dispatch once")
        try expect(okOutcome.actionResult?.actionEffect == ActionEffect.applied, "Control scroll must report applied effect")
        try expect(okOutcome.errorCode == nil, "Control scroll must not return errorCode")
    }

    private static func testOversizedJsonlLineDiscardsTail() throws {
        func runChunks(_ chunks: [Data]) -> (tooLarge: Int, commands: [RecordCommand], otherErrors: Int, eof: Int) {
            var scanner = StreamingJsonlLineScanner()
            var rawEvents: [StdinLineEvent] = []
            for chunk in chunks {
                rawEvents.append(contentsOf: scanner.pushChunk(chunk))
            }
            rawEvents.append(contentsOf: scanner.finish())

            var tooLarge = 0
            var commands: [RecordCommand] = []
            var otherErrors = 0
            var eof = 0
            for raw in rawEvents {
                switch parseStdinLineEvent(raw) {
                case .error(_, "PAYLOAD_TOO_LARGE", _):
                    tooLarge += 1
                case .error:
                    otherErrors += 1
                case .command(let cmd):
                    commands.append(cmd)
                case .eof:
                    eof += 1
                case .ignoreEmpty:
                    break
                }
            }
            return (tooLarge, commands, otherErrors, eof)
        }

        let maxBytes = 1_048_576
        let actTailWithLF = Data(#"{"op":"act","requestId":"tail-act","action":"click","space":"norm","x":0.5,"y":0.5}"#.utf8) + Data([0x0A])
        let validNextLine = Data(#"{"op":"event","requestId":"next-ok","phase":"mark","semanticLabel":"clean-next"}"#.utf8) + Data([0x0A])

        // 1. Over-1-MiB filler without LF followed by chunked act tail + LF, then independent command
        let res1 = runChunks([
            Data(repeating: 0x20, count: maxBytes + 1),
            actTailWithLF,
            validNextLine
        ])
        try expect(res1.tooLarge == 1, "Expected exactly 1 PAYLOAD_TOO_LARGE for oversized line, got \(res1.tooLarge)")
        try expect(res1.otherErrors == 0, "Expected 0 parse errors after discarding oversized tail, got \(res1.otherErrors)")
        try expect(res1.eof == 1, "Expected 1 EOF event, got \(res1.eof)")
        try expect(res1.commands.count == 1, "Oversized tail act command must NOT be parsed; expected only 1 command, got \(res1.commands.count)")
        try expect(res1.commands[0].op == "event" && res1.commands[0].requestId == "next-ok" && res1.commands[0].semanticLabel == "clean-next", "Independent line after oversized line must decode cleanly")

        // 2. Incremental threshold crossing + multi-chunk tail + next valid command in same chunk after LF
        let res2 = runChunks([
            Data(repeating: 0x20, count: 600_000),
            Data(repeating: 0x20, count: 600_000),
            Data(#"{"op":"act","action":"click""#.utf8),
            Data(#","x":0.5,"y":0.5}"#.utf8) + Data([0x0A]) + Data(#"{"op":"event","requestId":"same-chunk","phase":"mark"}"#.utf8) + Data([0x0A])
        ])
        try expect(res2.tooLarge == 1, "Incremental oversized line must emit PAYLOAD_TOO_LARGE once, got \(res2.tooLarge)")
        try expect(res2.otherErrors == 0, "Multi-chunk tail must be discarded cleanly")
        try expect(res2.commands.count == 1 && res2.commands[0].op == "event" && res2.commands[0].requestId == "same-chunk", "Command immediately after terminating LF in same chunk must succeed")

        // 3. Oversized line terminated at EOF without LF must not execute tail or double-report
        let res3 = runChunks([
            Data(repeating: 0x20, count: maxBytes + 1),
            Data(#"{"op":"act","requestId":"eof-tail","action":"scroll","deltaY":-120}"#.utf8)
        ])
        try expect(res3.tooLarge == 1 && res3.otherErrors == 0 && res3.eof == 1, "Oversized line aborted at EOF must report PAYLOAD_TOO_LARGE once and EOF")
        try expect(res3.commands.isEmpty, "Oversized tail at EOF without LF must never produce a command")

        // 4. Exact 1 MiB limit succeeds; single-chunk > 1 MiB with LF rejects once and preserves next line
        let exactEventPrefix = Data(#"{"op":"event","requestId":"exact-limit","phase":"mark"}"#.utf8)
        let exactLine = Data(repeating: 0x20, count: maxBytes - exactEventPrefix.count) + exactEventPrefix + Data([0x0A])
        let res4 = runChunks([exactLine])
        try expect(res4.tooLarge == 0 && res4.otherErrors == 0 && res4.commands.count == 1 && res4.commands[0].requestId == "exact-limit", "Exact 1 MiB line must be accepted")

        let singleChunkOversizedWithLF = Data(repeating: 0x20, count: maxBytes + 1) + actTailWithLF + validNextLine
        let res5 = runChunks([singleChunkOversizedWithLF])
        try expect(res5.tooLarge == 1 && res5.otherErrors == 0 && res5.commands.count == 1 && res5.commands[0].requestId == "next-ok", "Single-chunk oversized line ending with LF must reject once and preserve next line")
    }

    private final class MockFaultEventLogSink: EventLogSink, @unchecked Sendable {
        private let lock = NSLock()
        private let writeError: Error?
        private let syncError: Error?
        private let closeError: Error?
        private var writeAttempts = 0
        private var syncAttempts = 0
        private var closeAttempts = 0
        private var lines: [Data] = []

        init(writeError: Error? = nil, syncError: Error? = nil, closeError: Error? = nil) {
            self.writeError = writeError
            self.syncError = syncError
            self.closeError = closeError
        }

        func writeLineData(_ data: Data) throws {
            lock.lock()
            defer { lock.unlock() }
            writeAttempts += 1
            if let writeError {
                throw writeError
            }
            lines.append(data)
        }

        func synchronize() throws {
            lock.lock()
            defer { lock.unlock() }
            syncAttempts += 1
            if let syncError {
                throw syncError
            }
        }

        func close() throws {
            lock.lock()
            defer { lock.unlock() }
            closeAttempts += 1
            if let closeError {
                throw closeError
            }
        }

        func snapshot() -> (write: Int, sync: Int, close: Int, lineCount: Int) {
            lock.lock()
            defer { lock.unlock() }
            return (writeAttempts, syncAttempts, closeAttempts, lines.count)
        }
    }

    private final class OrderedEmissionLog: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String] = []

        func record(_ entry: String) {
            lock.lock()
            entries.append(entry)
            lock.unlock()
        }

        func snapshot() -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return entries
        }
    }

    private final class PartialPOSIXWriteController: @unchecked Sendable {
        private let lock = NSLock()
        private var lineStarts = 0
        private var partialChunkEmitted = false

        func attemptWrite(fd: Int32, bytes: ArraySlice<UInt8>) -> (written: Int, errCode: Int32) {
            lock.lock()
            let shouldFailAfterPrefix: Bool
            if !partialChunkEmitted {
                // Allow line 1 fully if it writes in one call; fail line 2 after writing a partial prefix.
                if lineStarts == 0 {
                    lineStarts = 1
                    shouldFailAfterPrefix = false
                } else {
                    partialChunkEmitted = true
                    shouldFailAfterPrefix = true
                }
            } else {
                lock.unlock()
                return (-1, ENOSPC)
            }
            lock.unlock()

            if !shouldFailAfterPrefix {
                let n = bytes.withUnsafeBytes { rawBuf -> Int in
                    guard let base = rawBuf.baseAddress else { return 0 }
                    return Darwin.write(fd, base, rawBuf.count)
                }
                return (n, n < 0 ? errno : 0)
            }

            let prefixLen = min(10, bytes.count)
            let prefix = Array(bytes.prefix(prefixLen))
            let n = prefix.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.write(fd, base, rawBuf.count)
            }
            return (n, n < 0 ? errno : 0)
        }
    }

    private static func makeFaultTestWindow() -> WindowInfo {
        WindowInfo(
            windowId: 303,
            pid: 700,
            appName: "TestApp",
            bundleId: "com.example.TestApp",
            title: "Main",
            bounds: RectBox(x: 100, y: 100, w: 800, h: 600),
            isOnScreen: true,
            layer: 0
        )
    }

    private static func makeSeededFaultEngine(
        tmpDir: URL,
        win: WindowInfo,
        sink: any EventLogSink,
        subName: String
    ) throws -> (ScreenCaptureEngine, URL, CapturedFatalState, OrderedEmissionLog) {
        let subDir = tmpDir.appendingPathComponent(subName, isDirectory: true)
        let engine = try ScreenCaptureEngine(windowInfo: win, outDir: subDir, fps: 60, showsCursor: false, eventSink: sink)
        let fatalState = CapturedFatalState()
        let ordered = OrderedEmissionLog()
        engine.setOnFatal { code, message in
            fatalState.append(code: code, message: message)
            ordered.record("fatal:\(code)")
        }
        engine.seedSessionForSelfTest(
            anchorNs: 500_000_000_000,
            firstPTS: CMTime(value: 100_000_000_000, timescale: 1_000_000_000),
            sourceWidth: 1600,
            sourceHeight: 1200,
            scaleFactor: 2.0
        )
        return (engine, subDir, fatalState, ordered)
    }

    private static func appendTestMaskEvent(_ engine: ScreenCaptureEngine, label: String) throws {
        _ = try engine.appendEvent(
            actionId: label,
            phase: .mark,
            expectedGeometryEpoch: 1,
            bbox: RectBox(x: 0.1, y: 0.1, w: 0.2, h: 0.2),
            cursor: nil,
            click: nil,
            semanticLabel: label
        )
    }

    private static func assertEventFailureLockoutAndStopFails(
        _ engine: ScreenCaptureEngine,
        dir: URL,
        win: WindowInfo,
        expectedCode: String = "EVENT_WRITE_FAILED",
        stopRequestId: String? = "stop-req",
        ordered: OrderedEmissionLog
    ) async throws {
        do {
            _ = try engine.observeLiveGeometry(win, notifyOnUnresolved: false)
            throw AssertionFailure(message: "observeLiveGeometry must reject after \(expectedCode)")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == expectedCode, "Expected \(expectedCode) from observeLiveGeometry, got \(capErr.errorCode)")
        }

        do {
            try appendTestMaskEvent(engine, label: "blocked-followup")
            throw AssertionFailure(message: "appendEvent must reject after \(expectedCode)")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == expectedCode, "Expected \(expectedCode) from followup appendEvent, got \(capErr.errorCode)")
        }

        do {
            _ = try await engine.stop()
            throw AssertionFailure(message: "stop() must fail and throw \(expectedCode)")
        } catch let capErr as CaptureEngineError {
            try expect(capErr.errorCode == expectedCode, "Expected \(expectedCode) from stop(), got \(capErr.errorCode)")
            _ = finalizeRecordStopFailure(
                capErr,
                stopRequestId: stopRequestId,
                engine: engine,
                emitResultError: { reqId, code, _, _ in
                    ordered.record("result:\(reqId ?? "nil"):\(code)")
                },
                emitFatal: { code, _ in
                    ordered.record("fatal:\(code)")
                }
            )
        }
        let manifestURL = dir.appendingPathComponent("manifest.json")
        try expect(!FileManager.default.fileExists(atPath: manifestURL.path), "manifest.json must NOT be created after \(expectedCode)")
    }

    private static func testEventSinkWritePartialAndSyncFailuresAbortManifest() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-event-fail-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }
        let initialWin = makeFaultTestWindow()

        // (a1) Direct write failure WITHOUT requestId still emits fatal immediately and aborts stop()
        do {
            let sink = MockFaultEventLogSink(writeError: CaptureEngineError.eventWriteFailed("No space left on device"))
            let (engine, dir, fatalState, ordered) = try makeSeededFaultEngine(tmpDir: tmpDir, win: initialWin, sink: sink, subName: "a1-write-no-req")
            do {
                try appendTestMaskEvent(engine, label: "privacy-mask")
                throw AssertionFailure(message: "Expected write failure")
            } catch {
                handleEventCommandError(
                    error,
                    requestId: nil,
                    engine: engine,
                    emitResultError: { reqId, code, _, _ in
                        ordered.record("result:\(reqId ?? "nil"):\(code)")
                    }
                )
            }
            let health = engine.currentEventHealthForSelfTest()
            try expect(health.eventSeq == 0, "eventSeq must roll back on failed write, got \(health.eventSeq)")
            try expect(health.logCorruptedReason == nil, "Clean write rejection must not mark log corrupted")
            try expect(fatalState.snapshot().count == 1 && fatalState.snapshot()[0].code == "EVENT_WRITE_FAILED", "Expected immediate fatal even without requestId")
            try await assertEventFailureLockoutAndStopFails(engine, dir: dir, win: initialWin, stopRequestId: "stop-a1", ordered: ordered)
            try expect(ordered.snapshot() == ["fatal:EVENT_WRITE_FAILED", "result:stop-a1:EVENT_WRITE_FAILED"], "Unexpected ordering: \(ordered.snapshot())")
        }

        // (a2) Direct write failure WITH requestId emits result error BEFORE fatal cleanly
        do {
            let sink = MockFaultEventLogSink(writeError: CaptureEngineError.eventWriteFailed("Disk quota exceeded"))
            let (engine, dir, fatalState, ordered) = try makeSeededFaultEngine(tmpDir: tmpDir, win: initialWin, sink: sink, subName: "a2-write-with-req")
            do {
                try appendTestMaskEvent(engine, label: "privacy-mask-req")
                throw AssertionFailure(message: "Expected write failure")
            } catch {
                handleEventCommandError(
                    error,
                    requestId: "ev-req-1",
                    engine: engine,
                    emitResultError: { reqId, code, _, _ in
                        ordered.record("result:\(reqId ?? "nil"):\(code)")
                    }
                )
            }
            try expect(fatalState.snapshot().count == 1, "Expected 1 fatal")
            try await assertEventFailureLockoutAndStopFails(engine, dir: dir, win: initialWin, stopRequestId: "stop-a2", ordered: ordered)
            try expect(
                ordered.snapshot() == ["result:ev-req-1:EVENT_WRITE_FAILED", "fatal:EVENT_WRITE_FAILED", "result:stop-a2:EVENT_WRITE_FAILED"],
                "Unexpected ordering with requestId: \(ordered.snapshot())"
            )
        }

        // (b) Partial/short write on real POSIX FileDescriptorEventLogSink triggers ftruncate rollback with no corrupt trailing line
        do {
            try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            let realEventsURL = tmpDir.appendingPathComponent("real-partial-events.jsonl")
            let fd = Darwin.open(realEventsURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            try expect(fd >= 0, "Expected real events file fd creation")

            let controller = PartialPOSIXWriteController()
            let sink = FileDescriptorEventLogSink(fileDescriptor: fd, customWriteAttempt: { rawFd, bytes in
                controller.attemptWrite(fd: rawFd, bytes: bytes)
            })
            let (engine, subDir, fatalState, ordered) = try makeSeededFaultEngine(tmpDir: tmpDir, win: initialWin, sink: sink, subName: "b-partial-write")

            try appendTestMaskEvent(engine, label: "first-intact")
            let firstData = try Data(contentsOf: realEventsURL)
            try expect(!firstData.isEmpty, "First event must be written to realEventsURL")

            do {
                try appendTestMaskEvent(engine, label: "second-torn-partial")
                throw AssertionFailure(message: "Expected partial write failure")
            } catch {
                handleEventCommandError(error, requestId: nil, engine: engine)
            }

            let afterFailData = try Data(contentsOf: realEventsURL)
            try expect(afterFailData.count == firstData.count && afterFailData == firstData, "ftruncate must roll back partial line completely")
            let lines = String(decoding: afterFailData, as: UTF8.self).split(separator: "\n")
            try expect(lines.count == 1, "events file must contain only 1 intact JSONL line")
            let decodedEv = try JSONDecoder().decode(FocusEvent.self, from: Data(lines[0].utf8))
            try expect(decodedEv.seq == 1 && decodedEv.semanticLabel == "first-intact", "Preserved event line must decode cleanly")
            try expect(engine.currentEventHealthForSelfTest().eventSeq == 1, "eventSeq must remain 1 after failed write 2")
            try expect(engine.currentEventHealthForSelfTest().logCorruptedReason == nil, "Successful rollback must not set logCorruptedReason")
            try expect(fatalState.snapshot().count == 1 && fatalState.snapshot()[0].code == "EVENT_WRITE_FAILED", "Expected fatal after partial write")

            try await assertEventFailureLockoutAndStopFails(engine, dir: subDir, win: initialWin, stopRequestId: "stop-b", ordered: ordered)
        }

        // (c) Successful writes followed by synchronize() or close() failure during stop() must abort manifest and emit fatal
        let closingFaults: [(label: String, sink: MockFaultEventLogSink)] = [
            ("syncError", MockFaultEventLogSink(syncError: CaptureEngineError.eventWriteFailed("fsync I/O error"))),
            ("closeError", MockFaultEventLogSink(closeError: CaptureEngineError.eventWriteFailed("close I/O error")))
        ]
        for fault in closingFaults {
            let (engine, dir, fatalState, ordered) = try makeSeededFaultEngine(tmpDir: tmpDir, win: initialWin, sink: fault.sink, subName: "c-\(fault.label)")
            try appendTestMaskEvent(engine, label: "ok-before-stop")
            try expect(fatalState.snapshot().isEmpty, "\(fault.label): fatal must not fire while writes succeed")
            do {
                _ = try await engine.stop()
                throw AssertionFailure(message: "\(fault.label): stop() must fail when \(fault.label) triggers")
            } catch let capErr as CaptureEngineError {
                try expect(capErr.errorCode == "EVENT_WRITE_FAILED", "\(fault.label): expected EVENT_WRITE_FAILED, got \(capErr.errorCode)")
                _ = finalizeRecordStopFailure(
                    capErr,
                    stopRequestId: "stop-\(fault.label)",
                    engine: engine,
                    emitResultError: { reqId, code, _, _ in
                        ordered.record("result:\(reqId ?? "nil"):\(code)")
                    },
                    emitFatal: { code, _ in
                        ordered.record("fatal:\(code)")
                    }
                )
            }
            let counts = fault.sink.snapshot()
            try expect(counts.sync == 1 && counts.close == 1, "\(fault.label): both sync and close must be attempted once, got \(counts)")
            try expect(
                ordered.snapshot() == ["result:stop-\(fault.label):EVENT_WRITE_FAILED", "fatal:EVENT_WRITE_FAILED"],
                "\(fault.label): unexpected stop failure emission sequence \(ordered.snapshot())"
            )
            let manifestURL = dir.appendingPathComponent("manifest.json")
            try expect(!fm.fileExists(atPath: manifestURL.path), "\(fault.label): manifest.json must NOT exist")
            do {
                _ = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)
                throw AssertionFailure(message: "\(fault.label): observeLiveGeometry must reject after close/sync failure")
            } catch let capErr as CaptureEngineError {
                try expect(capErr.errorCode == "EVENT_WRITE_FAILED", "\(fault.label): expected EVENT_WRITE_FAILED, got \(capErr.errorCode)")
            }
        }
    }

    private static func testEventSinkRollbackFailureMarksCorrupted() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-rollback-corrupt-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        let initialWin = makeFaultTestWindow()

        let rollbackScenarios: [(
            label: String,
            requestId: String?,
            expectedDetailSubstring: String,
            expectPartialBytesRetained: Bool,
            truncateFn: FileDescriptorEventLogSink.TruncateFn,
            seekFn: FileDescriptorEventLogSink.SeekFn
        )] = [
            (
                label: "truncate-failure",
                requestId: "ev-corrupt-trunc",
                expectedDetailSubstring: "ftruncate failed",
                expectPartialBytesRetained: true,
                truncateFn: { _, _ in (-1, EIO) },
                seekFn: { fd, off, whence in
                    let pos = Darwin.lseek(fd, off, whence)
                    return (pos, pos >= 0 ? 0 : errno)
                }
            ),
            (
                label: "seek-failure",
                requestId: nil,
                expectedDetailSubstring: "lseek failed",
                expectPartialBytesRetained: false,
                truncateFn: { fd, len in
                    let rc = Darwin.ftruncate(fd, len)
                    return (rc, rc == 0 ? 0 : errno)
                },
                seekFn: { fd, off, whence in
                    if whence == SEEK_SET {
                        return (-1, EIO)
                    }
                    let pos = Darwin.lseek(fd, off, whence)
                    return (pos, pos >= 0 ? 0 : errno)
                }
            )
        ]

        for scenario in rollbackScenarios {
            let realEventsURL = tmpDir.appendingPathComponent("\(scenario.label).jsonl")
            let fd = Darwin.open(realEventsURL.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            try expect(fd >= 0, "\(scenario.label): expected real events file fd creation")

            let controller = PartialPOSIXWriteController()
            let sink = FileDescriptorEventLogSink(
                fileDescriptor: fd,
                truncateFn: scenario.truncateFn,
                seekFn: scenario.seekFn,
                customWriteAttempt: { rawFd, bytes in
                    controller.attemptWrite(fd: rawFd, bytes: bytes)
                }
            )
            let (engine, subDir, fatalState, ordered) = try makeSeededFaultEngine(
                tmpDir: tmpDir,
                win: initialWin,
                sink: sink,
                subName: "corrupt-\(scenario.label)"
            )

            try appendTestMaskEvent(engine, label: "first-intact")
            let firstData = try Data(contentsOf: realEventsURL)

            do {
                try appendTestMaskEvent(engine, label: "second-partial-unrecovered")
                throw AssertionFailure(message: "\(scenario.label): expected EVENT_LOG_CORRUPTED error")
            } catch let capErr as CaptureEngineError {
                try expect(capErr.errorCode == "EVENT_LOG_CORRUPTED", "\(scenario.label): expected EVENT_LOG_CORRUPTED, got \(capErr.errorCode)")
                let desc = capErr.localizedDescription
                try expect(
                    desc.contains("rollback failed") && desc.contains(scenario.expectedDetailSubstring),
                    "\(scenario.label): expected rollback failure detail '\(scenario.expectedDetailSubstring)' in '\(desc)'"
                )
                handleEventCommandError(
                    capErr,
                    requestId: scenario.requestId,
                    engine: engine,
                    emitResultError: { reqId, code, _, _ in
                        ordered.record("result:\(reqId ?? "nil"):\(code)")
                    }
                )
            }

            let afterFailData = try Data(contentsOf: realEventsURL)
            if scenario.expectPartialBytesRetained {
                try expect(
                    afterFailData.count == firstData.count + 10,
                    "\(scenario.label): expected partial 10 bytes retained on disk when ftruncate failed, got \(afterFailData.count) vs \(firstData.count)"
                )
            }

            let health = engine.currentEventHealthForSelfTest()
            try expect(health.eventSeq == 1, "\(scenario.label): eventSeq must stay 1, got \(health.eventSeq)")
            try expect(health.logCorruptedReason != nil, "\(scenario.label): logCorruptedReason must be recorded persistently")
            try expect(
                fatalState.snapshot().count == 1 && fatalState.snapshot()[0].code == "EVENT_LOG_CORRUPTED",
                "\(scenario.label): expected immediate EVENT_LOG_CORRUPTED fatal"
            )

            try await assertEventFailureLockoutAndStopFails(
                engine,
                dir: subDir,
                win: initialWin,
                expectedCode: "EVENT_LOG_CORRUPTED",
                stopRequestId: "stop-\(scenario.label)",
                ordered: ordered
            )

            let expectedOrdered: [String]
            if let reqId = scenario.requestId {
                expectedOrdered = [
                    "result:\(reqId):EVENT_LOG_CORRUPTED",
                    "fatal:EVENT_LOG_CORRUPTED",
                    "result:stop-\(scenario.label):EVENT_LOG_CORRUPTED"
                ]
            } else {
                expectedOrdered = [
                    "fatal:EVENT_LOG_CORRUPTED",
                    "result:stop-\(scenario.label):EVENT_LOG_CORRUPTED"
                ]
            }
            try expect(ordered.snapshot() == expectedOrdered, "\(scenario.label): unexpected emission order \(ordered.snapshot())")
        }
    }

    private static func testInvalidMaskEventIsRejectedWithoutPersisting() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-mask-invalid-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let initialWin = makeFaultTestWindow()
        let engine = try ScreenCaptureEngine(windowInfo: initialWin, outDir: tmpDir, fps: 60, showsCursor: false)
        let fatalState = CapturedFatalState()
        engine.setOnFatal { code, message in
            fatalState.append(code: code, message: message)
        }
        engine.seedSessionForSelfTest(
            anchorNs: 500_000_000_000,
            firstPTS: CMTime(value: 100_000_000_000, timescale: 1_000_000_000),
            sourceWidth: 1600,
            sourceHeight: 1200,
            scaleFactor: 2.0
        )

        func makeMaskCmd(requestId: String?, actionId: String, bbox: RectBox?) -> RecordCommand {
            RecordCommand(
                requestId: requestId,
                op: "event",
                query: nil,
                maxDepth: nil,
                limit: nil,
                expectedGeometryEpoch: 1,
                action: nil,
                space: nil,
                x: nil,
                y: nil,
                text: nil,
                deltaY: nil,
                durationMs: nil,
                actionId: actionId,
                phase: "mask",
                bbox: bbox,
                cursor: nil,
                click: nil,
                semanticLabel: actionId,
                geometryEpoch: nil
            )
        }

        let counterexampleJSON = #"{"requestId":"m1","op":"event","phase":"mask","bbox":{"x":1,"y":0.4,"w":0.1,"h":0.1}}"#
        let decodedCounterexample = try JSONDecoder().decode(RecordCommand.self, from: Data(counterexampleJSON.utf8))

        let invalidScenarios: [(label: String, cmd: RecordCommand)] = [
            ("missing-bbox-with-req", makeMaskCmd(requestId: "req-missing", actionId: "m-missing", bbox: nil)),
            ("missing-bbox-no-req", makeMaskCmd(requestId: nil, actionId: "m-missing-noreq", bbox: nil)),
            ("zero-width", makeMaskCmd(requestId: "req-zw", actionId: "m-zw", bbox: RectBox(x: 0.2, y: 0.2, w: 0, h: 0.1))),
            ("zero-height", makeMaskCmd(requestId: "req-zh", actionId: "m-zh", bbox: RectBox(x: 0.2, y: 0.2, w: 0.1, h: 0))),
            ("negative-width", makeMaskCmd(requestId: "req-nw", actionId: "m-nw", bbox: RectBox(x: 0.2, y: 0.2, w: -0.1, h: 0.1))),
            ("non-finite", makeMaskCmd(requestId: "req-nan", actionId: "m-nan", bbox: RectBox(x: .nan, y: 0.2, w: 0.1, h: 0.1))),
            ("outside-right-counterexample", decodedCounterexample),
            ("outside-left", makeMaskCmd(requestId: nil, actionId: "m-left", bbox: RectBox(x: -0.2, y: 0.4, w: 0.1, h: 0.1))),
            ("outside-bottom", makeMaskCmd(requestId: "req-bottom", actionId: "m-bottom", bbox: RectBox(x: 0.4, y: 1.0, w: 0.1, h: 0.1))),
            ("outside-top", makeMaskCmd(requestId: "req-top", actionId: "m-top", bbox: RectBox(x: 0.4, y: -0.2, w: 0.1, h: 0.1)))
        ]

        let eventsURL = tmpDir.appendingPathComponent("events.jsonl")
        for scenario in invalidScenarios {
            let emissions = OrderedEmissionLog()
            executeEventCommand(
                scenario.cmd,
                engine: engine,
                lookupLiveWindow: { initialWin },
                emitResultOk: { reqId, _ in
                    emissions.record("ok:\(reqId ?? "nil")")
                },
                emitResultError: { reqId, code, _, effect in
                    emissions.record("err:\(reqId ?? "nil"):\(code):\(effect?.rawValue ?? "nil")")
                }
            )
            let expectedErr = "err:\(scenario.cmd.requestId ?? "nil"):INVALID_ARGUMENT:none"
            try expect(emissions.snapshot() == [expectedErr], "\(scenario.label): expected \(expectedErr), got \(emissions.snapshot())")

            // Direct appendEvent calls must also reject invalid mask without modifying state or disk
            do {
                _ = try engine.appendEvent(
                    actionId: scenario.cmd.actionId,
                    phase: .mask,
                    expectedGeometryEpoch: 1,
                    bbox: scenario.cmd.bbox,
                    cursor: nil,
                    click: nil,
                    semanticLabel: scenario.label
                )
                throw AssertionFailure(message: "\(scenario.label): direct appendEvent must reject invalid mask")
            } catch let capErr as CaptureEngineError {
                try expect(capErr.errorCode == "INVALID_ARGUMENT", "\(scenario.label): expected INVALID_ARGUMENT from appendEvent, got \(capErr.errorCode)")
            }
        }

        let healthBeforeValid = engine.currentEventHealthForSelfTest()
        try expect(healthBeforeValid.eventSeq == 0, "Invalid mask events must not advance eventSeq")
        try expect(healthBeforeValid.writeFailureReason == nil && healthBeforeValid.logCorruptedReason == nil, "Invalid mask rejection must not taint session health")
        try expect(fatalState.snapshot().isEmpty, "Invalid mask rejection must not emit fatal")
        let emptyEventsData = try Data(contentsOf: eventsURL)
        try expect(emptyEventsData.isEmpty, "events.jsonl must contain zero bytes after invalid mask rejections")

        // Valid overlapping + interior masks succeed cleanly
        let validScenarios: [(reqId: String?, actionId: String, bbox: RectBox)] = [
            ("req-partial", "m-partial", RectBox(x: -0.1, y: 0.2, w: 0.3, h: 0.15)),
            ("req-interior", "m-interior", RectBox(x: 0.5, y: 0.5, w: 0.2, h: 0.1))
        ]
        for valid in validScenarios {
            let emissions = OrderedEmissionLog()
            executeEventCommand(
                makeMaskCmd(requestId: valid.reqId, actionId: valid.actionId, bbox: valid.bbox),
                engine: engine,
                lookupLiveWindow: { initialWin },
                emitResultOk: { reqId, _ in
                    emissions.record("ok:\(reqId ?? "nil")")
                },
                emitResultError: { reqId, code, _, _ in
                    emissions.record("err:\(reqId ?? "nil"):\(code)")
                }
            )
            try expect(emissions.snapshot() == ["ok:\(valid.reqId ?? "nil")"], "Valid mask \(valid.actionId) must succeed, got \(emissions.snapshot())")
        }

        try expect(engine.currentEventHealthForSelfTest().eventSeq == 2, "Expected 2 valid mask events persisted")
        let persistedLines = String(decoding: try Data(contentsOf: eventsURL), as: UTF8.self).split(separator: "\n")
        try expect(persistedLines.count == 2, "events.jsonl must persist only the 2 valid mask lines, got \(persistedLines.count)")
    }

    private static func testTypeTextRechecksFocusAndSessionBeforeEachChunk() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-type-chunks-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let initialWin = makeFaultTestWindow()
        let movedWin = WindowInfo(
            windowId: initialWin.windowId,
            pid: initialWin.pid,
            appName: initialWin.appName,
            bundleId: initialWin.bundleId,
            title: initialWin.title,
            bounds: RectBox(x: 240, y: 180, w: initialWin.bounds.w, h: initialWin.bounds.h),
            isOnScreen: true,
            layer: 0
        )
        let resizedWin = WindowInfo(
            windowId: initialWin.windowId,
            pid: initialWin.pid,
            appName: initialWin.appName,
            bundleId: initialWin.bundleId,
            title: initialWin.title,
            bounds: RectBox(x: initialWin.bounds.x, y: initialWin.bounds.y, w: initialWin.bounds.w + 200, h: initialWin.bounds.h),
            isOnScreen: true,
            layer: 0
        )

        let threeChunkText = "0123456789ABCDEF" + "ghijklmnopqrstuv" + "WXYZ0123"

        enum ChunkMutation {
            case none
            case switchFocusAfterFirstChunk
            case focusLostInitially
            case moveWindowAfterFirstChunk
            case resizeWindowAfterFirstChunk
            case commitEpoch2AfterFirstChunk
        }

        func runTypeScenario(_ label: String, mutation: ChunkMutation) throws -> (outcome: PointerActOutcome, postedChunks: Int, verifyCalls: Int) {
            let subDir = tmpDir.appendingPathComponent(label, isDirectory: true)
            let engine = try ScreenCaptureEngine(windowInfo: initialWin, outDir: subDir, fps: 60, showsCursor: false)
            let anchorNs: UInt64 = 500_000_000_000
            let firstPTS = CMTime(value: 100_000_000_000, timescale: 1_000_000_000)
            engine.seedSessionForSelfTest(
                anchorNs: anchorNs,
                firstPTS: firstPTS,
                sourceWidth: 1600,
                sourceHeight: 1200,
                scaleFactor: 2.0
            )
            let initialGeom = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)

            var liveWin = initialWin
            var postedChunks = 0
            var verifyCalls = 0
            var focusLost = (mutation == .focusLostInitially)

            let outcome = executeVerifiedTypeAction(
                engine: engine,
                boundWindowId: initialWin.windowId,
                boundPid: initialWin.pid,
                initialGeom: initialGeom,
                initialTitle: initialWin.title,
                text: threeChunkText,
                lookupLiveWindow: { liveWin },
                verifyKeyboardFocus: { _, _, _, _ in
                    verifyCalls += 1
                    return focusLost ? "Target application is not frontmost for keyboard input" : nil
                },
                afterChunk: { _ in
                    switch mutation {
                    case .none, .focusLostInitially:
                        break
                    case .switchFocusAfterFirstChunk:
                        focusLost = true
                    case .moveWindowAfterFirstChunk:
                        liveWin = movedWin
                    case .resizeWindowAfterFirstChunk:
                        liveWin = resizedWin
                    case .commitEpoch2AfterFirstChunk:
                        liveWin = movedWin
                        let snap = engine.beginFrameGeometrySnapshot()
                        let tMove = anchorNs + 10_000_000
                        _ = try? engine.observeLiveGeometry(movedWin, notifyOnUnresolved: false, observedAtContinuousNs: tMove)
                        let check = FrameGeometryCheckResult(
                            isResolved: true,
                            failureReason: nil,
                            epochChanged: true,
                            newBounds: movedWin.bounds,
                            newScaleFactor: 2.0
                        )
                        let nextPTS = CMTimeAdd(firstPTS, CMTime(value: 30_000_000, timescale: 1_000_000_000))
                        _ = engine.commitAppendedFrameGeometry(
                            pts: nextPTS,
                            framePtsUs: 30_000,
                            check: check,
                            expectedObservationSeq: snap.observationSeq &+ 1,
                            observedAtContinuousNs: tMove + 20_000_000
                        )
                    }
                },
                chunkPoster: { _, _ in
                    postedChunks += 1
                    return true
                }
            )
            return (outcome, postedChunks, verifyCalls)
        }

        let blockedCases: [(
            label: String,
            mutation: ChunkMutation,
            expectedChunks: Int,
            expectedCode: String,
            expectedEffect: ActionEffect,
            expectedFatal: Bool
        )] = [
            ("focus-lost-after-chunk-0", .switchFocusAfterFirstChunk, 1, "WINDOW_NOT_FOCUSED", ActionEffect.partial, false),
            ("pending-geometry-after-chunk-0", .moveWindowAfterFirstChunk, 1, "GEOMETRY_PENDING_FRAME", ActionEffect.partial, false),
            ("unresolved-resize-after-chunk-0", .resizeWindowAfterFirstChunk, 1, "GEOMETRY_MAPPING_UNRESOLVED", ActionEffect.partial, true),
            ("stale-epoch-after-chunk-0", .commitEpoch2AfterFirstChunk, 1, "STALE_GEOMETRY", ActionEffect.partial, false),
            ("focus-lost-before-chunk-0", .focusLostInitially, 0, "WINDOW_NOT_FOCUSED", ActionEffect.none, false)
        ]

        for scenario in blockedCases {
            let run = try runTypeScenario(scenario.label, mutation: scenario.mutation)
            try expect(!run.outcome.ok, "\(scenario.label): expected failure")
            try expect(run.postedChunks == scenario.expectedChunks, "\(scenario.label): expected \(scenario.expectedChunks) posted chunks, got \(run.postedChunks)")
            try expect(run.outcome.errorCode == scenario.expectedCode, "\(scenario.label): expected \(scenario.expectedCode), got \(run.outcome.errorCode ?? "nil")")
            try expect(run.outcome.errorActionEffect == scenario.expectedEffect, "\(scenario.label): expected \(scenario.expectedEffect.rawValue)")
            try expect(run.outcome.shouldTriggerFatalIfUnresolved == scenario.expectedFatal, "\(scenario.label): expected fatal=\(scenario.expectedFatal)")

            let errJSON = JSONOut.encodeLine(RecordErrorPayload(
                code: run.outcome.errorCode ?? "ERR",
                message: run.outcome.errorMessage ?? "",
                actionEffect: run.outcome.errorActionEffect
            ))
            let expectedToken = "\"actionEffect\":\"\(scenario.expectedEffect.rawValue)\""
            try expect(errJSON?.contains(expectedToken) == true, "\(scenario.label): JSON must encode \(expectedToken), got \(errJSON ?? "nil")")
        }

        let control = try runTypeScenario("control-all-3-chunks", mutation: .none)
        try expect(control.outcome.ok, "Control 3-chunk type must succeed")
        try expect(control.postedChunks == 3 && control.verifyCalls == 3, "Control must verify and post all 3 chunks, got posted=\(control.postedChunks) verify=\(control.verifyCalls)")
        try expect(control.outcome.actionResult?.actionEffect == ActionEffect.applied, "Control type must report applied effect")
    }

    private static func testAsyncFatalDefersExitUntilInFlightActEmitsPartialResult() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-async-fatal-act-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let initialWin = makeFaultTestWindow()
        let resizedWin = WindowInfo(
            windowId: initialWin.windowId,
            pid: initialWin.pid,
            appName: initialWin.appName,
            bundleId: initialWin.bundleId,
            title: initialWin.title,
            bounds: RectBox(x: initialWin.bounds.x, y: initialWin.bounds.y, w: initialWin.bounds.w + 240, h: initialWin.bounds.h),
            isOnScreen: true,
            layer: 0
        )
        let threeChunkText = "0123456789ABCDEF" + "ghijklmnopqrstuv" + "WXYZ0123"

        func makeEngine(subName: String) throws -> (ScreenCaptureEngine, URL, OrderedEmissionLog) {
            let subDir = tmpDir.appendingPathComponent(subName, isDirectory: true)
            let engine = try ScreenCaptureEngine(windowInfo: initialWin, outDir: subDir, fps: 60, showsCursor: false)
            let emittedEvents = OrderedEmissionLog()
            engine.setOnFatal { code, _ in
                emittedEvents.record("fatal:\(code)")
            }
            engine.seedSessionForSelfTest(
                anchorNs: 500_000_000_000,
                firstPTS: CMTime(value: 100_000_000_000, timescale: 1_000_000_000),
                sourceWidth: 1600,
                sourceHeight: 1200,
                scaleFactor: 2.0
            )
            return (engine, subDir, emittedEvents)
        }

        // (a) 3-chunk typeText: concurrent monitor resize triggers notifyOnUnresolved after chunk 1;
        // fatal must stay deferred until result(..., partial) is emitted, then endActiveAction flushes fatal.
        do {
            let (engine, dir, emittedEvents) = try makeEngine(subName: "a-type-partial-deferred")
            let initialGeom = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)

            try engine.beginActiveAction()
            let enteredCoord = engine.currentActionCoordinationForSelfTest()
            try expect(enteredCoord.activeActionDepth == 1 && !enteredCoord.fatalEmitted, "Active action depth must be 1 upon entry")

            var postedChunks = 0
            var sawEmptyAfterMonitorFatal = false
            var sawDeferredDuringAct = false

            let outcome = executeVerifiedTypeAction(
                engine: engine,
                boundWindowId: initialWin.windowId,
                boundPid: initialWin.pid,
                initialGeom: initialGeom,
                initialTitle: initialWin.title,
                text: threeChunkText,
                lookupLiveWindow: { initialWin },
                verifyKeyboardFocus: { _, _, _, _ in nil },
                afterChunk: { chunkIdx in
                    if chunkIdx == 0 {
                        let sem = DispatchSemaphore(value: 0)
                        DispatchQueue.global(qos: .userInitiated).async {
                            _ = try? engine.observeLiveGeometry(resizedWin, notifyOnUnresolved: true)
                            sem.signal()
                        }
                        sem.wait()
                        sawEmptyAfterMonitorFatal = emittedEvents.snapshot().isEmpty
                        let coord = engine.currentActionCoordinationForSelfTest()
                        sawDeferredDuringAct = (coord.activeActionDepth == 1 && coord.deferredFatalCode == "GEOMETRY_MAPPING_UNRESOLVED" && !coord.fatalEmitted)
                    }
                },
                chunkPoster: { _, _ in
                    postedChunks += 1
                    return true
                }
            )

            try expect(sawEmptyAfterMonitorFatal, "onFatal must NOT fire while in-flight act is active")
            try expect(sawDeferredDuringAct, "Deferred fatal must be queued without setting fatalEmitted during active act")
            try expect(postedChunks == 1, "Chunk 2 and chunk 3 must NOT be delivered after async fatal; got \(postedChunks)")
            try expect(!outcome.ok, "typeText outcome must fail after async fatal")
            try expect(outcome.errorCode == "GEOMETRY_MAPPING_UNRESOLVED", "Expected GEOMETRY_MAPPING_UNRESOLVED, got \(outcome.errorCode ?? "nil")")
            try expect(outcome.errorActionEffect == ActionEffect.partial, "Expected ActionEffect.partial after chunk 1")

            emitPointerActOutcome(
                outcome,
                requestId: "type-async-fatal",
                engine: engine,
                fallbackErrorMessage: "type failed",
                emitResultOk: { _, _ in
                    emittedEvents.record("result:ok")
                },
                emitResultError: { _, code, _, effect in
                    emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                }
            )
            try expect(
                emittedEvents.snapshot() == ["result:GEOMETRY_MAPPING_UNRESOLVED:partial"],
                "triggerFatalIfNeeded inside emitPointerActOutcome must keep fatal deferred until endActiveAction, got \(emittedEvents.snapshot())"
            )

            engine.endActiveAction()
            try expect(
                emittedEvents.snapshot() == ["result:GEOMETRY_MAPPING_UNRESOLVED:partial", "fatal:GEOMETRY_MAPPING_UNRESOLVED"],
                "Expected exact [result:partial, fatal] sequence, got \(emittedEvents.snapshot())"
            )

            let finalCoord = engine.currentActionCoordinationForSelfTest()
            try expect(finalCoord.activeActionDepth == 0 && finalCoord.deferredFatalCode == nil && finalCoord.fatalEmitted, "endActiveAction must flush deferred fatal and mark fatalEmitted")

            do {
                try engine.beginActiveAction()
                throw AssertionFailure(message: "Followup beginActiveAction must fail after fatal")
            } catch let capErr as CaptureEngineError {
                try expect(capErr.errorCode == "GEOMETRY_MAPPING_UNRESOLVED" || capErr.errorCode == "INVALID_STATE", "Expected fatal/invalid state error, got \(capErr.errorCode)")
            }

            do {
                _ = try await engine.stop()
                throw AssertionFailure(message: "stop() must fail after async fatal")
            } catch let capErr as CaptureEngineError {
                try expect(capErr.errorCode == "GEOMETRY_MAPPING_UNRESOLVED", "Expected stop() GEOMETRY_MAPPING_UNRESOLVED, got \(capErr.errorCode)")
            }
            try expect(!fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path), "manifest.json must NOT exist after async fatal")
        }

        // (b) runWithActiveAction + pointer click: async fatal fires concurrently right after moveCursor;
        // click dispatch must abort and emit exact [result:GEOMETRY_MAPPING_UNRESOLVED:partial, fatal:GEOMETRY_MAPPING_UNRESOLVED].
        do {
            let (engine, dir, emittedEvents) = try makeEngine(subName: "b-click-run-with-active-action")
            let initialGeom = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)
            let probe = PostMoveProbeState(initialWindow: initialWin)

            await runWithActiveAction(
                engine: engine,
                requestId: "click-async-fatal",
                emitResultError: { _, code, _, effect in
                    emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                }
            ) {
                let outcome = await executeVerifiedPointerAction(
                    engine: engine,
                    boundWindowId: initialWin.windowId,
                    boundPid: initialWin.pid,
                    initialGeom: initialGeom,
                    initialTitle: initialWin.title,
                    screenPt: Point2D(x: 220, y: 220),
                    normPt: Point2D(x: 0.15, y: 0.2),
                    needsMove: true,
                    moveDurationMs: 60,
                    lookupLiveWindow: { probe.currentWindow() },
                    verifyTarget: { _, _, _, _, _ in probe.verifyTarget() },
                    moveExecutor: { _, _ in
                        let res = probe.performMove()
                        await Task.detached(priority: .userInitiated) {
                            _ = try? engine.observeLiveGeometry(resizedWin, notifyOnUnresolved: true)
                        }.value
                        return CheckedActionOutcome(result: res)
                    },
                    finalDispatcher: { _ in probe.performDispatch(action: "click") }
                )
                emitPointerActOutcome(
                    outcome,
                    requestId: "click-async-fatal",
                    engine: engine,
                    fallbackErrorMessage: "click failed",
                    emitResultOk: { _, _ in emittedEvents.record("result:ok") },
                    emitResultError: { _, code, _, effect in
                        emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                    }
                )
            }

            try expect(probe.counts().dispatch == 0, "Final click must NOT dispatch after async fatal")
            try expect(
                emittedEvents.snapshot() == ["result:GEOMETRY_MAPPING_UNRESOLVED:partial", "fatal:GEOMETRY_MAPPING_UNRESOLVED"],
                "Expected [result:partial, fatal] for pointer act, got \(emittedEvents.snapshot())"
            )
            try expect(!fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path), "manifest.json must NOT exist")
        }

        // (c) runWithActiveAction + typeText when async fatal arrives before chunk 0:
        // zero chunks sent, actionEffect=none emitted before fatal.
        do {
            let (engine, _, emittedEvents) = try makeEngine(subName: "c-type-before-chunk-0")
            let initialGeom = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)
            var postedChunks = 0

            await runWithActiveAction(
                engine: engine,
                requestId: "type-before-0",
                emitResultError: { _, code, _, effect in
                    emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                }
            ) {
                let outcome = executeVerifiedTypeAction(
                    engine: engine,
                    boundWindowId: initialWin.windowId,
                    boundPid: initialWin.pid,
                    initialGeom: initialGeom,
                    initialTitle: initialWin.title,
                    text: threeChunkText,
                    lookupLiveWindow: {
                        _ = try? engine.observeLiveGeometry(resizedWin, notifyOnUnresolved: true)
                        return resizedWin
                    },
                    verifyKeyboardFocus: { _, _, _, _ in nil },
                    chunkPoster: { _, _ in
                        postedChunks += 1
                        return true
                    }
                )
                emitPointerActOutcome(
                    outcome,
                    requestId: "type-before-0",
                    engine: engine,
                    fallbackErrorMessage: "type failed",
                    emitResultOk: { _, _ in emittedEvents.record("result:ok") },
                    emitResultError: { _, code, _, effect in
                        emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                    }
                )
            }

            try expect(postedChunks == 0, "Zero chunks must be posted when async fatal occurs before chunk 0")
            try expect(
                emittedEvents.snapshot() == ["result:GEOMETRY_MAPPING_UNRESOLVED:none", "fatal:GEOMETRY_MAPPING_UNRESOLVED"],
                "Expected [result:none, fatal] when aborted before chunk 0, got \(emittedEvents.snapshot())"
            )
        }
    }

    private static func testAtomicStepGateBlocksDispatchWhenFatalArrivesBeforeDispatch() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-atomic-gate-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let initialWin = makeFaultTestWindow()
        let resizedWin = WindowInfo(
            windowId: initialWin.windowId,
            pid: initialWin.pid,
            appName: initialWin.appName,
            bundleId: initialWin.bundleId,
            title: initialWin.title,
            bounds: RectBox(x: initialWin.bounds.x, y: initialWin.bounds.y, w: initialWin.bounds.w + 260, h: initialWin.bounds.h),
            isOnScreen: true,
            layer: 0
        )

        final class AtomicStepProbe: @unchecked Sendable {
            private let lock = NSLock()
            private var postedMoveSteps = 0

            func recordMoveStep() -> Bool {
                lock.lock()
                postedMoveSteps += 1
                lock.unlock()
                return true
            }

            func moveStepsCount() -> Int {
                lock.lock()
                defer { lock.unlock() }
                return postedMoveSteps
            }
        }

        func makeEngine(subName: String) throws -> (ScreenCaptureEngine, URL, OrderedEmissionLog) {
            let subDir = tmpDir.appendingPathComponent(subName, isDirectory: true)
            let engine = try ScreenCaptureEngine(windowInfo: initialWin, outDir: subDir, fps: 60, showsCursor: false)
            let emittedEvents = OrderedEmissionLog()
            engine.setOnFatal { code, _ in
                emittedEvents.record("fatal:\(code)")
            }
            engine.seedSessionForSelfTest(
                anchorNs: 500_000_000_000,
                firstPTS: CMTime(value: 100_000_000_000, timescale: 1_000_000_000),
                sourceWidth: 1600,
                sourceHeight: 1200,
                scaleFactor: 2.0
            )
            return (engine, subDir, emittedEvents)
        }

        @Sendable func triggerConcurrentResizeFatal(on engine: ScreenCaptureEngine) {
            let sem = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                _ = try? engine.observeLiveGeometry(resizedWin, notifyOnUnresolved: true)
                sem.signal()
            }
            sem.wait()
        }

        // 1. Pointer click & scroll (needsMove = true): move completes and outer post-move verifyTarget passes;
        // fatal arrives concurrently right before performProtectedActionStep -> dispatch count MUST be 0, partial effect emitted before fatal.
        for actionName in ["click", "scroll"] {
            let (engine, dir, emittedEvents) = try makeEngine(subName: "pointer-\(actionName)-after-verify")
            let initialGeom = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)
            let probe = PostMoveProbeState(initialWindow: initialWin)
            let testQueue = DispatchQueue(label: "agent.screen.studio.selftest.atomic.\(actionName)")

            await runWithActiveAction(
                engine: engine,
                requestId: "req-\(actionName)",
                emitResultError: { _, code, _, effect in
                    emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                }
            ) {
                let outcome = await executeVerifiedPointerAction(
                    engine: engine,
                    boundWindowId: initialWin.windowId,
                    boundPid: initialWin.pid,
                    initialGeom: initialGeom,
                    initialTitle: initialWin.title,
                    screenPt: Point2D(x: 240, y: 240),
                    normPt: Point2D(x: 0.175, y: 0.233),
                    needsMove: true,
                    moveDurationMs: 80,
                    dispatchQueue: testQueue,
                    lookupLiveWindow: { probe.currentWindow() },
                    verifyTarget: { _, _, _, _, _ in probe.verifyTarget() },
                    moveExecutor: { _, _ in CheckedActionOutcome(result: probe.performMove()) },
                    beforeProtectedDispatch: {
                        // Simulate monitor fatal arriving AFTER outer verifyTarget passed and BEFORE atomic dispatch step
                        triggerConcurrentResizeFatal(on: engine)
                    },
                    finalDispatcher: { _ in probe.performDispatch(action: actionName) }
                )
                emitPointerActOutcome(
                    outcome,
                    requestId: "req-\(actionName)",
                    engine: engine,
                    fallbackErrorMessage: "\(actionName) failed",
                    emitResultOk: { _, _ in emittedEvents.record("result:ok") },
                    emitResultError: { _, code, _, effect in
                        emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                    }
                )
            }

            try expect(probe.counts().move == 1, "\(actionName): expected move once")
            try expect(probe.counts().dispatch == 0, "\(actionName): finalDispatcher MUST have 0 invocations when fatal precedes atomic step gate, got \(probe.counts().dispatch)")
            try expect(
                emittedEvents.snapshot() == ["result:GEOMETRY_MAPPING_UNRESOLVED:partial", "fatal:GEOMETRY_MAPPING_UNRESOLVED"],
                "\(actionName): expected [result:partial, fatal], got \(emittedEvents.snapshot())"
            )
            do {
                _ = try await engine.stop()
                throw AssertionFailure(message: "\(actionName): stop() must fail after fatal")
            } catch let capErr as CaptureEngineError {
                try expect(capErr.errorCode == "GEOMETRY_MAPPING_UNRESOLVED", "\(actionName): expected stop error GEOMETRY_MAPPING_UNRESOLVED, got \(capErr.errorCode)")
            }
            try expect(!fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path), "\(actionName): manifest.json must NOT exist")
        }

        // 2. Pointer scroll without move (needsMove = false): fatal arrives after verifyTarget -> 0 wheel dispatch & actionEffect = none
        do {
            let (engine, _, emittedEvents) = try makeEngine(subName: "scroll-no-move-after-verify")
            let initialGeom = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)
            let probe = PostMoveProbeState(initialWindow: initialWin)
            let testQueue = DispatchQueue(label: "agent.screen.studio.selftest.atomic.scrollNoMove")

            await runWithActiveAction(
                engine: engine,
                requestId: "req-scroll-no-move",
                emitResultError: { _, code, _, effect in
                    emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                }
            ) {
                let outcome = await executeVerifiedPointerAction(
                    engine: engine,
                    boundWindowId: initialWin.windowId,
                    boundPid: initialWin.pid,
                    initialGeom: initialGeom,
                    initialTitle: initialWin.title,
                    screenPt: Point2D(x: 240, y: 240),
                    normPt: nil,
                    needsMove: false,
                    moveDurationMs: 0,
                    dispatchQueue: testQueue,
                    lookupLiveWindow: { probe.currentWindow() },
                    verifyTarget: { _, _, _, _, _ in probe.verifyTarget() },
                    moveExecutor: { _, _ in CheckedActionOutcome(result: probe.performMove()) },
                    beforeProtectedDispatch: {
                        triggerConcurrentResizeFatal(on: engine)
                    },
                    finalDispatcher: { _ in probe.performDispatch(action: "scroll") }
                )
                emitPointerActOutcome(
                    outcome,
                    requestId: "req-scroll-no-move",
                    engine: engine,
                    fallbackErrorMessage: "scroll failed",
                    emitResultOk: { _, _ in emittedEvents.record("result:ok") },
                    emitResultError: { _, code, _, effect in
                        emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                    }
                )
            }

            try expect(probe.counts().move == 0 && probe.counts().dispatch == 0, "Scroll without move must not move or dispatch after atomic gate failure")
            try expect(
                emittedEvents.snapshot() == ["result:GEOMETRY_MAPPING_UNRESOLVED:none", "fatal:GEOMETRY_MAPPING_UNRESOLVED"],
                "Expected [result:none, fatal] for scroll without move, got \(emittedEvents.snapshot())"
            )
        }

        // 3. Move action step gate: (a) interrupted mid-travel after 2 steps -> partial; (b) interrupted before step 0 -> none
        for abortBeforeStep in [2, 0] {
            let (engine, dir, emittedEvents) = try makeEngine(subName: "move-abort-step-\(abortBeforeStep)")
            let initialGeom = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)
            let moveProbe = AtomicStepProbe()
            let moveQueue = DispatchQueue(label: "agent.screen.studio.selftest.atomic.move.\(abortBeforeStep)")

            await runWithActiveAction(
                engine: engine,
                requestId: "req-move-\(abortBeforeStep)",
                emitResultError: { _, code, _, effect in
                    emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                }
            ) {
                let outcome = await executeVerifiedMoveAction(
                    engine: engine,
                    boundWindowId: initialWin.windowId,
                    boundPid: initialWin.pid,
                    initialGeom: initialGeom,
                    initialTitle: initialWin.title,
                    screenPt: Point2D(x: 400, y: 360),
                    normPt: Point2D(x: 0.375, y: 0.433),
                    durationMs: 160,
                    verifyTarget: { _, _, _, _, _ in nil },
                    moveExecutor: { pt, ms in
                        await performActOnQueue(queue: moveQueue) {
                            InputDriver.moveCursorChecked(
                                to: pt,
                                durationMs: ms,
                                startPoint: Point2D(x: 200, y: 200),
                                stepGate: { stepIdx, _, postStep in
                                    if stepIdx == abortBeforeStep {
                                        triggerConcurrentResizeFatal(on: engine)
                                    }
                                    return engine.performProtectedActionStep(expectedEpoch: initialGeom.epoch, postStep)
                                },
                                stepPoster: { _ in moveProbe.recordMoveStep() }
                            )
                        }
                    }
                )
                emitPointerActOutcome(
                    outcome,
                    requestId: "req-move-\(abortBeforeStep)",
                    engine: engine,
                    fallbackErrorMessage: "move failed",
                    emitResultOk: { _, _ in emittedEvents.record("result:ok") },
                    emitResultError: { _, code, _, effect in
                        emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                    }
                )
            }

            let expectedEffect = abortBeforeStep > 0 ? "partial" : "none"
            try expect(moveProbe.moveStepsCount() == abortBeforeStep, "Move must stop after \(abortBeforeStep) step(s), got \(moveProbe.moveStepsCount())")
            try expect(
                emittedEvents.snapshot() == ["result:GEOMETRY_MAPPING_UNRESOLVED:\(expectedEffect)", "fatal:GEOMETRY_MAPPING_UNRESOLVED"],
                "Move abort at step \(abortBeforeStep): expected [result:\(expectedEffect), fatal], got \(emittedEvents.snapshot())"
            )
            try expect(!fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path), "Move failure must not create manifest.json")
        }

        // 4. Type action atomic step gate: fatal arrives AFTER chunk 1's beforeChunk checks pass, right before performProtectedActionStep
        do {
            let (engine, _, emittedEvents) = try makeEngine(subName: "type-after-beforeChunk-before-stepGate")
            let initialGeom = try engine.observeLiveGeometry(initialWin, notifyOnUnresolved: false)
            let threeChunkText = "0123456789ABCDEF" + "ghijklmnopqrstuv" + "WXYZ0123"
            var postedChunks = 0

            await runWithActiveAction(
                engine: engine,
                requestId: "req-type-step-gate",
                emitResultError: { _, code, _, effect in
                    emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                }
            ) {
                let outcome = executeVerifiedTypeAction(
                    engine: engine,
                    boundWindowId: initialWin.windowId,
                    boundPid: initialWin.pid,
                    initialGeom: initialGeom,
                    initialTitle: initialWin.title,
                    text: threeChunkText,
                    lookupLiveWindow: { initialWin },
                    verifyKeyboardFocus: { _, _, _, _ in nil },
                    beforeProtectedChunkPost: { chunkIdx in
                        if chunkIdx == 1 {
                            triggerConcurrentResizeFatal(on: engine)
                        }
                    },
                    chunkPoster: { _, _ in
                        postedChunks += 1
                        return true
                    }
                )
                emitPointerActOutcome(
                    outcome,
                    requestId: "req-type-step-gate",
                    engine: engine,
                    fallbackErrorMessage: "type failed",
                    emitResultOk: { _, _ in emittedEvents.record("result:ok") },
                    emitResultError: { _, code, _, effect in
                        emittedEvents.record("result:\(code):\(effect?.rawValue ?? "nil")")
                    }
                )
            }

            try expect(postedChunks == 1, "Atomic type stepGate must block chunk 1 when fatal arrives after beforeChunk; got posted=\(postedChunks)")
            try expect(
                emittedEvents.snapshot() == ["result:GEOMETRY_MAPPING_UNRESOLVED:partial", "fatal:GEOMETRY_MAPPING_UNRESOLVED"],
                "Expected [result:partial, fatal] from type atomic stepGate, got \(emittedEvents.snapshot())"
            )
        }

        // 5. stopCapture() error guard: even with seeded frames and no fatal, stopCapture() failure aborts stop() without writing manifest.json
        do {
            let (engine, dir, _) = try makeEngine(subName: "stop-capture-error-aborts-manifest")
            engine.setStreamStopOverrideForSelfTest {
                throw CaptureEngineError.captureFailed("underlying SCStream stop failure")
            }
            do {
                _ = try await engine.stop()
                throw AssertionFailure(message: "stop() must fail when SCStream stopCapture() throws")
            } catch let capErr as CaptureEngineError {
                try expect(capErr.errorCode == "CAPTURE_FAILED", "Expected CAPTURE_FAILED on stopCapture error, got \(capErr.errorCode)")
                try expect(
                    capErr.localizedDescription.contains("SCStream stopCapture failed:"),
                    "Expected conservative stopCapture failure detail, got \(capErr.localizedDescription)"
                )
            }
            try expect(!fm.fileExists(atPath: dir.appendingPathComponent("manifest.json").path), "manifest.json must NOT be written when stopCapture() throws")
        }
    }

    private static func testDisplayCoordNormalizationAndNegativeClipping() throws {
        // Secondary display at negative Quartz coordinates: (-1920, 27, 1920, 1080)
        let secondaryDisplayBounds = RectBox(x: -1920, y: 27, w: 1920, h: 1080)

        // 1. Window partially overlapping left edge of secondary display must clip to [0, 1] x [0, 1]
        let spanningWindow = DisplayWindowCandidate(
            windowId: 501,
            pid: 700,
            appName: "Xcode",
            bundleId: "com.apple.dt.Xcode",
            bounds: RectBox(x: -2320, y: 27, w: 800, h: 540),
            isOnScreen: true,
            layer: 0,
            alpha: 1.0
        )
        // Window completely on main display (x >= 0) must be skipped for secondary display
        let otherDisplayWindow = DisplayWindowCandidate(
            windowId: 500,
            pid: 600,
            appName: "Finder",
            bundleId: "com.apple.finder",
            bounds: RectBox(x: 100, y: 100, w: 900, h: 700),
            isOnScreen: true,
            layer: 0,
            alpha: 1.0
        )

        let selected = WindowInspector.selectFrontmostWindow(
            candidates: [otherDisplayWindow, spanningWindow],
            displayBounds: secondaryDisplayBounds,
            excludedBundleIds: ["com.agentscreenstudio.app"]
        )
        guard case .selected(let target) = selected else {
            throw AssertionFailure(message: "Expected spanningWindow on negative secondary display to be selected, got \(selected)")
        }
        try expect(target.windowId == 501 && target.pid == 700, "Selected wrong window")
        try expect(abs(target.normalizedBounds.x - 0.0) < 0.0001, "Expected clipped norm x == 0.0")
        try expect(abs(target.normalizedBounds.y - 0.0) < 0.0001, "Expected clipped norm y == 0.0")
        try expect(abs(target.normalizedBounds.w - (400.0 / 1920.0)) < 0.0001, "Expected clipped width 400/1920")
        try expect(abs(target.normalizedBounds.h - 0.5) < 0.0001, "Expected clipped height 0.5")

        // 2. Excluded app window on top of target display must return .excludedAppOnTop and block fall-through
        let excludedSelfWin = DisplayWindowCandidate(
            windowId: 502,
            pid: 701,
            appName: "Agent Screen Studio",
            bundleId: "com.agentscreenstudio.app",
            bounds: RectBox(x: -1700, y: 127, w: 600, h: 400),
            isOnScreen: true,
            layer: 0,
            alpha: 1.0
        )
        let excludedSelection = WindowInspector.selectFrontmostWindow(
            candidates: [excludedSelfWin, spanningWindow],
            displayBounds: secondaryDisplayBounds,
            excludedBundleIds: ["com.agentscreenstudio.app"]
        )
        try expect(
            excludedSelection == .excludedAppOnTop(bundleId: "com.agentscreenstudio.app"),
            "Expected .excludedAppOnTop when excluded app sits topmost on target display"
        )

        // 3. Tiny / transparent / non-zero-layer windows are ignored
        let invisibleOverlay = DisplayWindowCandidate(
            windowId: 503,
            pid: 702,
            appName: "Overlay",
            bundleId: "com.example.Overlay",
            bounds: RectBox(x: -1900, y: 50, w: 400, h: 400),
            isOnScreen: true,
            layer: 0,
            alpha: 0.0
        )
        let smallHelper = DisplayWindowCandidate(
            windowId: 504,
            pid: 703,
            appName: "Tooltip",
            bundleId: "com.example.Tooltip",
            bounds: RectBox(x: -1900, y: 50, w: 30, h: 30),
            isOnScreen: true,
            layer: 0,
            alpha: 1.0
        )
        let filteredSelection = WindowInspector.selectFrontmostWindow(
            candidates: [invisibleOverlay, smallHelper, spanningWindow],
            displayBounds: secondaryDisplayBounds,
            excludedBundleIds: []
        )
        guard case .selected(let targetAfterFilter) = filteredSelection else {
            throw AssertionFailure(message: "Expected valid window after ignoring invisible/tiny overlays")
        }
        try expect(targetAfterFilter.windowId == 501, "Expected window 501 after filtering overlays")
    }

    private static func testDisplayMaxPixelWidthScaling() throws {
        // 5K Retina (2560x1440 @ 2.0x = 5120x2880) capped at 3840 -> 3840x2160, effective scale 1.5
        let fiveK = ScreenCaptureEngine.computeDisplayCaptureDimensions(
            boundsWidth: 2560,
            boundsHeight: 1440,
            nativeScaleFactor: 2.0,
            maxPixelWidth: 3840
        )
        try expect(fiveK.pixelWidth == 3840 && fiveK.pixelHeight == 2160, "5K screen must cap to 3840x2160")
        try expect(abs(fiveK.effectiveScaleFactor - 1.5) < 0.0001, "5K capped scaleFactor must equal 1.5, got \(fiveK.effectiveScaleFactor)")

        // 6K Pro Display XDR (3008x1692 @ 2.0x = 6016x3384) capped at 3840 -> 3840x2160
        let sixK = ScreenCaptureEngine.computeDisplayCaptureDimensions(
            boundsWidth: 3008,
            boundsHeight: 1692,
            nativeScaleFactor: 2.0,
            maxPixelWidth: 3840
        )
        try expect(sixK.pixelWidth == 3840 && sixK.pixelHeight == 2160, "6K screen must cap to 3840x2160")
        try expect(abs(sixK.effectiveScaleFactor - (3840.0 / 3008.0)) < 0.0001, "6K capped scaleFactor must match px/pt ratio")

        // Standard 1440x900 @ 2.0x (2880x1800) <= 3840 -> unchanged 2880x1800 @ 2.0
        let macbook = ScreenCaptureEngine.computeDisplayCaptureDimensions(
            boundsWidth: 1440,
            boundsHeight: 900,
            nativeScaleFactor: 2.0,
            maxPixelWidth: 3840
        )
        try expect(macbook.pixelWidth == 2880 && macbook.pixelHeight == 1800, "2880x1800 must not be downscaled")
        try expect(abs(macbook.effectiveScaleFactor - 2.0) < 0.0001, "Non-downscaled scaleFactor must remain 2.0")

        // Display scale computation helper
        let derived = WindowInspector.computeDisplayScaleFactor(boundsWidth: 1710, modePixelWidth: 3420, backingScaleFactor: 2.0)
        try expect(abs(derived - 2.0) < 0.0001, "Expected scaleFactor 2.0 for 3420/1710")
    }

    private static func testDisplayCliArgParsing() throws {
        // Mutually exclusive --window-id and --display-id
        if case .success = parseRecordCliArgs(["--window-id", "10", "--display-id", "1", "--out", "/tmp/s"]) {
            throw AssertionFailure(message: "Simultaneous --window-id and --display-id must fail")
        }
        // Neither --window-id nor --display-id
        if case .success = parseRecordCliArgs(["--out", "/tmp/s"]) {
            throw AssertionFailure(message: "Missing both --window-id and --display-id must fail")
        }
        // Invalid --max-pixel-width
        if case .success = parseRecordCliArgs(["--display-id", "1", "--out", "/tmp/s", "--max-pixel-width", "1"]) {
            throw AssertionFailure(message: "--max-pixel-width < 2 must fail")
        }
        // --exclude-bundle-id rejected in window mode
        if case .success = parseRecordCliArgs(["--window-id", "10", "--out", "/tmp/s", "--exclude-bundle-id", "com.a"]) {
            throw AssertionFailure(message: "--exclude-bundle-id in window mode must fail")
        }

        // Valid display args with repeatable --exclude-bundle-id
        let parsed = parseRecordCliArgs([
            "--display-id", "3",
            "--out", "/tmp/sess_display",
            "--exclude-bundle-id", "com.agentscreenstudio.app",
            "--exclude-bundle-id", "com.apple.Spotlight",
            "--max-pixel-width", "2560",
            "--fps", "30",
            "--hide-cursor", "false"
        ])
        switch parsed {
        case .failure(let err):
            throw AssertionFailure(message: "Expected valid display CLI parse, got error: \(err.message)")
        case .success(let opts):
            try expect(opts.outPath == "/tmp/sess_display", "Unexpected outPath")
            try expect(opts.fps == 30 && !opts.hideCursor, "Unexpected fps/hideCursor")
            try expect(
                opts.target == .display(
                    displayId: 3,
                    excludeBundleIds: ["com.agentscreenstudio.app", "com.apple.Spotlight"],
                    maxPixelWidth: 2560
                ),
                "Unexpected parsed display target: \(opts.target)"
            )
        }
    }

    private static func testDisplayGeometryAndAutoAppSwitchDebounce() throws {
        let display = DisplayInfo(
            displayId: 3,
            bounds: RectBox(x: -1920, y: 27, w: 2560, h: 1440),
            pixelWidth: 5120,
            pixelHeight: 2880,
            scaleFactor: 2.0,
            isMain: false,
            name: "Studio Display"
        )

        // 1. Evaluate display geometry with downscaled 3840x2160 canvas (effective scale 1.5, native scale 2.0)
        let okCheck = ScreenCaptureEngine.evaluateDisplayGeometryTransition(
            initialBounds: display.bounds,
            initialNativeScaleFactor: 2.0,
            liveDisplay: display,
            frameContentRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            frameScaleFactor: 2.0,
            pixelWidth: 3840,
            pixelHeight: 2160,
            expectedSourceWidth: 3840,
            expectedSourceHeight: 2160
        )
        try expect(okCheck.isResolved && !okCheck.epochChanged, "Display geometry check must stay resolved with epochChanged == false")
        try expect(abs(okCheck.newScaleFactor - 1.5) < 0.0001, "Expected effective scaleFactor 1.5")

        // Display origin/resolution/disconnect changes must become unresolved
        let disconnectedCheck = ScreenCaptureEngine.evaluateDisplayGeometryTransition(
            initialBounds: display.bounds,
            initialNativeScaleFactor: 2.0,
            liveDisplay: nil,
            frameContentRect: nil,
            frameScaleFactor: nil,
            pixelWidth: nil,
            pixelHeight: nil,
            expectedSourceWidth: 3840,
            expectedSourceHeight: 2160
        )
        try expect(!disconnectedCheck.isResolved, "Disconnected display must trigger unresolved geometry")

        let movedDisplay = DisplayInfo(
            displayId: 3,
            bounds: RectBox(x: -1800, y: 27, w: 2560, h: 1440),
            pixelWidth: 5120,
            pixelHeight: 2880,
            scaleFactor: 2.0,
            isMain: false,
            name: "Studio Display"
        )
        let movedCheck = ScreenCaptureEngine.evaluateDisplayGeometryTransition(
            initialBounds: display.bounds,
            initialNativeScaleFactor: 2.0,
            liveDisplay: movedDisplay,
            frameContentRect: nil,
            frameScaleFactor: nil,
            pixelWidth: nil,
            pixelHeight: nil,
            expectedSourceWidth: 3840,
            expectedSourceHeight: 2160
        )
        try expect(!movedCheck.isResolved, "Display origin rearrangement must trigger unresolved geometry")

        // 2. Test auto app-switch focus events & 300ms debounce on display ScreenCaptureEngine
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-display-switch-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let engine = try ScreenCaptureEngine(
            displayInfo: display,
            outDir: tmpDir,
            fps: 60,
            showsCursor: false,
            excludedBundleIds: ["com.agentscreenstudio.app"],
            maxPixelWidth: 3840
        )
        engine.seedSessionForSelfTest(
            anchorNs: 500_000_000_000,
            firstPTS: CMTime(value: 100_000_000_000, timescale: 1_000_000_000),
            sourceWidth: 3840,
            sourceHeight: 2160,
            scaleFactor: 1.5,
            nativeDisplayScaleFactor: 2.0
        )

        let xcodeTarget = ResolvedDisplayFocusTarget(
            windowId: 701,
            pid: 2001,
            appName: "Xcode",
            bundleId: "com.apple.dt.Xcode",
            normalizedBounds: RectBox(x: 0.1, y: 0.1, w: 0.7, h: 0.8)
        )
        let safariTarget = ResolvedDisplayFocusTarget(
            windowId: 702,
            pid: 2002,
            appName: "Safari",
            bundleId: "com.apple.Safari",
            normalizedBounds: RectBox(x: 0.2, y: 0.1, w: 0.6, h: 0.8)
        )

        let ev1 = engine.evaluateDisplayAutoAppSwitch(selection: .selected(xcodeTarget), nowNs: 1_000_000_000)
        try expect(ev1 != nil, "First app switch to Xcode must emit event")
        try expect(ev1?.phase == .mark && ev1?.space == "display_norm", "Auto switch must emit phase=mark and space=display_norm")
        try expect(ev1?.origin == .autoAppSwitch, "Auto switch must carry origin=auto_app_switch")
        try expect(ev1?.appBundleId == "com.apple.dt.Xcode" && ev1?.appPid == 2001 && ev1?.windowId == 701, "Auto switch metadata mismatch")
        try expect(ev1?.semanticLabel == "应用切换: Xcode", "Unexpected semanticLabel: \(ev1?.semanticLabel ?? "nil")")
        try expect(ev1?.geometryEpoch == 1, "Display mode epoch must stay 1")

        // Within 300ms debounce window -> suppressed
        let debounced = engine.evaluateDisplayAutoAppSwitch(selection: .selected(safariTarget), nowNs: 1_150_000_000)
        try expect(debounced == nil, "Switch within 300ms debounce window must be suppressed")

        // Excluded app on top -> suppressed
        let excludedEv = engine.evaluateDisplayAutoAppSwitch(
            selection: .excludedAppOnTop(bundleId: "com.agentscreenstudio.app"),
            nowNs: 1_400_000_000
        )
        try expect(excludedEv == nil, "Excluded app on top must not emit switch event")

        // After >= 300ms -> emits Safari
        let ev2 = engine.evaluateDisplayAutoAppSwitch(selection: .selected(safariTarget), nowNs: 1_450_000_000)
        try expect(ev2 != nil && ev2?.appBundleId == "com.apple.Safari" && ev2?.semanticLabel == "应用切换: Safari", "Switch after 300ms debounce must emit Safari event")

        // Verify SessionManifest JSON compatibility for display mode
        let sampleManifest = SessionManifest(
            schemaVersion: 1,
            sessionId: "sess_disp_1",
            createdAt: "2026-11-30T10:00:00Z",
            anchorHostTimeNs: 500_000_000_000,
            anchorHostTimeNsStr: "500000000000",
            durationMs: 2000,
            durationUs: 2_000_000,
            fps: 60,
            sourceWidth: 3840,
            sourceHeight: 2160,
            scaleFactor: 1.5,
            window: engine.initialWindowInfo,
            showsCursor: false,
            mediaPath: "media/screen.mov",
            eventsPath: "events.jsonl",
            geometryEpochs: engine.currentGeometryStateForSelfTest().epochs,
            captureMode: .display,
            display: display,
            excludedBundleIds: ["com.agentscreenstudio.app"]
        )
        let encoded = try JSONEncoder().encode(sampleManifest)
        let decoded = try JSONDecoder().decode(SessionManifest.self, from: encoded)
        try expect(decoded.schemaVersion == 1 && decoded.captureMode == .display, "Manifest captureMode roundtrip failed")
        try expect(decoded.window.windowId == 0 && decoded.window.pid == 0 && decoded.window.appName == "Display 3", "Display mode fallback window mismatch")
        try expect(decoded.display?.displayId == 3 && decoded.excludedBundleIds == ["com.agentscreenstudio.app"], "Display metadata roundtrip failed")
    }

    private static func testDisplayModeRejectsInspectAndAct() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-display-ops-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let display = DisplayInfo(
            displayId: 1,
            bounds: RectBox(x: 0, y: 0, w: 1710, h: 1107),
            pixelWidth: 3420,
            pixelHeight: 2214,
            scaleFactor: 2.0,
            isMain: true,
            name: "Built-in Retina Display"
        )
        let engine = try ScreenCaptureEngine(
            displayInfo: display,
            outDir: tmpDir,
            fps: 60,
            showsCursor: false,
            excludedBundleIds: ["com.agentscreenstudio.app"],
            maxPixelWidth: 3840
        )
        engine.seedSessionForSelfTest(
            anchorNs: 500_000_000_000,
            firstPTS: CMTime(value: 100_000_000_000, timescale: 1_000_000_000),
            sourceWidth: 3420,
            sourceHeight: 2214,
            scaleFactor: 2.0
        )

        let actionQueue = DispatchQueue(label: "agent.screen.studio.selftest.display.action")
        let emitted = CapturedFatalState()

        func makeCmd(reqId: String, op: String, phase: String? = nil, bbox: RectBox? = nil) -> RecordCommand {
            RecordCommand(
                requestId: reqId,
                op: op,
                query: nil,
                maxDepth: nil,
                limit: nil,
                expectedGeometryEpoch: 1,
                action: op == "act" ? "click" : nil,
                space: nil,
                x: op == "act" ? 0.5 : nil,
                y: op == "act" ? 0.5 : nil,
                text: nil,
                deltaY: nil,
                durationMs: nil,
                actionId: "ev_disp_1",
                phase: phase,
                bbox: bbox,
                cursor: nil,
                click: nil,
                semanticLabel: "display mark",
                geometryEpoch: nil
            )
        }

        let inspectContinue = await handleRecordCommand(
            makeCmd(reqId: "req-inspect", op: "inspect"),
            engine: engine,
            boundWindowId: 0,
            boundPid: 0,
            actionQueue: actionQueue,
            lookupLiveDisplay: { display },
            emitInspectOk: { _, _ in emitted.append(code: "OK", message: "unexpected inspect ok") },
            emitEventOk: { _, _ in emitted.append(code: "OK", message: "unexpected event ok") },
            emitResultError: { _, code, _, effect in
                emitted.append(code: code, message: effect?.rawValue ?? "nil")
            }
        )
        try expect(inspectContinue, "inspect in display mode must keep session loop running")

        let actContinue = await handleRecordCommand(
            makeCmd(reqId: "req-act", op: "act"),
            engine: engine,
            boundWindowId: 0,
            boundPid: 0,
            actionQueue: actionQueue,
            lookupLiveDisplay: { display },
            emitInspectOk: { _, _ in emitted.append(code: "OK", message: "unexpected inspect ok") },
            emitEventOk: { _, _ in emitted.append(code: "OK", message: "unexpected event ok") },
            emitResultError: { _, code, _, effect in
                emitted.append(code: code, message: effect?.rawValue ?? "nil")
            }
        )
        try expect(actContinue, "act in display mode must keep session loop running")

        let eventContinue = await handleRecordCommand(
            makeCmd(reqId: "req-event", op: "event", phase: "mark", bbox: RectBox(x: 0.2, y: 0.2, w: 0.3, h: 0.3)),
            engine: engine,
            boundWindowId: 0,
            boundPid: 0,
            actionQueue: actionQueue,
            lookupLiveDisplay: { display },
            emitInspectOk: { _, _ in },
            emitEventOk: { _, data in
                emitted.append(code: "EVENT_OK", message: "\(data.event.space):\(data.event.origin?.rawValue ?? "nil")")
            },
            emitResultError: { _, code, message, _ in
                emitted.append(code: code, message: message)
            }
        )
        try expect(eventContinue, "event in display mode must succeed")

        let snap = emitted.snapshot()
        try expect(snap.count == 3, "Expected 3 recorded outcomes, got \(snap.count)")
        try expect(snap[0].code == "UNSUPPORTED_CAPTURE_MODE" && snap[0].message == "none", "inspect must return UNSUPPORTED_CAPTURE_MODE with actionEffect=none")
        try expect(snap[1].code == "UNSUPPORTED_CAPTURE_MODE" && snap[1].message == "none", "act must return UNSUPPORTED_CAPTURE_MODE with actionEffect=none")
        try expect(snap[2].code == "EVENT_OK" && snap[2].message == "display_norm:agent", "event in display mode must write display_norm and origin=agent")
    }

    private static func testCameraAndClickStyleSchemaParity() throws {
        try expect(
            CameraStylePreset.allCases.map(\.rawValue) == ["cinematic", "snappy", "arc", "cut", "steady", "drift", "pulse"],
            "CameraStylePreset cases must stay 1:1 synced with docs/SESSION_SCHEMA.md and packages/protocol"
        )
        try expect(
            ClickEffectStyle.allCases.map(\.rawValue) == ["ring", "ripple", "spotlight", "crosshair", "press", "refract", "focus", "shutter", "spark"],
            "ClickEffectStyle cases must stay 1:1 synced with docs/SESSION_SCHEMA.md and packages/protocol"
        )

        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for preset in CameraStylePreset.allCases {
            let encoded = try encoder.encode(preset)
            let decoded = try decoder.decode(CameraStylePreset.self, from: encoded)
            try expect(decoded == preset, "CameraStylePreset round-trip failed for \(preset.rawValue)")
        }
        for style in ClickEffectStyle.allCases {
            let encoded = try encoder.encode(style)
            let decoded = try decoder.decode(ClickEffectStyle.self, from: encoded)
            try expect(decoded == style, "ClickEffectStyle round-trip failed for \(style.rawValue)")
        }

        let invalidJson = Data("\"unknown-style\"".utf8)
        var cameraThrew = false
        do {
            _ = try decoder.decode(CameraStylePreset.self, from: invalidJson)
        } catch {
            cameraThrew = true
        }
        try expect(cameraThrew, "Unknown camera style must fail JSON decoding")
    }

    private static func testDisplayRegionCliParsingAndBoundsValidation() throws {
        // 1. Valid --region with --display-id
        let validParsed = parseRecordCliArgs([
            "--display-id", "3",
            "--out", "/tmp/sess_region",
            "--region", "100,200,800,600"
        ])
        switch validParsed {
        case .failure(let err):
            throw AssertionFailure(message: "Valid display --region failed to parse: \(err.message)")
        case .success(let opts):
            let expectedRegion = DisplayCaptureRegion(x: 100, y: 200, width: 800, height: 600)
            try expect(
                opts.target == .display(
                    displayId: 3,
                    excludeBundleIds: [],
                    maxPixelWidth: 3840,
                    region: expectedRegion
                ),
                "Parsed display region mismatch: \(opts.target)"
            )
        }

        // 2. Boundary origin 0,0 full size 1920x1080
        let boundaryParsed = parseRecordCliArgs([
            "--display-id", "1",
            "--out", "/tmp/sess_region_full",
            "--region", "0,0,1920,1080"
        ])
        guard case .success(let boundaryOpts) = boundaryParsed,
              case .display(_, _, _, let boundaryRegion) = boundaryOpts.target,
              boundaryRegion == DisplayCaptureRegion(x: 0, y: 0, width: 1920, height: 1080) else {
            throw AssertionFailure(message: "Zero-origin full-display region failed to parse")
        }

        // 3. Reject --region with --window-id
        if case .success = parseRecordCliArgs(["--window-id", "10", "--out", "/tmp/s", "--region", "0,0,400,300"]) {
            throw AssertionFailure(message: "--region in window mode must fail")
        }

        // 4. Reject missing value and malformed region strings
        if case .success = parseRecordCliArgs(["--display-id", "1", "--out", "/tmp/s", "--region"]) {
            throw AssertionFailure(message: "Missing --region value must fail")
        }
        let invalidRegionStrings = [
            "10,20,30",
            "1,2,3,4,5",
            "0,0,,100",
            "10.5,0,100,100",
            "10, 20, 100, 100",
            "-1,0,100,100",
            "0,-5,100,100",
            "0,0,0,100",
            "0,0,100,0",
            "0,0,-100,100",
            "\(Int.max),0,1,100",
            "0,\(Int.max),100,1"
        ]
        for bad in invalidRegionStrings {
            if case .success = ScreenCaptureEngine.parseDisplayRegion(bad) {
                throw AssertionFailure(message: "Malformed region '\(bad)' must be rejected")
            }
            if case .success = parseRecordCliArgs(["--display-id", "1", "--out", "/tmp/s", "--region", bad]) {
                throw AssertionFailure(message: "CLI must reject malformed region '\(bad)'")
            }
        }

        // 5. Out-of-bounds validation on negative secondary display (-1920, 27, 1920, 1080)
        let secondaryDisplay = DisplayInfo(
            displayId: 3,
            bounds: RectBox(x: -1920, y: 27, w: 1920, h: 1080),
            pixelWidth: 1920,
            pixelHeight: 1080,
            scaleFactor: 1.0,
            isMain: false,
            name: "Secondary"
        )
        let resolved = try ScreenCaptureEngine.resolveDisplayCaptureBounds(
            displayBounds: secondaryDisplay.bounds,
            region: DisplayCaptureRegion(x: 100, y: 200, width: 800, height: 600)
        )
        try expect(
            resolved == RectBox(x: -1820, y: 227, w: 800, h: 600),
            "Unexpected resolved region bounds: \(resolved)"
        )

        let fullResolved = try ScreenCaptureEngine.resolveDisplayCaptureBounds(
            displayBounds: secondaryDisplay.bounds,
            region: DisplayCaptureRegion(x: 0, y: 0, width: 1920, height: 1080)
        )
        try expect(fullResolved == secondaryDisplay.bounds, "Full-display region must match display bounds")

        for oob in [
            DisplayCaptureRegion(x: 1121, y: 0, width: 800, height: 600),
            DisplayCaptureRegion(x: 0, y: 481, width: 800, height: 600)
        ] {
            var threwOob = false
            do {
                _ = try ScreenCaptureEngine.resolveDisplayCaptureBounds(displayBounds: secondaryDisplay.bounds, region: oob)
            } catch let capErr as CaptureEngineError {
                threwOob = (capErr.errorCode == "INVALID_ARGUMENT")
            }
            try expect(threwOob, "Out-of-bounds region \(oob.cliString) must throw INVALID_ARGUMENT")
        }

        // 6. Engine init must reject out-of-bounds region before creating session files
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-region-oob-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }
        var threwInit = false
        do {
            _ = try ScreenCaptureEngine(
                displayInfo: secondaryDisplay,
                outDir: tmpDir,
                fps: 60,
                showsCursor: false,
                region: DisplayCaptureRegion(x: 1200, y: 0, width: 800, height: 600)
            )
        } catch let capErr as CaptureEngineError {
            threwInit = (capErr.errorCode == "INVALID_ARGUMENT")
        }
        try expect(threwInit, "ScreenCaptureEngine init must fail with INVALID_ARGUMENT for out-of-bounds region")
        try expect(!fm.fileExists(atPath: tmpDir.appendingPathComponent("events.jsonl").path), "Out-of-bounds init must not create events.jsonl")
        try expect(!fm.fileExists(atPath: tmpDir.appendingPathComponent("media").path), "Out-of-bounds init must not create media/")
    }

    private static func testDisplayRegionSourceRectDimensionsFocusAndMetadata() throws {
        // 5K Retina secondary display at negative X
        let display = DisplayInfo(
            displayId: 7,
            bounds: RectBox(x: -1920, y: 27, w: 2560, h: 1440),
            pixelWidth: 5120,
            pixelHeight: 2880,
            scaleFactor: 2.0,
            isMain: false,
            name: "Studio Display"
        )
        let region = DisplayCaptureRegion(x: 200, y: 140, width: 1200, height: 800)
        let expectedRegionBounds = RectBox(x: -1720, y: 167, w: 1200, h: 800)

        // 1. Dimensions & SCStreamConfiguration.sourceRect
        let dims = ScreenCaptureEngine.computeDisplayCaptureDimensions(
            boundsWidth: Double(region.width),
            boundsHeight: Double(region.height),
            nativeScaleFactor: display.scaleFactor,
            maxPixelWidth: 3840
        )
        try expect(dims.pixelWidth == 2400 && dims.pixelHeight == 1600, "Region pixel size must be 2400x1600, got \(dims.pixelWidth)x\(dims.pixelHeight)")
        try expect(abs(dims.effectiveScaleFactor - 2.0) < 0.0001, "Region effective scale must be 2.0")

        let regionConfig = ScreenCaptureEngine.makeStreamConfiguration(
            widthPx: dims.pixelWidth,
            heightPx: dims.pixelHeight,
            fps: 60,
            showsCursor: false,
            captureMode: .display,
            region: region
        )
        try expect(
            regionConfig.sourceRect == CGRect(x: 200, y: 140, width: 1200, height: 800),
            "SCStreamConfiguration.sourceRect must match display-relative logical region"
        )
        try expect(regionConfig.width == 2400 && regionConfig.height == 1600, "SCStreamConfiguration pixel size must match region canvas")

        let fullConfig = ScreenCaptureEngine.makeStreamConfiguration(
            widthPx: 3840,
            heightPx: 2160,
            fps: 60,
            showsCursor: false,
            captureMode: .display,
            region: nil
        )
        try expect(fullConfig.sourceRect == .zero, "Full display config without region must leave sourceRect == .zero")

        // Downscaled region > maxPixelWidth
        let largeRegion = DisplayCaptureRegion(x: 100, y: 100, width: 2000, height: 1000)
        let downscaledDims = ScreenCaptureEngine.computeDisplayCaptureDimensions(
            boundsWidth: Double(largeRegion.width),
            boundsHeight: Double(largeRegion.height),
            nativeScaleFactor: 2.0,
            maxPixelWidth: 3840
        )
        try expect(downscaledDims.pixelWidth == 3840 && downscaledDims.pixelHeight == 1920, "Downscaled region must cap to 3840x1920")
        try expect(abs(downscaledDims.effectiveScaleFactor - 1.92) < 0.0001, "Downscaled region effective scale must be 1.92")

        // Odd logical region sizes clamp to even H.264 dimensions
        let oddDims = ScreenCaptureEngine.computeDisplayCaptureDimensions(
            boundsWidth: 801,
            boundsHeight: 601,
            nativeScaleFactor: 1.0,
            maxPixelWidth: 3840
        )
        try expect(oddDims.pixelWidth == 800 && oddDims.pixelHeight == 600, "Odd logical region must clamp to even 800x600")
        try expect(abs(oddDims.effectiveScaleFactor - (800.0 / 801.0)) < 0.0001, "Odd region scaleFactor must match px/pt ratio")

        // 2. Geometry validation with captureRegion
        let okCheck = ScreenCaptureEngine.evaluateDisplayGeometryTransition(
            initialBounds: display.bounds,
            initialNativeScaleFactor: 2.0,
            liveDisplay: display,
            frameContentRect: CGRect(x: 0, y: 0, width: 1200, height: 800),
            frameScaleFactor: 2.0,
            pixelWidth: 2400,
            pixelHeight: 1600,
            expectedSourceWidth: 2400,
            expectedSourceHeight: 1600,
            captureRegion: region
        )
        try expect(okCheck.isResolved && !okCheck.epochChanged, "Region geometry check must resolve")
        try expect(okCheck.newBounds == expectedRegionBounds, "Region check newBounds must equal global region bounds")
        try expect(abs(okCheck.newScaleFactor - 2.0) < 0.0001, "Region check scaleFactor mismatch")

        // Accept surface-point contentRect on downscaled region as well
        let downscaledLogicalCheck = ScreenCaptureEngine.evaluateDisplayGeometryTransition(
            initialBounds: display.bounds,
            initialNativeScaleFactor: 2.0,
            liveDisplay: display,
            frameContentRect: CGRect(x: 0, y: 0, width: 2000, height: 1000),
            frameScaleFactor: 2.0,
            pixelWidth: 3840,
            pixelHeight: 1920,
            expectedSourceWidth: 3840,
            expectedSourceHeight: 1920,
            captureRegion: largeRegion
        )
        try expect(downscaledLogicalCheck.isResolved, "Downscaled region must accept logical contentRect")

        let downscaledSurfaceCheck = ScreenCaptureEngine.evaluateDisplayGeometryTransition(
            initialBounds: display.bounds,
            initialNativeScaleFactor: 2.0,
            liveDisplay: display,
            frameContentRect: CGRect(x: 0, y: 0, width: 1920, height: 960),
            frameScaleFactor: 2.0,
            pixelWidth: 3840,
            pixelHeight: 1920,
            expectedSourceWidth: 3840,
            expectedSourceHeight: 1920,
            captureRegion: largeRegion
        )
        try expect(downscaledSurfaceCheck.isResolved, "Downscaled region must accept surface-point contentRect")

        // Reject uncropped full-display contentRect or pixel size or display move
        let uncroppedRectCheck = ScreenCaptureEngine.evaluateDisplayGeometryTransition(
            initialBounds: display.bounds,
            initialNativeScaleFactor: 2.0,
            liveDisplay: display,
            frameContentRect: CGRect(x: 0, y: 0, width: 2560, height: 1440),
            frameScaleFactor: 2.0,
            pixelWidth: 2400,
            pixelHeight: 1600,
            expectedSourceWidth: 2400,
            expectedSourceHeight: 1600,
            captureRegion: region
        )
        try expect(!uncroppedRectCheck.isResolved, "Full-display contentRect must fail region geometry check")

        let wrongPixelSizeCheck = ScreenCaptureEngine.evaluateDisplayGeometryTransition(
            initialBounds: display.bounds,
            initialNativeScaleFactor: 2.0,
            liveDisplay: display,
            frameContentRect: CGRect(x: 0, y: 0, width: 1200, height: 800),
            frameScaleFactor: 2.0,
            pixelWidth: 5120,
            pixelHeight: 2880,
            expectedSourceWidth: 2400,
            expectedSourceHeight: 1600,
            captureRegion: region
        )
        try expect(!wrongPixelSizeCheck.isResolved, "Mismatched pixel buffer size must fail region geometry check")

        // 3. Focus mapping clips and normalizes relative to region global bounds (-1720, 167, 1200, 800)
        let outsideOnSameDisplay = DisplayWindowCandidate(
            windowId: 801,
            pid: 901,
            appName: "Finder",
            bundleId: "com.apple.finder",
            bounds: RectBox(x: -1920, y: 27, w: 180, h: 120),
            isOnScreen: true,
            layer: 0,
            alpha: 1.0
        )
        let partialOverlap = DisplayWindowCandidate(
            windowId: 802,
            pid: 902,
            appName: "Notes",
            bundleId: "com.apple.Notes",
            bounds: RectBox(x: -1820, y: 367, w: 400, h: 400),
            isOnScreen: true,
            layer: 0,
            alpha: 1.0
        )
        let insideRegion = DisplayWindowCandidate(
            windowId: 803,
            pid: 903,
            appName: "Safari",
            bundleId: "com.apple.Safari",
            bounds: RectBox(x: -1420, y: 367, w: 600, h: 400),
            isOnScreen: true,
            layer: 0,
            alpha: 1.0
        )

        let overlapSelected = WindowInspector.selectFrontmostWindow(
            candidates: [outsideOnSameDisplay, partialOverlap],
            displayBounds: expectedRegionBounds,
            excludedBundleIds: []
        )
        guard case .selected(let overlapTarget) = overlapSelected else {
            throw AssertionFailure(message: "Expected partialOverlap window inside region to be selected")
        }
        try expect(overlapTarget.windowId == 802, "Outside-region window must be skipped")
        try expect(abs(overlapTarget.normalizedBounds.x - 0.0) < 1e-6, "Region clipped x mismatch")
        try expect(abs(overlapTarget.normalizedBounds.y - 0.25) < 1e-6, "Region clipped y mismatch")
        try expect(abs(overlapTarget.normalizedBounds.w - (300.0 / 1200.0)) < 1e-6, "Region clipped w mismatch")
        try expect(abs(overlapTarget.normalizedBounds.h - 0.5) < 1e-6, "Region clipped h mismatch")

        let insideSelected = WindowInspector.selectFrontmostWindow(
            candidates: [insideRegion],
            displayBounds: expectedRegionBounds,
            excludedBundleIds: []
        )
        guard case .selected(let insideTarget) = insideSelected else {
            throw AssertionFailure(message: "Expected insideRegion window to be selected")
        }
        try expect(abs(insideTarget.normalizedBounds.x - 0.25) < 1e-6, "Inside region norm x mismatch")
        try expect(abs(insideTarget.normalizedBounds.y - 0.25) < 1e-6, "Inside region norm y mismatch")
        try expect(abs(insideTarget.normalizedBounds.w - 0.5) < 1e-6, "Inside region norm w mismatch")
        try expect(abs(insideTarget.normalizedBounds.h - 0.5) < 1e-6, "Inside region norm h mismatch")

        // 4. Engine state & SessionManifest metadata consistency
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("agent-capture-region-meta-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let engine = try ScreenCaptureEngine(
            displayInfo: display,
            outDir: tmpDir,
            fps: 60,
            showsCursor: false,
            excludedBundleIds: ["com.agentscreenstudio.app"],
            maxPixelWidth: 3840,
            region: region
        )
        try expect(engine.captureRegion == region, "Engine must retain captureRegion")
        try expect(engine.initialWindowInfo.bounds == expectedRegionBounds, "Synthetic window bounds must equal region global bounds")
        try expect(engine.initialDisplayInfo == display, "Display metadata must preserve physical display")

        engine.seedSessionForSelfTest(
            anchorNs: 500_000_000_000,
            firstPTS: CMTime(value: 100_000_000_000, timescale: 1_000_000_000),
            sourceWidth: dims.pixelWidth,
            sourceHeight: dims.pixelHeight,
            scaleFactor: dims.effectiveScaleFactor,
            nativeDisplayScaleFactor: display.scaleFactor
        )

        let liveObs = try engine.observeLiveDisplayGeometry(display, notifyOnUnresolved: false)
        try expect(liveObs.epoch == 1 && liveObs.bounds == expectedRegionBounds, "Live display observation must preserve region bounds")
        try expect(abs(liveObs.scaleFactor - 2.0) < 0.0001, "Live display observation scaleFactor mismatch")

        let geomState = engine.currentGeometryStateForSelfTest()
        try expect(
            geomState.epochs.count == 1 &&
            geomState.epochs[0].bounds == expectedRegionBounds &&
            abs(geomState.epochs[0].scaleFactor - 2.0) < 0.0001,
            "GeometryEpoch 1 must record region bounds and effective scaleFactor"
        )

        let manifest = SessionManifest(
            schemaVersion: 1,
            sessionId: "sess_region_1",
            createdAt: "2026-12-01T16:00:00Z",
            anchorHostTimeNs: 500_000_000_000,
            anchorHostTimeNsStr: "500000000000",
            durationMs: 1500,
            durationUs: 1_500_000,
            fps: 60,
            sourceWidth: dims.pixelWidth,
            sourceHeight: dims.pixelHeight,
            scaleFactor: dims.effectiveScaleFactor,
            window: engine.initialWindowInfo,
            showsCursor: false,
            mediaPath: "media/screen.mov",
            eventsPath: "events.jsonl",
            geometryEpochs: geomState.epochs,
            captureMode: .display,
            display: display,
            excludedBundleIds: ["com.agentscreenstudio.app"]
        )
        let encoded = try JSONEncoder().encode(manifest)
        let decoded = try JSONDecoder().decode(SessionManifest.self, from: encoded)
        try expect(decoded.sourceWidth == 2400 && decoded.sourceHeight == 1600, "Manifest must record cropped video dimensions")
        try expect(decoded.window.bounds == expectedRegionBounds, "Manifest fallback window bounds must record cropped region")
        try expect(decoded.geometryEpochs?.first?.bounds == expectedRegionBounds, "Manifest epoch bounds must record cropped region")
        try expect(decoded.display?.bounds == display.bounds, "Manifest display metadata must preserve physical display bounds")
    }
}
