import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import Foundation

// MARK: - Editroom Color Grading & Transition Models

enum StudioColorPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case vivid
    case warm
    case cool
    case crisp
    case mono

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "原片"
        case .vivid: return "鲜明"
        case .warm: return "暖调"
        case .cool: return "冷调"
        case .crisp: return "通透"
        case .mono: return "黑白"
        }
    }

    var defaultGrade: StudioClipColorGrade {
        switch self {
        case .none:
            return StudioClipColorGrade()
        case .vivid:
            return StudioClipColorGrade(brightness: 0.02, contrast: 1.15, saturation: 1.28, exposureEV: 0.10, warmth: 0.06)
        case .warm:
            return StudioClipColorGrade(brightness: 0.02, contrast: 1.06, saturation: 1.10, exposureEV: 0.05, warmth: 0.45)
        case .cool:
            return StudioClipColorGrade(brightness: 0.00, contrast: 1.08, saturation: 1.05, exposureEV: 0.00, warmth: -0.45)
        case .crisp:
            return StudioClipColorGrade(brightness: 0.01, contrast: 1.22, saturation: 1.05, exposureEV: 0.15, warmth: -0.05)
        case .mono:
            return StudioClipColorGrade(brightness: 0.00, contrast: 1.18, saturation: 0.00, exposureEV: 0.05, warmth: 0.00)
        }
    }
}

struct StudioClipColorGrade: Codable, Equatable, Hashable, Sendable {
    var brightness: Double = 0.0
    var contrast: Double = 1.0
    var saturation: Double = 1.0
    var exposureEV: Double = 0.0
    var warmth: Double = 0.0

    static let identity = StudioClipColorGrade()

    static let brightnessRange: ClosedRange<Double> = -0.35...0.35
    static let contrastRange: ClosedRange<Double> = 0.60...1.50
    static let saturationRange: ClosedRange<Double> = 0.00...2.00
    static let exposureRange: ClosedRange<Double> = -1.50...1.50
    static let warmthRange: ClosedRange<Double> = -1.00...1.00

    init(
        brightness: Double = 0.0,
        contrast: Double = 1.0,
        saturation: Double = 1.0,
        exposureEV: Double = 0.0,
        warmth: Double = 0.0
    ) {
        self.brightness = Self.clamp(brightness, to: Self.brightnessRange, fallback: 0.0)
        self.contrast = Self.clamp(contrast, to: Self.contrastRange, fallback: 1.0)
        self.saturation = Self.clamp(saturation, to: Self.saturationRange, fallback: 1.0)
        self.exposureEV = Self.clamp(exposureEV, to: Self.exposureRange, fallback: 0.0)
        self.warmth = Self.clamp(warmth, to: Self.warmthRange, fallback: 0.0)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let b = try c.decodeIfPresent(Double.self, forKey: .brightness) ?? 0.0
        let ct = try c.decodeIfPresent(Double.self, forKey: .contrast) ?? 1.0
        let sat = try c.decodeIfPresent(Double.self, forKey: .saturation) ?? 1.0
        let ev = try c.decodeIfPresent(Double.self, forKey: .exposureEV) ?? 0.0
        let w = try c.decodeIfPresent(Double.self, forKey: .warmth) ?? 0.0
        self.init(brightness: b, contrast: ct, saturation: sat, exposureEV: ev, warmth: w)
    }

    var isIdentity: Bool {
        abs(brightness) < 0.001
            && abs(contrast - 1.0) < 0.001
            && abs(saturation - 1.0) < 0.001
            && abs(exposureEV) < 0.001
            && abs(warmth) < 0.001
    }

    var matchedPreset: StudioColorPreset? {
        for preset in StudioColorPreset.allCases {
            if self.approxEquals(preset.defaultGrade) {
                return preset
            }
        }
        return nil
    }

    func clamped() -> StudioClipColorGrade {
        StudioClipColorGrade(
            brightness: brightness,
            contrast: contrast,
            saturation: saturation,
            exposureEV: exposureEV,
            warmth: warmth
        )
    }

