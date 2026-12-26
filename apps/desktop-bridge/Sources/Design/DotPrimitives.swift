import SwiftUI

// MARK: - Static Dot-Matrix Bond Box Brand Mark (0.0% Idle CPU)

/// Renders the exact 11×9 Framed Twin-Clasp Bond box dot matrix from the app icon.
struct DotBondMark: View {
    var ink: Color = .white
    var beacon: Color = VZ.Palette.beacon
    var width: CGFloat = 28

    private static let rows: [String] = [
        "...WWWWW...",
        "...W...W...",
        "WWWWWWWWWWW",
        "WWWWWWWWWWW",
        "W.W..R..W.W",
        "W.........W",
        "W.........W",
        "WWWWWWWWWWW",
        "WWWWWWWWWWW",
    ]

    var body: some View {
        let height = width * (9.0 / 11.0)
        Canvas { ctx, size in
            let step = size.width / 11.0
            let wDiam = step * 0.676
            let rDiam = step * 0.797
            for (r, line) in Self.rows.enumerated() {
                let cy = (CGFloat(r) + 0.5) * step
                for (c, ch) in line.enumerated() {
                    let cx = (CGFloat(c) + 0.5) * step
                    switch ch {
                    case "W":
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: cx - wDiam / 2, y: cy - wDiam / 2, width: wDiam, height: wDiam)),
                            with: .color(ink)
                        )
                    case "R":
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: cx - rDiam / 2, y: cy - rDiam / 2, width: rDiam, height: rDiam)),
                            with: .color(beacon)
                        )
                    default:
                        break
                    }
                }
            }
        }
        .frame(width: width, height: height)
        .accessibilityHidden(true)
    }
}

/// Miniature Bond box app icon tile for headers, sidebar, and menu bar popover.
struct DotLogoTile: View {
    var size: CGFloat = 32

    var body: some View {
        let corner = size * 0.224
        RoundedRectangle(cornerRadius: corner, style: .continuous)
            .fill(Color.black)
            .overlay(
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.75)
            )
            .frame(width: size, height: size)
            .overlay {
                DotBondMark(ink: .white, beacon: Color(red: 215/255, green: 25/255, blue: 33/255), width: size * 0.68)
            }
            .accessibilityHidden(true)
    }
}

// MARK: - 7×7 Dot-Matrix Tool Pack Glyphs

struct DotPackGlyph: View {
    let packID: String
    var enabled: Bool = true
    var size: CGFloat = 28

    private var matrix: [String] {
        switch packID {
        case "web":
            return [
                "..WWW..",
                ".W.W.W.",
                "WW.W.WW",
                "WWWRWWW",
                "WW.W.WW",
                ".W.W.W.",
                "..WWW..",
            ]
        case "mac_workspace":
            return [
                "WWW....",
                "WWWWWWW",
                "W.....W",
                "W..R..W",
                "W.....W",
                "W.....W",
                "WWWWWWW",
            ]
        case "linux_vm":
            return [
                ".W.W.W.",
                "WWWWWWW",
                ".W...W.",
                "WW.R.WW",
                ".W...W.",
                "WWWWWWW",
                ".W.W.W.",
            ]
        case "phone":
            return [
                ".WWWWW.",
                ".W...W.",
                ".W.W.W.",
                ".W...W.",
                ".W...W.",
                ".W.R.W.",
                ".WWWWW.",
            ]
        case "memory":
            return [
                ".WW.WW.",
                "W..W..W",
                "W.W.W.W",
                "W..R..W",
                "W.W.W.W",
                ".W...W.",
                "..WWW..",
            ]
        case "dev_git":
            return [
                "..W..W.",
                ".W...W.",
                "W...W..",
                "W..R..W",
                ".W..W..",
                "..W.W..",
                "..W.W..",
            ]
        case "apple_pim":
            return [
                ".W...W.",
                "WWWWWWW",
                "W.....W",
                "W.W.W.W",
                "W..R..W",
                "W.W.W.W",
                "WWWWWWW",
            ]
        case "mac_media":
            return [
                "WWWWWWW",
                "W.....W",
                "W.WW..W",
                "W.WWR.W",
                "W.WW..W",
                "W.....W",
                "WWWWWWW",
            ]
        default:
            return [
                "WWWWWWW",
                "W.....W",
                "W.W.W.W",
                "W..R..W",
                "W.W.W.W",
                "W.....W",
                "WWWWWWW",
            ]
        }
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let activeInk = enabled ? VZ.Palette.ink : VZ.Palette.inkTertiary.opacity(0.65)
        let focal = enabled ? VZ.Palette.beacon : VZ.Palette.ledOff
        let rows = matrix

        Canvas { ctx, bounds in
            let pad: CGFloat = 5
            let inner = min(bounds.width, bounds.height) - pad * 2
            let step = inner / 7.0
            let diam = step * 0.72
            for (r, line) in rows.enumerated() {
                let cy = pad + (CGFloat(r) + 0.5) * step
                for (c, ch) in line.enumerated() {
                    let cx = pad + (CGFloat(c) + 0.5) * step
                    if ch == "W" {
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: cx - diam / 2, y: cy - diam / 2, width: diam, height: diam)),
                            with: .color(activeInk)
                        )
                    } else if ch == "R" {
                        ctx.fill(
                            Path(ellipseIn: CGRect(x: cx - diam * 0.58, y: cy - diam * 0.58, width: diam * 1.16, height: diam * 1.16)),
                            with: .color(focal)
                        )
                    }
                }
            }
        }
        .frame(width: size, height: size)
        .background(shape.fill(VZ.Palette.inset))
        .overlay(shape.strokeBorder(VZ.Palette.hairline, lineWidth: 0.75))
        .accessibilityHidden(true)
    }
}

