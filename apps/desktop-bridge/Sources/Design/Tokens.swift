import AppKit
import SwiftUI

/// vzrmcp design system — Field Unit / Dot-Matrix tokens.
///
/// Matches the dot-matrix Bond box app icon and Vamp Assistant's hardware aesthetic:
/// - Warm stone Light mode (#E8E7E3 / #F6F5F2), black-edition Dark mode (#111111 / #1B1B1D).
/// - Always-dark recessed LCD readouts (#09090B / #141416).
/// - Crisp 0.75pt hairlines, uppercase monospaced silkscreen labels, and dot-matrix marks.
/// - Single signature crimson beacon (#D71921 / #FF3B30) matching the Bond box lock dot.
/// - Zero idle animation timers (0.0% idle CPU).
enum VZ {

    // MARK: Adaptive Palette (Field Unit)
    enum Palette {
        private static func dynamic(light: UInt32, lightAlpha: CGFloat = 1, dark: UInt32, darkAlpha: CGFloat = 1) -> Color {
            Color(nsColor: NSColor(name: nil) { appearance in
                let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
                let hex = isDark ? dark : light
                let alpha = isDark ? darkAlpha : lightAlpha
                return NSColor(
                    srgbRed: CGFloat((hex >> 16) & 0xFF) / 255.0,
                    green: CGFloat((hex >> 8) & 0xFF) / 255.0,
                    blue: CGFloat(hex & 0xFF) / 255.0,
                    alpha: alpha
                )
            })
        }

        /// Main scrollable canvas background.
        static let ground = dynamic(light: 0xE8E7E3, dark: 0x111111)
        /// Primary hardware module card face.
        static let card = dynamic(light: 0xF6F5F2, dark: 0x1B1B1D)
        /// Subtle recessed slot / row surface inside a card.
        static let inset = dynamic(light: 0xE2E0DA, dark: 0x121214)
        /// Subtle hairline border separating modules.
        static let hairline = dynamic(light: 0x151515, lightAlpha: 0.11, dark: 0xFFFFFF, darkAlpha: 0.10)
        /// Stronger hairline for dotted rules and active controls.
        static let hairlineStrong = dynamic(light: 0x151515, lightAlpha: 0.22, dark: 0xFFFFFF, darkAlpha: 0.18)

        /// Primary, secondary, and silkscreen ink tiers.
        static let ink = dynamic(light: 0x151515, dark: 0xEDEDED)
        static let inkSecondary = dynamic(light: 0x52514C, dark: 0xA09F9A)
        static let inkTertiary = dynamic(light: 0x71706A, dark: 0x7B7A76)

        /// Signature Bond-box lock crimson dot.
        static let beacon = dynamic(light: 0xD71921, dark: 0xFF3B30)
        /// Hardware LED indicators.
        static let ledGreen = dynamic(light: 0x1F9D45, dark: 0x2DB84C)
        static let ledAmber = dynamic(light: 0xC97A00, dark: 0xF59E0B)
        static let ledInfo = dynamic(light: 0x2563EB, dark: 0x60A5FA)
        static let ledOff = dynamic(light: 0xC4C2BC, dark: 0x38383C)

        /// Always-dark recessed LCD display.
        static let lcdBg = dynamic(light: 0x141416, dark: 0x09090B)
        static let lcdRim = dynamic(light: 0x000000, lightAlpha: 0.28, dark: 0xFFFFFF, darkAlpha: 0.12)
        static let lcdInk = Color(sRGB: 0xF2 / 255.0, green: 0xF2 / 255.0, blue: 0xF0 / 255.0, opacity: 1.0)
        static let lcdDim = Color(sRGB: 0x8E / 255.0, green: 0x8E / 255.0, blue: 0x93 / 255.0, opacity: 1.0)
        static let lcdDotOff = Color(sRGB: 0x30 / 255.0, green: 0x30 / 255.0, blue: 0x34 / 255.0, opacity: 1.0)
    }

