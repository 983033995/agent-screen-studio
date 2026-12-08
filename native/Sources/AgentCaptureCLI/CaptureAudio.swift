import AVFoundation
import Foundation
import ScreenCaptureKit

struct CaptureAudioOptions: Sendable, Equatable {
    var system = false
    var microphoneID: String? = nil
}

struct CaptureMicrophoneInfo: Encodable {
    let id: String
    let name: String
}

enum CaptureMicrophones {
    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
        ).devices.filter(\.isConnected)
    }

    static func authorize(_ id: String) async throws -> AVCaptureDevice {
        guard devices().contains(where: { $0.uniqueID == id }) else {
            throw CaptureEngineError.invalidArgument("Selected microphone is not connected; run list-microphones")
        }
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        let granted: Bool
        if status == .notDetermined {
            granted = await AVCaptureDevice.requestAccess(for: .audio)
        } else {
            granted = status == .authorized
        }
        guard granted else {
            throw CaptureEngineError.permissionDenied("Microphone permission is not granted")
        }
        guard let device = devices().first(where: { $0.uniqueID == id }) else {
            throw CaptureEngineError.invalidArgument("Selected microphone disconnected during authorization")
        }
        return device
    }
}

/// The writer inputs and delivery state are accessed only on ScreenCaptureEngine's write queue
/// once the outputs are registered. The original ScreenCaptureKit PTS is never resynthesized.
final class CaptureAudioRecorder {
    static let interruptionNs: UInt64 = 2_000_000_000

    struct Delivery {
        private(set) var lastSampleNs: UInt64?
        private(set) var interrupted = false

        mutating func didAppend(at now: UInt64) -> RecordAudioStatus? {
            lastSampleNs = now
            guard interrupted else { return nil }
            interrupted = false
            return .resumed
        }

        mutating func check(at now: UInt64) -> RecordAudioStatus? {
            guard let lastSampleNs, now >= lastSampleNs,
                  now - lastSampleNs >= CaptureAudioRecorder.interruptionNs, !interrupted else { return nil }
            interrupted = true
            return .interrupted
        }
    }

    private struct Lane {
        let source: RecordingAudioSource
        let input: AVAssetWriterInput
        var delivery = Delivery()
    }

    private var lanes: [Lane] = []
    private var microphone: AVCaptureDevice?
    private var microphoneLost = false
    private(set) var latestSampleEnd = CMTime.invalid

    var descriptors: [RecordingAudioTrack] {
        lanes.enumerated().map { RecordingAudioTrack(source: $0.element.source, index: $0.offset) }
    }

    var isEnabled: Bool { !lanes.isEmpty }

    var hasStarted: Bool { lanes.allSatisfy { $0.delivery.lastSampleNs != nil } }
    var pendingSources: [String] {
        lanes.filter { $0.delivery.lastSampleNs == nil }.map { $0.source.rawValue }
    }

    func setup(_ options: CaptureAudioOptions, writer: AVAssetWriter, microphone: AVCaptureDevice?) throws {
        self.microphone = microphone
        if options.system { try add(.system, channels: 2, writer: writer) }
        if microphone != nil { try add(.microphone, channels: 1, writer: writer) }
    }

    private func add(_ source: RecordingAudioSource, channels: Int, writer: AVAssetWriter) throws {
        let input = AVAssetWriterInput(mediaType: .audio, outputSettings: [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: channels,
            AVEncoderBitRateKey: channels == 1 ? 96_000 : 160_000,
        ])
        input.expectsMediaDataInRealTime = true
        let label = AVMutableMetadataItem()
        label.identifier = .commonIdentifierTitle
        label.value = source.rawValue as NSString
        input.metadata = [label]
        guard writer.canAdd(input) else {
            throw CaptureEngineError.captureFailed("Cannot add \(source.rawValue) audio writer input")
        }
        writer.add(input)
        lanes.append(Lane(source: source, input: input))
    }

    func append(_ sample: CMSampleBuffer, type: SCStreamOutputType, from firstPTS: CMTime,
                now: UInt64) -> RecordAudioWarningMessage? {
        let source: RecordingAudioSource
        switch type {
        case .audio: source = .system
        case .microphone: source = .microphone
        default: return nil
        }
        if source == .microphone {
            if microphone?.isConnected != true { microphoneLost = true }
            guard !microphoneLost else { return nil }
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        guard pts.isNumeric, pts >= firstPTS, CMSampleBufferGetNumSamples(sample) > 0,
              let index = lanes.firstIndex(where: { $0.source == source }),
              lanes[index].input.isReadyForMoreMediaData, lanes[index].input.append(sample) else { return nil }
        let duration = CMSampleBufferGetDuration(sample)
        let end = duration.isNumeric && duration > .zero ? pts + duration : pts
        if !latestSampleEnd.isNumeric || end > latestSampleEnd { latestSampleEnd = end }
        guard let status = lanes[index].delivery.didAppend(at: now) else { return nil }
        return RecordAudioWarningMessage(source: source, status: status)
    }

    func check(at now: UInt64) -> [RecordAudioWarningMessage] {
        lanes.indices.compactMap { index in
            let source = lanes[index].source
            return lanes[index].delivery.check(at: now).map {
                RecordAudioWarningMessage(source: source, status: $0)
            }
        }
    }

    func finish() {
        for lane in lanes { lane.input.markAsFinished() }
    }
}
