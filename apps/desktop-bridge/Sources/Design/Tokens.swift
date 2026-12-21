import SwiftUI

/// vzrmcp design system — tokens.
///
/// Principles
/// 1. Native first: system fonts, semantic system colors, standard controls. No hardcoded hex.
/// 2. One vocabulary: every status (VM, risk, activity, device) maps to `VZStatus`.
/// 3. Spacing on a 4pt grid; radii from a short scale; one reading width.
/// 4. Calm by default: color is reserved for state and the single primary action.
enum VZ {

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
        static let control: CGFloat = 6
        /// Cards, banners, viewports.
        static let card: CGFloat = 10
        /// Device bezel.
        static let device: CGFloat = 28
    }

    // MARK: Layout
    enum Layout {
        /// Max readable width for page content.
        static let pageWidth: CGFloat = 960
        static let sidebarMin: CGFloat = 180
        static let sidebarIdeal: CGFloat = 205
        static let sidebarMax: CGFloat = 240
        static let inspectorWidth: CGFloat = 260
        static let popoverWidth: CGFloat = 310
        static let windowMinWidth: CGFloat = 740
        static let windowMinHeight: CGFloat = 520
        static let qrSize: CGFloat = 152
    }

    // MARK: Typography (semantic text styles only → Dynamic Type friendly)
    enum Font {
        static let pageTitle = SwiftUI.Font.title2.weight(.semibold)
        static let cardTitle = SwiftUI.Font.headline
        static let body = SwiftUI.Font.body
        static let secondary = SwiftUI.Font.callout
        static let caption = SwiftUI.Font.caption
        static let label = SwiftUI.Font.caption.weight(.medium)
        static let mono = SwiftUI.Font.system(.callout, design: .monospaced)
        static let monoSmall = SwiftUI.Font.system(.caption, design: .monospaced)
    }

    // MARK: Motion
    enum Motion {
        static let quick = Animation.easeOut(duration: 0.18)
        static let standard = Animation.easeOut(duration: 0.25)
    }

    // MARK: Surfaces (semantic system colors)
    enum Surface {
        static let window = Color(nsColor: .windowBackgroundColor)
        static let field = Color(nsColor: .controlBackgroundColor)
        static let stage = Color(nsColor: .underPageBackgroundColor)
        static let separator = Color(nsColor: .separatorColor)
    }
}

// MARK: - Unified status vocabulary

/// Every state in the app (VM, risk, activity, connectivity) resolves to one of these,
/// so the same meaning always has the same color and symbol.
enum VZStatus: Equatable {
    case neutral
    case active
    case success
    case info
    case caution
    case danger

    var tint: Color {
        switch self {
        case .neutral: return .secondary
        case .active: return .accentColor
        case .success: return .green
        case .info: return .blue
        case .caution: return .orange
        case .danger: return .red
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
