import SwiftUI

// MARK: - Page container

/// Standard scrolling Field Unit page: warm-stone / black-edition ground & crisp spacing.
struct VZPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                content
            }
            .padding(VZ.Space.lg)
            .frame(maxWidth: VZ.Layout.pageWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background {
            ZStack {
                VZ.Palette.ground
                DotMatrixBackdrop(color: VZ.Palette.ink.opacity(0.045), pitch: 18, dotSize: 1.2)
            }
        }
    }
}

// MARK: - Card

/// Titled hardware module surface (delegates to DotCard).
struct VZCard<Content: View, Trailing: View>: View {
    let title: String?
    @ViewBuilder var trailing: Trailing
    @ViewBuilder var content: Content

    init(
        _ title: String? = nil,
        @ViewBuilder trailing: () -> Trailing,
        @ViewBuilder content: () -> Content
    ) {
        self.title = title
        self.trailing = trailing()
        self.content = content()
    }

    var body: some View {
        DotCard(title, trailing: { trailing }) {
            content
        }
    }
}

extension VZCard where Trailing == EmptyView {
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title, trailing: { EmptyView() }, content: content)
    }
}

// MARK: - Status badge (LED + Silkscreen Mono Capsule)

struct StatusBadge: View {
    let text: String
    let tint: Color
    var onDark: Bool = false

    init(text: String, tint: Color, onDark: Bool = false) {
        self.text = text
        self.tint = tint
        self.onDark = onDark
    }

    init(text: String, status: VZStatus, onDark: Bool = false) {
        self.text = text
        self.tint = status.tint
        self.onDark = onDark
    }

    var body: some View {
        let isNeutral = (tint == VZ.Palette.inkTertiary || tint == .secondary)
        let fg: Color = onDark ? (isNeutral ? VZ.Palette.lcdDim : tint) : (isNeutral ? VZ.Palette.inkSecondary : tint)
        let border: Color = onDark ? Color.white.opacity(0.14) : tint.opacity(isNeutral ? 0.22 : 0.30)
        let bg: Color = onDark ? Color.white.opacity(0.06) : tint.opacity(isNeutral ? 0.08 : 0.11)

        HStack(spacing: 6) {
            DotLED(color: isNeutral ? VZ.Palette.ledOff : tint, lit: !isNeutral, size: 6)
            Text(verbatim: text.uppercased())
                .font(VZ.Font.silkscreen)
                .tracking(0.8)
                .foregroundStyle(fg)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(bg, in: Capsule())
        .overlay(Capsule().strokeBorder(border, lineWidth: 0.75))
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Inset field surface

extension View {
    /// Recessed slot surface used for tokens, endpoints, and inputs.
    func vzInset(padding: CGFloat = VZ.Space.md) -> some View {
        self
            .padding(.horizontal, padding)
            .padding(.vertical, VZ.Space.sm - 1)
            .background(VZ.Palette.inset, in: RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous)
                    .strokeBorder(VZ.Palette.hairline, lineWidth: 0.75)
            )
    }
}

/// Labeled value with a copy button (endpoints, commands).
struct VZCopyField: View {
    let label: String
    let value: String
    let onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: VZ.Space.xs) {
            FieldPrint(text: label)
            HStack(spacing: VZ.Space.sm) {
                Text(verbatim: value)
                    .font(VZ.Font.mono)
                    .foregroundStyle(VZ.Palette.ink)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Copy", systemImage: "doc.on.doc", action: onCopy)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .vzInset()
        }
    }
}

/// Recessed dark LCD monospaced multi-line block.
struct VZCodeBlock: View {
    let text: String

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous)
        Text(verbatim: text)
            .font(VZ.Font.monoSmall)
            .foregroundStyle(VZ.Palette.lcdInk)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(VZ.Space.md)
            .background {
                ZStack {
                    shape.fill(VZ.Palette.lcdBg)
                    DotMatrixBackdrop(color: Color.white.opacity(0.04), pitch: 10, dotSize: 1.1)
                        .clipShape(shape)
                }
            }
            .overlay(shape.strokeBorder(VZ.Palette.lcdRim, lineWidth: 0.75))
    }
}

// MARK: - Banner

/// Inline, non-modal hardware alert bar.
struct VZBanner<Actions: View>: View {
    let status: VZStatus
    let title: String
    let message: String?
    @ViewBuilder var actions: Actions

    init(
        status: VZStatus,
        title: String,
        message: String? = nil,
        @ViewBuilder actions: () -> Actions
    ) {
        self.status = status
        self.title = title
        self.message = message
        self.actions = actions()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous)
        HStack(spacing: VZ.Space.md) {
            DotLED(color: status.tint, lit: true, size: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(VZ.Font.cardTitle)
                    .foregroundStyle(VZ.Palette.ink)
                if let message {
                    Text(message)
                        .font(VZ.Font.secondary)
                        .foregroundStyle(VZ.Palette.inkSecondary)
                }
            }
            Spacer(minLength: VZ.Space.sm)
            actions
        }
        .padding(.horizontal, VZ.Space.lg)
        .padding(.vertical, VZ.Space.md)
        .background(status.tint.opacity(0.10), in: shape)
        .overlay(shape.strokeBorder(status.tint.opacity(0.32), lineWidth: 0.75))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Toast

struct VZToast: View {
    let message: String?

    var body: some View {
        if let message {
            HStack(spacing: 8) {
                DotLED(color: VZ.Palette.beacon, lit: true, size: 6)
                Text(verbatim: message.uppercased())
                    .font(VZ.Font.silkscreen)
                    .tracking(0.8)
                    .foregroundStyle(VZ.Palette.lcdInk)
            }
            .padding(.horizontal, VZ.Space.lg)
            .padding(.vertical, VZ.Space.sm + 1)
            .background(VZ.Palette.lcdBg, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.75))
            .shadow(color: .black.opacity(0.24), radius: 10, x: 0, y: 4)
            .padding(.bottom, VZ.Space.lg)
            .transition(.move(edge: .bottom).combined(with: .opacity))
            .allowsHitTesting(false)
            .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

// MARK: - Key/value & icon button

struct VZKeyValue: View {
    let key: String
    let value: String

    var body: some View {
        HStack(spacing: VZ.Space.md) {
            FieldPrint(text: key, color: VZ.Palette.inkTertiary)
            Spacer(minLength: VZ.Space.sm)
            Text(verbatim: value)
                .font(VZ.Font.monoSmall)
                .foregroundStyle(VZ.Palette.ink)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }
}

/// Small icon-only button with comfortable 26×26pt hit target, hover fill, and accessibility label.
struct VZIconButton: View {
    let title: String
    let symbol: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(isHovered ? VZ.Palette.ink : VZ.Palette.inkSecondary)
                .frame(width: 26, height: 26)
                .background(shape.fill(isHovered ? VZ.Palette.hairline : Color.clear))
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(title)
        .accessibilityLabel(title)
    }
}
