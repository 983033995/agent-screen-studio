import AppKit
import Foundation
import ImageIO
import SwiftUI

enum StudioCameraPreviewCLIContract {
    static let previewDirectoryArgument = "--camera-preview-dir"
}

/// Reads only the latest bounded preview image from one private, per-recording
/// directory. No camera session is created by the desktop app.
@MainActor
final class StudioCameraLivePreviewFeed: ObservableObject {
    static let latestImageName = "latest.jpg"
    static let maximumFrameAge: TimeInterval = 1.5

    @Published private(set) var image: NSImage?
    @Published private(set) var status = "等待摄像头画面…"
    @Published private(set) var isActive = false
    @Published private(set) var isDisabled = false

    private(set) var directoryURL: URL?
    private var timer: Timer?
    private var lastModified: Date?
    private var interruptionMessage: String?
    private var awaitingPostInterruptionFrame = false
    private var blockedFrameModified: Date?

    func start() throws -> URL {
        stop()
        let directory = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("AgentScreenStudio-camera-preview-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: false,
            attributes: [.posixPermissions: 0o700]
        )
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        directoryURL = directory
        isActive = true
        isDisabled = false
        interruptionMessage = nil
        awaitingPostInterruptionFrame = false
        blockedFrameModified = nil
        image = nil
        status = "正在连接摄像头…"
        lastModified = nil
        timer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.pollLatestFrame() }
        }
        return directory
    }

    func pollLatestFrame() {
        guard isActive, !isDisabled, let directoryURL else { return }
        if let interruptionMessage {
            image = nil
            status = interruptionMessage
            return
        }
        let fileURL = directoryURL.appendingPathComponent(Self.latestImageName)
        let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: fileURL.path),
              let modified = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber, size.intValue > 0, size.intValue <= 512 * 1024,
              (attributes[.type] as? FileAttributeType) == .typeRegular,
              values?.isRegularFile == true, values?.isSymbolicLink == false else {
            if image != nil {
                image = nil
                status = interruptionMessage ?? "等待摄像头画面…"
            }
            return
        }

        if awaitingPostInterruptionFrame {
            guard modified != blockedFrameModified else {
                image = nil
                status = "等待恢复后的摄像头新画面…"
                return
            }
            awaitingPostInterruptionFrame = false
            blockedFrameModified = nil
        }

        guard Date().timeIntervalSince(modified) <= Self.maximumFrameAge else {
            image = nil
            status = interruptionMessage ?? "摄像头画面未更新"
            lastModified = modified
            return
        }
        guard lastModified != modified else { return }

        do {
            let data = try Data(contentsOf: fileURL, options: [.mappedIfSafe])
            guard data.count <= 512 * 1024,
                  let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let cgImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
                image = nil
                status = "摄像头预览帧无法解码"
                return
            }
            image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
            interruptionMessage = nil
            status = "摄像头实时画面"
            lastModified = modified
        } catch {
            // The producer atomically replaces the latest JPEG. A read that races
            // replacement is retried next tick rather than showing an old image.
            image = nil
            status = "等待下一帧摄像头画面…"
        }
    }

    func receiveCameraWarning(_ message: String, interrupted: Bool) {
        if interrupted {
            interruptionMessage = message
            awaitingPostInterruptionFrame = false
            blockedFrameModified = nil
            image = nil
            status = message
            return
        }
        guard !isDisabled else { return }
        interruptionMessage = nil
        let frameURL = directoryURL?.appendingPathComponent(Self.latestImageName)
        blockedFrameModified = frameURL.flatMap {
            (try? FileManager.default.attributesOfItem(atPath: $0.path))?[.modificationDate] as? Date
        }
        awaitingPostInterruptionFrame = true
        status = message
        pollLatestFrame()
    }

    func receivePreviewWarning(_ message: String) {
        isDisabled = true
        image = nil
        status = message
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        isActive = false
        isDisabled = false
        image = nil
        status = "摄像头预览已停止"
        lastModified = nil
        interruptionMessage = nil
        awaitingPostInterruptionFrame = false
        blockedFrameModified = nil
        if let directoryURL {
            try? FileManager.default.removeItem(at: directoryURL)
        }
        directoryURL = nil
    }
}

/// Separate, identifiable utility panel. ScreenCaptureKit can exclude this one
/// window while continuing to record the rest of the display.
@MainActor
final class StudioCameraLivePreviewWindow {
    static let title = "Agent Screen Studio Camera Preview"
    static let identifier = NSUserInterfaceItemIdentifier("com.agentscreenstudio.camera-preview")

    let panel: NSPanel

    init(feed: StudioCameraLivePreviewFeed, layout: @escaping () -> StudioWebcamLayout) {
        panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 300),
            styleMask: [.titled, .utilityWindow, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = Self.title
        panel.identifier = Self.identifier
        panel.titleVisibility = .hidden
        panel.sharingType = .readOnly
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.contentView = NSHostingView(rootView: StudioCameraLivePreviewPanelView(feed: feed, layout: layout))
    }

    func showBeforeCaptureStarts() {
        if let screen = NSScreen.main {
            panel.setFrameOrigin(NSPoint(x: screen.visibleFrame.minX + 24, y: screen.visibleFrame.minY + 24))
        }
        panel.orderFrontRegardless()
    }

    func hide() {
        panel.orderOut(nil)
    }

    var isVisible: Bool { panel.isVisible }
}

private struct StudioCameraLivePreviewPanelView: View {
    @ObservedObject var feed: StudioCameraLivePreviewFeed
    let layout: () -> StudioWebcamLayout

    var body: some View {
        VStack(spacing: 9) {
            ZStack {
                Color.black
                if let image = feed.image {
                    if layout().shape == .circle {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFill()
                            .frame(width: 244, height: 244)
                            .clipShape(Circle())
                    } else {
                        Image(nsImage: image)
                            .resizable()
                            .scaledToFit()
                            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                            .padding(8)
                    }
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "video.slash")
                            .font(.system(size: 30))
                        Text(feed.status)
                            .font(.system(size: 12, weight: .medium))
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                    }
                    .foregroundStyle(.white.opacity(0.86))
                    .padding(16)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()

            Text(feed.status.contains("不会录入") ? feed.status : "预览窗不会录入屏幕录像")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(12)
        .frame(width: 320, height: 300)
        .background(.ultraThickMaterial)
    }
}
