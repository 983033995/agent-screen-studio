import AVFoundation
import SwiftUI

enum StudioAudioSource: String, Codable, CaseIterable, Hashable, Sendable {
    case system, microphone

    var label: String { self == .system ? "系统声音" : "麦克风" }
}

struct StudioAudioTrack: Codable, Equatable, Sendable {
    let source: StudioAudioSource
    let index: Int
}

struct StudioCaptureAudioOptions: Sendable {
    var system = false
    var microphoneID: String? = nil

    var arguments: [String] {
        (system ? ["--system-audio"] : []) + (microphoneID.map { ["--microphone", $0] } ?? [])
    }
}

enum StudioPlaybackAudio {
    static func trackIDs(asset: AVAsset, descriptors: [StudioAudioTrack]) async throws -> [StudioAudioSource: CMPersistentTrackID] {
        let tracks = try await asset.loadTracks(withMediaType: .audio)
        return try trackIDs(tracks: tracks, descriptors: descriptors)
    }

    static func trackIDs(tracks: [AVAssetTrack], descriptors: [StudioAudioTrack]) throws -> [StudioAudioSource: CMPersistentTrackID] {
        guard tracks.count == descriptors.count,
              descriptors.enumerated().allSatisfy({ $0.offset == $0.element.index }),
              Set(descriptors.map(\.source)).count == descriptors.count else {
            throw CaptureBridgeError.invalidOutput("录音轨道和原片不匹配，无法安全应用静音设置。")
        }
        return Dictionary(uniqueKeysWithValues: zip(descriptors, tracks).map { ($0.source, $1.trackID) })
    }

    static func mix(_ tracks: [StudioAudioSource: CMPersistentTrackID], muted: Set<StudioAudioSource>) -> AVAudioMix {
        let mix = AVMutableAudioMix()
        mix.inputParameters = tracks.map { source, id in
            let parameters = AVMutableAudioMixInputParameters()
            parameters.trackID = id
            parameters.setVolume(muted.contains(source) ? 0 : 1, at: .zero)
            return parameters
        }
        return mix
    }
}

struct StudioMicrophone: Identifiable {
    let id: String
    let name: String

    static func devices() -> [AVCaptureDevice] {
        AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone, .external], mediaType: .audio, position: .unspecified
        ).devices.filter(\.isConnected)
    }
}

/// A bounded, preview-only capture session. Never creates a file or starts from a view lifecycle callback.
@MainActor
final class StudioMicrophoneMeter: ObservableObject {
    @Published private(set) var isRunning = false
    @Published private(set) var level: Double?
    @Published private(set) var message: String?

    private var authorizationID: UUID?
    private let worker = MeterWorker()

    func start(deviceID: String) {
        guard !isRunning else { return }
        isRunning = true
        level = nil
        message = "正在连接麦克风…"
        let request = UUID()
        authorizationID = request
        Task { [weak self] in
            let granted: Bool
            switch AVCaptureDevice.authorizationStatus(for: .audio) {
            case .authorized: granted = true
            case .notDetermined: granted = await AVCaptureDevice.requestAccess(for: .audio)
            default: granted = false
            }
            guard let self, authorizationID == request else { return }
            authorizationID = nil
            guard granted else {
                isRunning = false
                message = "未获得麦克风权限。请在系统设置中允许访问。"
                return
            }
            worker.start(deviceID: deviceID) { [weak self] value in
                self?.level = value
                self?.message = "正在测试麦克风电平"
            } onEnd: { [weak self] problem in
                self?.isRunning = false
                self?.level = nil
                self?.message = problem
            }
        }
    }

    func stop() {
        guard isRunning else { return }
        if authorizationID != nil {
            authorizationID = nil
            isRunning = false
            message = nil
        } else {
            worker.stop()
        }
    }
}

/// Serializes startRunning and stopRunning off the main thread.
private final class MeterWorker: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private let queue = DispatchQueue(label: "agent.screen.studio.microphone.meter")
    private var session: AVCaptureSession?
    private var timer: DispatchSourceTimer?
    private var end: (@MainActor @Sendable (String?) -> Void)?
    private var receivedAudio = false

    func start(deviceID: String, onLevel: @escaping @MainActor @Sendable (Double) -> Void,
               onEnd: @escaping @MainActor @Sendable (String?) -> Void) {
        queue.async { [self] in
            self.end = onEnd
            self.receivedAudio = false
            guard let device = StudioMicrophone.devices().first(where: { $0.uniqueID == deviceID }) else {
                self.finish("所选麦克风已断开。")
                return
            }
            do {
                let session = AVCaptureSession()
                let input = try AVCaptureDeviceInput(device: device)
                let output = AVCaptureAudioDataOutput()
                guard session.canAddInput(input), session.canAddOutput(output) else {
                    self.finish("无法打开所选麦克风。")
                    return
                }
                session.addInput(input)
                session.addOutput(output)
                output.setSampleBufferDelegate(self, queue: self.queue)
                self.session = session
                session.startRunning()
                guard session.isRunning else {
                    self.finish("麦克风未能开始传输。")
                    return
                }
                let deadline = DispatchTime.now() + .seconds(4)
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + .milliseconds(100), repeating: .milliseconds(100))
                var receivedLevel = false
                timer.setEventHandler { [weak self] in
                    guard let self else { return }
                    guard device.isConnected, session.isRunning else {
                        self.finish("麦克风已断开。")
                        return
                    }
                    if self.receivedAudio,
                       let peak = output.connection(with: .audio)?.audioChannels.map(\.averagePowerLevel).max(),
                       peak.isFinite {
                        receivedLevel = true
                        let normalized = min(1, max(0, (Double(peak) + 60) / 60))
                        Task { @MainActor in onLevel(normalized) }
                    }
                    if DispatchTime.now() >= deadline {
                        self.finish(receivedLevel ? "电平测试完成。" : "没有收到麦克风电平。")
                    }
                }
                self.timer = timer
                timer.resume()
            } catch {
                self.finish("无法测试麦克风：\(error.localizedDescription)")
            }
        }
    }

    func stop() { queue.async { self.finish(nil) } }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        if CMSampleBufferDataIsReady(sampleBuffer), CMSampleBufferGetNumSamples(sampleBuffer) > 0 {
            receivedAudio = true
        }
    }

    private func finish(_ message: String?) {
        timer?.cancel()
        timer = nil
        session?.stopRunning()
        session = nil
        guard let callback = end else { return }
        end = nil
        Task { @MainActor in callback(message) }
    }
}

