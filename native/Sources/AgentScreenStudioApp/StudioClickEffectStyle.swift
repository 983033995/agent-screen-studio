import Foundation

enum StudioClickEffectStyle: String, CaseIterable, Identifiable, Codable, Sendable {
    case ring
    case ripple
    case spotlight
    case crosshair
    case press
    case refract
    case focus
    case shutter
    case spark

    static let studioPresets: [Self] = [.press, .refract, .focus, .shutter, .spark]

    var id: String { rawValue }

    var title: String {
        switch self {
        case .ring:
            return "点击光环"
        case .ripple:
            return "双环波纹"
        case .spotlight:
            return "柔光聚点"
        case .crosshair:
            return "十字准星"
        case .press:
            return "轻触"
        case .refract:
            return "折光"
        case .focus:
            return "聚焦"
        case .shutter:
            return "快门角标"
        case .spark:
            return "微光星芒"
        }
    }
}