    func approxEquals(_ other: StudioClipColorGrade) -> Bool {
        abs(brightness - other.brightness) < 0.002
            && abs(contrast - other.contrast) < 0.002
            && abs(saturation - other.saturation) < 0.002
            && abs(exposureEV - other.exposureEV) < 0.002
            && abs(warmth - other.warmth) < 0.002
    }

    private static func clamp(_ value: Double, to range: ClosedRange<Double>, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return min(range.upperBound, max(range.lowerBound, value))
    }
}

enum StudioClipTransitionKind: String, Codable, CaseIterable, Identifiable, Sendable {
    case none
    case crossDissolve
    case fadeToBlack

    var id: String { rawValue }

    var title: String {
        switch self {
        case .none: return "硬切"
        case .crossDissolve: return "叠化"
        case .fadeToBlack: return "黑场过渡"
        }
    }

    var shortLabel: String {
        switch self {
        case .none: return "切"
        case .crossDissolve: return "叠"
        case .fadeToBlack: return "黑"
        }
    }
}

struct StudioClipTransition: Codable, Equatable, Hashable, Sendable {
    static let minDurationMs = 150
    static let maxDurationMs = 1000
    static let defaultDurationMs = 300

    var kind: StudioClipTransitionKind = .none
    var durationMs: Int = defaultDurationMs

    static let none = StudioClipTransition(kind: .none, durationMs: 0)

    init(kind: StudioClipTransitionKind = .none, durationMs: Int = defaultDurationMs) {
        self.kind = kind
        if kind == .none {
            self.durationMs = 0
        } else {
            self.durationMs = min(Self.maxDurationMs, max(Self.minDurationMs, durationMs))
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try c.decodeIfPresent(StudioClipTransitionKind.self, forKey: .kind) ?? .none
        let dur = try c.decodeIfPresent(Int.self, forKey: .durationMs) ?? Self.defaultDurationMs
        self.init(kind: kind, durationMs: dur)
    }

    var isNone: Bool {
        kind == .none || durationMs <= 0
    }
}

// MARK: - CoreImage Color Grading & Compositing Helpers

enum StudioClipColorFilter {
    static func apply(grade: StudioClipColorGrade, to inputImage: CIImage) -> CIImage {
        let clamped = grade.clamped()
        guard !clamped.isIdentity else { return inputImage }

        let targetExtent = inputImage.extent
        var current = inputImage

        if abs(clamped.exposureEV) >= 0.001,
           let exposure = CIFilter(name: "CIExposureAdjust") {
            exposure.setValue(current, forKey: kCIInputImageKey)
            exposure.setValue(clamped.exposureEV, forKey: kCIInputEVKey)
            if let out = exposure.outputImage {
                current = out.cropped(to: targetExtent)
            }
        }

        if abs(clamped.warmth) >= 0.001,
           let tempTint = CIFilter(name: "CITemperatureAndTint") {
            // Shifting inputNeutral above 6500K while targeting 6500K makes the image warmer (+R, -B).
            let sourceKelvin = 6500.0 + clamped.warmth * 2200.0
            tempTint.setValue(current, forKey: kCIInputImageKey)
            tempTint.setValue(CIVector(x: sourceKelvin, y: 0), forKey: "inputNeutral")
            tempTint.setValue(CIVector(x: 6500, y: 0), forKey: "inputTargetNeutral")
            if let out = tempTint.outputImage {
                current = out.cropped(to: targetExtent)
            }
        }

        if (abs(clamped.brightness) >= 0.001
            || abs(clamped.contrast - 1.0) >= 0.001
            || abs(clamped.saturation - 1.0) >= 0.001),
           let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(current, forKey: kCIInputImageKey)
            controls.setValue(clamped.brightness, forKey: kCIInputBrightnessKey)
            controls.setValue(clamped.contrast, forKey: kCIInputContrastKey)
            controls.setValue(clamped.saturation, forKey: kCIInputSaturationKey)
            if let out = controls.outputImage {
                current = out.cropped(to: targetExtent)
            }
        }