    // MARK: Spacing (4pt grid)
    enum Space {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let sm: CGFloat = 8
        static let md: CGFloat = 12
        static let lg: CGFloat = 16
        static let xl: CGFloat = 20
        static let xxl: CGFloat = 32
    }

    // MARK: Corner radius
    enum Radius {
        /// Fields, code blocks, small chips.
        static let control: CGFloat = 8
        /// Cards, banners, LCD panels.
        static let card: CGFloat = 12
        /// Device bezel.
        static let device: CGFloat = 28
    }

    // MARK: Layout
    enum Layout {
        static let pageWidth: CGFloat = 920
        static let sidebarMin: CGFloat = 188
        static let sidebarIdeal: CGFloat = 212
        static let sidebarMax: CGFloat = 248
        static let inspectorWidth: CGFloat = 260
        static let popoverWidth: CGFloat = 316
        static let windowMinWidth: CGFloat = 760
        static let windowMinHeight: CGFloat = 540
        static let qrSize: CGFloat = 152
    }

    // MARK: Typography
    enum Font {
        static let pageTitle = SwiftUI.Font.title2.weight(.semibold)
        static let cardTitle = SwiftUI.Font.headline
        static let body = SwiftUI.Font.body
        static let secondary = SwiftUI.Font.callout
        static let caption = SwiftUI.Font.caption
        static let label = SwiftUI.Font.system(size: 10.5, weight: .semibold, design: .monospaced)
        static let silkscreen = SwiftUI.Font.system(size: 10, weight: .semibold, design: .monospaced)
        static let metric = SwiftUI.Font.system(size: 20, weight: .semibold, design: .monospaced)
        static let mono = SwiftUI.Font.system(.callout, design: .monospaced)
        static let monoSmall = SwiftUI.Font.system(.caption, design: .monospaced)
    }

    // MARK: Motion
    enum Motion {
        static let quick = Animation.easeOut(duration: 0.16)
        static let standard = Animation.easeOut(duration: 0.22)
    }

    // MARK: Surfaces (aliases onto adaptive Field Unit palette)
    enum Surface {
        static let window = VZ.Palette.ground
        static let field = VZ.Palette.inset
        static let stage = VZ.Palette.ground
        static let separator = VZ.Palette.hairline
    }
}

private extension Color {
    init(sRGB r: Double, green g: Double, blue b: Double, opacity a: Double) {
        self.init(.sRGB, red: r, green: g, blue: b, opacity: a)
    }
}

// MARK: - Unified status vocabulary

enum VZStatus: Equatable {
    case neutral
    case active
    case success
    case info
    case caution
    case danger

    var tint: Color {
        switch self {
        case .neutral: return VZ.Palette.inkTertiary
        case .active: return VZ.Palette.beacon
        case .success: return VZ.Palette.ledGreen
        case .info: return VZ.Palette.ledInfo
        case .caution: return VZ.Palette.ledAmber
        case .danger: return VZ.Palette.beacon
        }
    }

    var symbol: String {
        switch self {
        case .neutral: return "circle"
        case .active: return "circle.fill"
        case .success: return "checkmark.circle.fill"
        case .info: return "info.circle.fill"
        case .caution: return "exclamationmark.triangle.fill"
        case .danger: return "xmark.octagon.fill"
        }
    }
}

extension LinuxVM {
    var status: VZStatus {
        switch state {
        case "running": return .success
        case "starting": return .info
        case "building_image": return .caution
        case "error": return .danger
        default: return .neutral
        }
    }
}

extension RiskLevel {
    var status: VZStatus {
        switch self {
        case .safe: return .success
        case .low: return .info
        case .medium: return .caution
        case .high: return .danger
        }
    }
}

extension ActivityKind {
    var status: VZStatus {
        switch self {
        case .all: return .neutral
        case .policy: return .caution
        case .action: return .info
        case .vm: return .active
        case .system: return .success
        }
    }
}