@MainActor
private final class StudioRecordingAudioPanelState: ObservableObject {
    @Published var showAudio = false
    @Published var microphones: [StudioMicrophone] = []
}

struct StudioRecordingAudioControls: View {
    @ObservedObject var viewModel: StudioViewModel
    @StateObject private var panel = StudioRecordingAudioPanelState()

    var body: some View {
        Button {
            panel.showAudio.toggle()
        } label: {
            Label(viewModel.recordSystemAudio || viewModel.recordMicrophoneID != nil ? "声音已开启" : "声音关闭",
                  systemImage: "waveform")
        }
        .disabled(viewModel.recordingState.isBusy)
        .popover(isPresented: $panel.showAudio) {
            StudioRecordingAudioPane(viewModel: viewModel, meter: viewModel.microphoneMeter, panel: panel)
        }
    }
}

struct StudioAudioInterruptionText: View {
    let sources: Set<StudioAudioSource>

    var body: some View {
        if !sources.isEmpty {
            Label("\(StudioAudioSource.allCases.filter { sources.contains($0) }.map(\.label).joined(separator: "、"))已断流",
                  systemImage: "exclamationmark.triangle")
                .font(.caption)
                .foregroundStyle(.orange)
        }
    }
}

struct StudioReviewAudioControls: View {
    @ObservedObject var viewModel: StudioViewModel
    let session: StudioSessionSummary
    var inEditor = false

    var body: some View {
        if (inEditor || !viewModel.previewModeEdited || session.editedVideoURL == nil),
           let tracks = session.manifest.audioTracks, !tracks.isEmpty {
            Menu("声音") {
                ForEach(StudioAudioSource.allCases.filter { source in tracks.contains { $0.source == source } }, id: \.self) { source in
                    Toggle("静音\(source.label)", isOn: Binding(
                        get: { viewModel.reviewMutedAudio[session.sessionDir]?.contains(source) ?? false },
                        set: { viewModel.setReviewAudioMuted($0, source: source, session: session) }
                    ))
                }
                Text(inEditor ? "用于剪辑预览和下次导出" : "用于原片回看和下次导出")
            }
            .menuStyle(.borderlessButton)
            .fixedSize()
        }
    }
}

private struct StudioRecordingAudioPane: View {
    @ObservedObject var viewModel: StudioViewModel
    @ObservedObject var meter: StudioMicrophoneMeter
    @ObservedObject var panel: StudioRecordingAudioPanelState

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("录制系统声音", isOn: $viewModel.recordSystemAudio)
            Picker("录制麦克风", selection: $viewModel.recordMicrophoneID) {
                Text("关闭").tag(nil as String?)
                if let id = viewModel.recordMicrophoneID, !panel.microphones.contains(where: { $0.id == id }) {
                    Text("所选设备已断开").tag(Optional(id))
                }
                ForEach(panel.microphones) { microphone in
                    Text(microphone.name).tag(Optional(microphone.id))
                }
            }
            .disabled(meter.isRunning)
            HStack {
                Button("刷新设备", action: refreshDevices).disabled(meter.isRunning)
                if meter.isRunning {
                    Button("结束测试", action: meter.stop)
                } else {
                    Button("测试麦克风电平") {
                        if let id = viewModel.recordMicrophoneID { meter.start(deviceID: id) }
                    }
                    .disabled(!panel.microphones.contains { $0.id == viewModel.recordMicrophoneID })
                }
            }
            if let level = meter.level {
                ProgressView("输入电平", value: level)
            }
            if let message = meter.message {
                Text(message).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding()
        .frame(width: 290)
        .onAppear(perform: refreshDevices)
        .onDisappear(perform: meter.stop)
    }

    private func refreshDevices() {
        panel.microphones = StudioMicrophone.devices().map { StudioMicrophone(id: $0.uniqueID, name: $0.localizedName) }
    }
}