        return current
    }

    static func blendDissolve(from: CIImage, to: CIImage, progress: Double) -> CIImage {
        let t = min(1.0, max(0.0, progress))
        if let filter = CIFilter(name: "CIDissolveTransition") {
            filter.setValue(from, forKey: kCIInputImageKey)
            filter.setValue(to, forKey: kCIInputTargetImageKey)
            filter.setValue(t, forKey: kCIInputTimeKey)
            if let out = filter.outputImage {
                return out.cropped(to: from.extent)
            }
        }
        return t >= 0.5 ? to : from
    }

    static func fadeAgainstBlack(image: CIImage, visibility: Double) -> CIImage {
        let alpha = min(1.0, max(0.0, visibility))
        let extent = image.extent
        let black = CIImage(color: .black).cropped(to: extent)
        if alpha <= 0.001 {
            return black
        }
        if alpha >= 0.999 {
            return image
        }
        if let matrix = CIFilter(name: "CIColorMatrix") {
            matrix.setValue(image, forKey: kCIInputImageKey)
            matrix.setValue(CIVector(x: alpha, y: 0, z: 0, w: 0), forKey: "inputRVector")
            matrix.setValue(CIVector(x: 0, y: alpha, z: 0, w: 0), forKey: "inputGVector")
            matrix.setValue(CIVector(x: 0, y: 0, z: alpha, w: 0), forKey: "inputBVector")
            matrix.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
            if let scaled = matrix.outputImage?.cropped(to: extent) {
                return scaled
            }
        }
        return image
    }

    static func orientAndFit(_ image: CIImage, preferredTransform: CGAffineTransform, renderSize: CGSize) -> CIImage {
        var working = image
        if !preferredTransform.isIdentity {
            let flipY = CGAffineTransform(scaleX: 1, y: -1)
            let ciTransform = flipY.concatenating(preferredTransform).concatenating(flipY)
            working = working.transformed(by: ciTransform)
        }
        let extent = working.extent
        if extent.origin.x != 0 || extent.origin.y != 0 {
            working = working.transformed(by: CGAffineTransform(translationX: -extent.origin.x, y: -extent.origin.y))
        }
        let w = working.extent.width
        let h = working.extent.height
        guard w > 0, h > 0, renderSize.width > 0, renderSize.height > 0 else {
            return working
        }
        if abs(w - renderSize.width) > 0.5 || abs(h - renderSize.height) > 0.5 {
            let scale = min(renderSize.width / w, renderSize.height / h)
            let scaledW = w * scale
            let scaledH = h * scale
            let tx = (renderSize.width - scaledW) * 0.5
            let ty = (renderSize.height - scaledH) * 0.5
            working = working.transformed(
                by: CGAffineTransform(scaleX: scale, y: scale)
                    .concatenating(CGAffineTransform(translationX: tx, y: ty))
            )
            let targetRect = CGRect(origin: .zero, size: renderSize)
            let backdrop = CIImage(color: .black).cropped(to: targetRect)
            return working.composited(over: backdrop).cropped(to: targetRect)
        }
        return working.cropped(to: CGRect(origin: .zero, size: renderSize))
    }
}

// MARK: - Custom AVVideoCompositing (Shared Across Preview & Export)

enum StudioClipTransitionPhase: Sendable {
    case none
    case crossDissolve
    case fadeOutToBlack
    case fadeInFromBlack
}

final class StudioClipCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol, @unchecked Sendable {
    let timeRange: CMTimeRange
    let enablePostProcessing: Bool = false
    let containsTweening: Bool
    let requiredSourceTrackIDs: [NSValue]?
    let passthroughTrackID: CMPersistentTrackID

    let primaryTrackID: CMPersistentTrackID
    let primaryColorGrade: StudioClipColorGrade
    let primaryTransform: CGAffineTransform