// MARK: - Hardware LED, Dot Meter, Dotted Rule & Backdrop

struct DotLED: View {
    var color: Color = VZ.Palette.ledGreen
    var lit: Bool = true
    var size: CGFloat = 6

    var body: some View {
        Circle()
            .fill(lit ? color : VZ.Palette.ledOff)
            .frame(width: size, height: size)
            .accessibilityHidden(true)
    }
}

/// Horizontal row of circular dots visualizing capacity / token budget.
struct DotMeter: View {
    let ratio: Double
    var count: Int = 16
    var dotSize: CGFloat = 6
    var spacing: CGFloat = 5
    var onDark: Bool = false

    private var litCount: Int {
        let clamped = min(max(ratio, 0), 1)
        if clamped == 0 { return 0 }
        return max(1, Int((clamped * Double(count)).rounded()))
    }

    var body: some View {
        HStack(spacing: spacing) {
            ForEach(0..<count, id: \.self) { index in
                Circle()
                    .fill(dotColor(for: index))
                    .frame(width: dotSize, height: dotSize)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Context budget meter")
        .accessibilityValue("\(Int((min(max(ratio, 0), 1) * 100).rounded())) percent")
    }

    private func dotColor(for index: Int) -> Color {
        guard index < litCount else {
            return onDark ? VZ.Palette.lcdDotOff : VZ.Palette.ledOff
        }
        let warnStart = Int(Double(count) * 0.75)
        if index >= warnStart {
            return VZ.Palette.beacon
        }
        if index == litCount - 1 && litCount >= count / 2 {
            return VZ.Palette.ledAmber
        }
        return onDark ? VZ.Palette.lcdInk : VZ.Palette.ink
    }
}

/// Crisp 1-row dotted hairline separator drawn statically in Canvas.
struct DotRule: View {
    var color: Color = VZ.Palette.hairlineStrong
    var dotSize: CGFloat = 1.5
    var spacing: CGFloat = 6

    var body: some View {
        Canvas { ctx, size in
            let y = (size.height - dotSize) / 2
            var x: CGFloat = 0
            while x + dotSize <= size.width {
                ctx.fill(
                    Path(ellipseIn: CGRect(x: x, y: y, width: dotSize, height: dotSize)),
                    with: .color(color)
                )
                x += spacing
            }
        }
        .frame(height: 2)
        .accessibilityHidden(true)
    }
}

/// Subtle static dot-matrix texture for hero LCD panels & QR staging.
struct DotMatrixBackdrop: View {
    var color: Color = Color.white.opacity(0.06)
    var pitch: CGFloat = 12
    var dotSize: CGFloat = 1.4

    var body: some View {
        Canvas { ctx, size in
            var y = pitch / 2
            while y < size.height {
                var x = pitch / 2
                while x < size.width {
                    ctx.fill(
                        Path(ellipseIn: CGRect(x: x - dotSize / 2, y: y - dotSize / 2, width: dotSize, height: dotSize)),
                        with: .color(color)
                    )
                    x += pitch
                }
                y += pitch
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Silkscreen Labels & Hardware Containers

/// Tracked uppercase monospaced chassis label ("Field Print").
struct FieldPrint: View {
    let text: String
    var color: Color = VZ.Palette.inkTertiary
    var size: CGFloat = 10

    var body: some View {
        Text(verbatim: text.uppercased())
            .font(.system(size: size, weight: .semibold, design: .monospaced))
            .tracking(1.1)
            .foregroundStyle(color)
            .lineLimit(1)
    }
}

/// Field Unit hardware module card.
struct DotCard<Content: View, Trailing: View>: View {
    let title: String?
    var subtitle: String? = nil
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    init(
        _ title: String? = nil,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            if let title {
                HStack(alignment: .firstTextBaseline, spacing: VZ.Space.sm) {
                    FieldPrint(text: title, color: VZ.Palette.inkSecondary)
                    if let subtitle {
                        Text(verbatim: subtitle)
                            .font(VZ.Font.caption)
                            .foregroundStyle(VZ.Palette.inkTertiary)
                    }
                    Spacer()
                    trailing
                }
                .padding(.horizontal, VZ.Space.lg)
                .padding(.top, VZ.Space.md)
                .padding(.bottom, VZ.Space.sm)

                DotRule(color: VZ.Palette.hairlineStrong)
                    .padding(.horizontal, VZ.Space.lg)
            }

            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(VZ.Space.lg)
        }
        .background(shape.fill(VZ.Palette.card))
        .overlay(shape.strokeBorder(VZ.Palette.hairline, lineWidth: 0.75))
    }
}

extension DotCard where Trailing == EmptyView {
    init(_ title: String? = nil, subtitle: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title, subtitle: subtitle, trailing: { EmptyView() }, content: content)
    }
}

/// Always-dark recessed LCD display panel with subtle static dot-matrix texture.
struct DotLCDPanel<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous)
        content
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VZ.Space.lg)
            .background {
                ZStack {
                    shape.fill(VZ.Palette.lcdBg)
                    DotMatrixBackdrop(color: Color.white.opacity(0.055), pitch: 12, dotSize: 1.3)
                        .clipShape(shape)
                }
            }
            .overlay(shape.strokeBorder(VZ.Palette.lcdRim, lineWidth: 0.75))
    }
}
