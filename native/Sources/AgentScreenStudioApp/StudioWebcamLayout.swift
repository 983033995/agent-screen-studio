import Foundation

enum StudioWebcamPosition: String, Codable, CaseIterable, Identifiable, Sendable {
    case topLeft
    case topRight
    case bottomLeft
    case bottomRight

    var id: String { rawValue }

    var title: String {
        switch self {
        case .topLeft: "左上"
        case .topRight: "右上"
        case .bottomLeft: "左下"
        case .bottomRight: "右下"
        }
    }
}

struct StudioWebcamLayout: Codable, Equatable, Sendable {
    var schemaVersion: Int
    var size: Double
    var cornerRadius: Double
    var position: StudioWebcamPosition

    static let standard = StudioWebcamLayout(
        schemaVersion: 1, size: 0.25, cornerRadius: 0.15, position: .bottomRight
    )

    var normalized: StudioWebcamLayout {
        StudioWebcamLayout(
            schemaVersion: 1,
            size: min(0.50, max(0.12, size.isFinite ? size : 0.25)),
            cornerRadius: min(0.50, max(0, cornerRadius.isFinite ? cornerRadius : 0.15)),
            position: position
        )
    }

    static func load(from sessionDir: URL) -> StudioWebcamLayout? {
        let url = sessionDir.appendingPathComponent("camera-layout.json")
        guard let data = try? Data(contentsOf: url),
              let layout = try? JSONDecoder().decode(StudioWebcamLayout.self, from: data)
        else { return nil }
        return layout.normalized
    }

    func save(to sessionDir: URL) throws {
        let url = sessionDir.appendingPathComponent("camera-layout.json")
        try JSONEncoder().encode(normalized).write(to: url, options: .atomic)
    }
}

struct StudioWebcamDevice: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
}

enum StudioWebcamCaptureSelection {
    static func resolve(
        isProgrammatic: Bool,
        requestedProgrammaticDeviceID: String?,
        guiEnabled: Bool,
        guiSelectedDeviceID: String?
    ) -> String? {
        if isProgrammatic { return requestedProgrammaticDeviceID }
        return guiEnabled ? guiSelectedDeviceID : nil
    }
}