    let secondaryTrackID: CMPersistentTrackID?
    let secondaryColorGrade: StudioClipColorGrade?
    let secondaryTransform: CGAffineTransform

    let transitionPhase: StudioClipTransitionPhase
    let transitionWindow: CMTimeRange?
    let renderSize: CGSize

    init(
        timeRange: CMTimeRange,
        primaryTrackID: CMPersistentTrackID,
        primaryColorGrade: StudioClipColorGrade,
        primaryTransform: CGAffineTransform,
        secondaryTrackID: CMPersistentTrackID? = nil,
        secondaryColorGrade: StudioClipColorGrade? = nil,
        secondaryTransform: CGAffineTransform = .identity,
        transitionPhase: StudioClipTransitionPhase = .none,
        transitionWindow: CMTimeRange? = nil,
        renderSize: CGSize
    ) {
        self.timeRange = timeRange
        self.primaryTrackID = primaryTrackID
        self.primaryColorGrade = primaryColorGrade
        self.primaryTransform = primaryTransform
        self.secondaryTrackID = secondaryTrackID
        self.secondaryColorGrade = secondaryColorGrade
        self.secondaryTransform = secondaryTransform
        self.transitionPhase = transitionPhase
        self.transitionWindow = transitionWindow
        self.renderSize = renderSize

        var trackIDs: [NSValue] = []
        if primaryTrackID != kCMPersistentTrackID_Invalid {
            trackIDs.append(NSNumber(value: primaryTrackID))
        }
        if let secondaryTrackID, secondaryTrackID != kCMPersistentTrackID_Invalid {
            trackIDs.append(NSNumber(value: secondaryTrackID))
        }
        self.requiredSourceTrackIDs = trackIDs.isEmpty ? nil : trackIDs
        self.containsTweening = transitionPhase != .none || !primaryColorGrade.isIdentity
        // Always composite through our CI pipeline when videoComposition is installed so color grades render uniformly.
        self.passthroughTrackID = kCMPersistentTrackID_Invalid
        super.init()
    }
}

final class StudioClipVideoCompositor: NSObject, AVVideoCompositing, @unchecked Sendable {
    let sourcePixelBufferAttributes: [String: any Sendable]? = [
        kCVPixelBufferPixelFormatTypeKey as String: [
            kCVPixelFormatType_32BGRA,
            kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
        ],
    ]

    let requiredPixelBufferAttributesForRenderContext: [String: any Sendable] = [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
    ]

