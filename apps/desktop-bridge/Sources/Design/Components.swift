import SwiftUI

// MARK: - Page container

/// Standard scrolling page: consistent padding, reading width and background.
struct VZPage<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: VZ.Space.xl) {
                content
            }
            .padding(VZ.Space.xl)
            .frame(maxWidth: VZ.Layout.pageWidth, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(VZ.Surface.window)
    }
}

// MARK: - Card

/// Titled grouped surface (wraps native GroupBox so it follows system appearance).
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
        GroupBox {
            content
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(VZ.Space.xs)
        } label: {
            if let title {
                HStack {
                    Text(title).font(VZ.Font.cardTitle)
                    Spacer()
                    trailing
                }
            }
        }
    }
}

extension VZCard where Trailing == EmptyView {
    init(_ title: String? = nil, @ViewBuilder content: () -> Content) {
        self.init(title, trailing: { EmptyView() }, content: content)
    }
}

// MARK: - Status badge

struct StatusBadge: View {
    let text: String
    let tint: Color

    init(text: String, tint: Color) {
        self.text = text
        self.tint = tint
    }

    init(text: String, status: VZStatus) {
        self.text = text
        self.tint = status.tint
    }

    var body: some View {
        HStack(spacing: VZ.Space.xs + 1) {
            Circle().fill(tint).frame(width: 7, height: 7)
            Text(text).font(VZ.Font.label)
        }
        .foregroundStyle(tint == .secondary ? Color.secondary : tint)
        .padding(.horizontal, VZ.Space.sm)
        .padding(.vertical, 3)
        .background(tint.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

// MARK: - Inset field surface

extension View {
    /// Recessed surface used for tokens, endpoints and code.
    func vzInset(padding: CGFloat = VZ.Space.md) -> some View {
        self
            .padding(.horizontal, padding)
            .padding(.vertical, VZ.Space.sm - 1)
            .background(VZ.Surface.field, in: RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous)
                    .strokeBorder(VZ.Surface.separator, lineWidth: 1)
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
            Text(label).font(VZ.Font.label).foregroundStyle(.secondary)
            HStack(spacing: VZ.Space.sm) {
                Text(value)
                    .font(VZ.Font.mono)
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

/// Monospaced multi-line block.
struct VZCodeBlock: View {
    let text: String

    var body: some View {
        Text(text)
            .font(VZ.Font.monoSmall)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .vzInset()
    }
}

// MARK: - Banner

/// Inline, non-modal message. Always pairs color with a symbol (not color-only).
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
        HStack(spacing: VZ.Space.md) {
            Image(systemName: status.symbol)
                .font(.title3)
                .foregroundStyle(status.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(VZ.Font.cardTitle)
                if let message {
                    Text(message).font(VZ.Font.secondary).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: VZ.Space.sm)
            actions
        }
        .padding(.horizontal, VZ.Space.lg)
        .padding(.vertical, VZ.Space.md)
        .background(status.tint.opacity(0.10), in: RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous))
        .accessibilityElement(children: .contain)
    }
}

// MARK: - Toast

struct VZToast: View {
    let message: String?

    var body: some View {
        if let message {
            Text(message)
                .font(VZ.Font.secondary.weight(.medium))
                .padding(.horizontal, VZ.Space.lg - 2)
                .padding(.vertical, VZ.Space.sm)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(VZ.Surface.separator, lineWidth: 0.75))
                .shadow(color: .black.opacity(0.14), radius: 8, x: 0, y: 3)
                .padding(.bottom, VZ.Space.lg)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .allowsHitTesting(false)
                .accessibilityAddTraits(.updatesFrequently)
        }
    }
}

// MARK: - Key/value & dividers

struct VZKeyValue: View {
    let key: String
    let value: String

    var body: some View {
        LabeledContent(key) {
            Text(verbatim: value).foregroundStyle(.secondary).textSelection(.enabled)
        }
        .font(VZ.Font.secondary)
    }
}

/// Small icon-only toolbar-style button with mandatory accessibility label.
struct VZIconButton: View {
    let title: String
    let symbol: String
    let action: () -> Void

    var body: some View {
        Button(title, systemImage: symbol, action: action)
            .labelStyle(.iconOnly)
            .buttonStyle(.borderless)
            .help(title)
    }
}
