import AppKit
import AVKit
import SwiftUI
import UniformTypeIdentifiers

/// Pin the exact encoded take under review, even if the session is exported again.
final class StudioMovieProof: Identifiable, Sendable {
    let id = UUID()
    let url: URL
    private let directory: URL

    static func snapshot(of url: URL) async throws -> StudioMovieProof {
        try await Task.detached(priority: .userInitiated) { try StudioMovieProof(renderedMovie: url) }.value
    }

    // Only the result crosses into the view's main actor; AVAssetTrack is not
    // Sendable on the macOS 15 SDK used by CI.
    func containsPlayableVideo() async throws -> Bool {
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable) else { return false }
        return !(try await asset.loadTracks(withMediaType: .video)).isEmpty
    }

    init(renderedMovie: URL) throws {
        let fm = FileManager.default
        directory = fm.temporaryDirectory.appendingPathComponent("studio-proof-\(id.uuidString)", isDirectory: true)
        url = directory.appendingPathComponent("screen-edited.mp4")
        try fm.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            try fm.copyItem(at: renderedMovie, to: url)
        } catch {
            try? fm.removeItem(at: directory)
            throw error
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }
}

@MainActor
private final class StudioMovieProofPlayback: ObservableObject {
    let player = AVPlayer()
    @Published var message: String?
    @Published var saving = false
    @Published var playable = false
}

struct StudioMovieProofView: View {
    let proof: StudioMovieProof
    let sessionDir: URL
    @Environment(\.dismiss) private var dismiss
    @StateObject private var playback = StudioMovieProofPlayback()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("成片审阅").font(.headline)
            Text("正在检查本次导出的 MP4。保存副本会保留当前看到的画面和声音。")
                .font(.callout).foregroundStyle(.secondary)
            VideoPlayer(player: playback.player)
                .frame(minWidth: 510, minHeight: 285)
            if let message = playback.message { Text(message).textSelection(.enabled) }
            HStack {
                Spacer()
                Button("保存这版的副本…") { saveCopy() }.disabled(!playback.playable || playback.saving)
                Button("返回剪辑") { dismiss() }.keyboardShortcut(.cancelAction).disabled(playback.saving)
            }
        }
        .padding(18)
        .interactiveDismissDisabled(playback.saving)
        .onReceive(NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime)) { notification in
            guard let item = notification.object as? AVPlayerItem, item === playback.player.currentItem else { return }
            playback.playable = false
            playback.message = item.error?.localizedDescription ?? "成片播放中断，请返回剪辑检查。"
        }
        .task(id: proof.id) {
            playback.playable = false
            playback.message = nil
            do {
                guard try await proof.containsPlayableVideo() else {
                    throw CaptureBridgeError.processFailed("无法播放本次导出的成片。")
                }
                try Task.checkCancellation()
                playback.player.replaceCurrentItem(with: AVPlayerItem(url: proof.url))
                playback.playable = true
            } catch is CancellationError {
                return
            } catch { playback.message = error.localizedDescription }
        }
        .onDisappear { playback.player.pause(); playback.player.replaceCurrentItem(with: nil) }
    }

    private func saveCopy() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.mpeg4Movie]
        panel.nameFieldStringValue = "\(sessionDir.lastPathComponent)-edited.mp4"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        playback.saving = true
        Task {
            defer { playback.saving = false }
            do {
                try await StudioMovieExport.copyMovie(proof.url, to: destination, sessionDir: sessionDir)
                playback.message = "已保存：\(destination.lastPathComponent)"
            } catch { playback.message = error.localizedDescription }
        }
    }
}