    private let lock = NSLock()
    private let renderQueue = DispatchQueue(label: "com.agentscreenstudio.clipcompositor", qos: .userInitiated)
    private var renderContext: AVVideoCompositionRenderContext?
    private var cancelEpoch: UInt64 = 0
    private let ciContext: CIContext = {
        let options: [CIContextOption: Any] = [
            .workingColorSpace: CGColorSpaceCreateDeviceRGB(),
            .useSoftwareRenderer: false,
        ]
        return CIContext(options: options)
    }()

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        lock.lock()
        renderContext = newRenderContext
        lock.unlock()
    }

    func cancelAllPendingVideoCompositionRequests() {
        lock.lock()
        cancelEpoch &+= 1
        lock.unlock()
    }

    private func snapshotState() -> (epoch: UInt64, context: AVVideoCompositionRenderContext?) {
        lock.lock()
        defer { lock.unlock() }
        return (cancelEpoch, renderContext)
    }

    private func isCancelled(epoch: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelEpoch != epoch
    }

    func startRequest(_ asyncVideoCompositionRequest: AVAsynchronousVideoCompositionRequest) {
        let state = snapshotState()
        let boxedRequest = SendableCompositionRequestBox(request: asyncVideoCompositionRequest)

        renderQueue.async { [weak self] in
            let request = boxedRequest.request
            guard let self else {
                request.finishCancelledRequest()
                return
            }
            if self.isCancelled(epoch: state.epoch) {
                request.finishCancelledRequest()
                return
            }
            self.processRequest(request, renderContext: state.context)
        }
    }

    private func processRequest(
        _ asyncVideoCompositionRequest: AVAsynchronousVideoCompositionRequest,
        renderContext activeRenderContext: AVVideoCompositionRenderContext?
    ) {
        guard let instruction = asyncVideoCompositionRequest.videoCompositionInstruction as? StudioClipCompositionInstruction else {
            asyncVideoCompositionRequest.finish(with: CaptureBridgeError.processFailed("无效的视频合成指令。"))
            return
        }

        guard let outputBuffer = activeRenderContext?.newPixelBuffer() ?? asyncVideoCompositionRequest.renderContext.newPixelBuffer() else {
            asyncVideoCompositionRequest.finish(with: CaptureBridgeError.processFailed("无法分配合成像素缓冲区。"))
            return
        }

        let targetBounds = CGRect(origin: .zero, size: instruction.renderSize)

        let composedImage: CIImage
        if instruction.primaryTrackID == kCMPersistentTrackID_Invalid {
            composedImage = CIImage(color: .black).cropped(to: targetBounds)
        } else if let primaryBuffer = asyncVideoCompositionRequest.sourceFrame(byTrackID: instruction.primaryTrackID) {
            let orientedPrimary = StudioClipColorFilter.orientAndFit(
                CIImage(cvPixelBuffer: primaryBuffer),
                preferredTransform: instruction.primaryTransform,
                renderSize: instruction.renderSize
            )
            let gradedPrimary = StudioClipColorFilter.apply(grade: instruction.primaryColorGrade, to: orientedPrimary)

            let progress = transitionProgress(
                at: asyncVideoCompositionRequest.compositionTime,
                window: instruction.transitionWindow
            )

            switch instruction.transitionPhase {
            case .none:
                composedImage = gradedPrimary
            case .crossDissolve:
                if let secID = instruction.secondaryTrackID,
                   let secBuffer = asyncVideoCompositionRequest.sourceFrame(byTrackID: secID) {
                    let orientedSecondary = StudioClipColorFilter.orientAndFit(
                        CIImage(cvPixelBuffer: secBuffer),
                        preferredTransform: instruction.secondaryTransform,
                        renderSize: instruction.renderSize
                    )
                    let gradedSecondary = StudioClipColorFilter.apply(
                        grade: instruction.secondaryColorGrade ?? .identity,
                        to: orientedSecondary
                    )
                    composedImage = StudioClipColorFilter.blendDissolve(
                        from: gradedPrimary,
                        to: gradedSecondary,
                        progress: progress
                    )
                } else {
                    composedImage = gradedPrimary
                }
            case .fadeOutToBlack:
                composedImage = StudioClipColorFilter.fadeAgainstBlack(
                    image: gradedPrimary,
                    visibility: 1.0 - progress
                )
            case .fadeInFromBlack:
                composedImage = StudioClipColorFilter.fadeAgainstBlack(
                    image: gradedPrimary,
                    visibility: progress
                )
            }
        } else {
            composedImage = CIImage(color: .black).cropped(to: targetBounds)
        }

        ciContext.render(
            composedImage,
            to: outputBuffer,
            bounds: targetBounds,
            colorSpace: CGColorSpaceCreateDeviceRGB()
        )
        asyncVideoCompositionRequest.finish(withComposedVideoFrame: outputBuffer)
    }

    private func transitionProgress(at time: CMTime, window: CMTimeRange?) -> Double {
        guard let window, window.duration.seconds > 0 else { return 0 }
        let raw = (time.seconds - window.start.seconds) / window.duration.seconds
        return min(1.0, max(0.0, raw))
    }
}

private final class SendableCompositionRequestBox: @unchecked Sendable {
    let request: AVAsynchronousVideoCompositionRequest

    init(request: AVAsynchronousVideoCompositionRequest) {
        self.request = request
    }
}
