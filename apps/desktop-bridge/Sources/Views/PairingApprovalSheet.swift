import SwiftUI

struct PairingApprovalSheet: View {
    let request: PendingPairingRequest
    let packs: [ToolPackInfo]
    let onApprove: ([String]) -> Void
    let onReject: () -> Void
    let onDismissLater: () -> Void

    @State private var selectedPacks: Set<String> = []

    private var availablePackIDs: [String] {
        packs.isEmpty
            ? ["web", "mac_workspace", "linux_vm", "phone", "memory", "dev_git", "apple_pim", "mac_media"]
            : packs.map(\.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VZ.Space.lg) {
            // Header
            HStack(spacing: VZ.Space.md) {
                DotLogoTile(size: 32)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Device Pairing Request")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(VZ.Palette.ink)
                    FieldPrint(
                        text: request.legacyMode ? "Legacy QR · Approval Required" : "Secure QR Handshake · v2",
                        color: VZ.Palette.inkTertiary,
                        size: 9.5
                    )
                }
                Spacer()
                StatusBadge(text: "Pending", status: .caution)
            }

            // 6-digit SAS verification code
            VStack(spacing: VZ.Space.xs) {
                FieldPrint(text: "Verification Code", color: VZ.Palette.inkTertiary, size: 9.5)
                Text(verbatim: request.formattedCode)
                    .font(.system(size: 34, weight: .bold, design: .monospaced))
                    .tracking(2)
                    .foregroundStyle(VZ.Palette.ink)
                    .textSelection(.enabled)
                Text("Confirm this code matches on the requesting device before approving.")
                    .font(VZ.Font.caption)
                    .foregroundStyle(VZ.Palette.inkSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, VZ.Space.lg)
            .padding(.horizontal, VZ.Space.md)
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous)
                        .fill(VZ.Palette.inset)
                    DotMatrixBackdrop(color: VZ.Palette.ink.opacity(0.08), pitch: 12, dotSize: 1.2)
                        .clipShape(RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous))
                }
            }
            .overlay(
                RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous)
                    .strokeBorder(VZ.Palette.hairlineStrong, lineWidth: 0.75)
            )

            // Caller details
            DotCard("Requesting Device") {
                VStack(spacing: VZ.Space.sm) {
                    VZKeyValue(key: "Client", value: request.clientName)
                    if !request.deviceModel.isEmpty {
                        DotRule(color: VZ.Palette.hairline)
                        VZKeyValue(key: "Device", value: request.deviceModel)
                    }
                    if !request.appBundleID.isEmpty {
                        DotRule(color: VZ.Palette.hairline)
                        VZKeyValue(key: "App ID", value: request.appBundleID)
                    }
                    DotRule(color: VZ.Palette.hairline)
                    VZKeyValue(key: "Address", value: request.peerIP.isEmpty ? "Unknown" : request.peerIP)
                }
            }

            // Per-client tool pack scoping
            DotCard("Allowed Tool Packs", subtitle: "\(String(selectedPacks.count)) selected") {
                VStack(spacing: 0) {
                    let items: [(id: String, name: String, desc: String)] = packs.isEmpty
                        ? [
                            ("web", "Web Research", "Search and fetch public pages"),
                            ("mac_workspace", "Mac Workspace", "Shared folders, clipboard, Shortcuts"),
                            ("linux_vm", "Linux Sandbox & Browser", "Container micro-VM and Chromium"),
                            ("phone", "Phone Control", "Observe and automate iPhone screens"),
                            ("memory", "Shared Memory", "Persistent cross-agent memory"),
                            ("dev_git", "Developer & Git", "Git and gated shell commands"),
                            ("apple_pim", "Apple PIM", "Calendar, Reminders, and Notes"),
                            ("mac_media", "Mac Media & Screen", "Screen OCR and media control"),
                        ]
                        : packs.map { ($0.id, $0.name, $0.description) }

                    ForEach(Array(items.enumerated()), id: \.element.id) { index, pack in
                        if index > 0 {
                            DotRule(color: VZ.Palette.hairline)
                                .padding(.vertical, VZ.Space.sm)
                        }
                        Toggle(isOn: Binding(
                            get: { selectedPacks.contains(pack.id) },
                            set: { on in
                                if on {
                                    selectedPacks.insert(pack.id)
                                } else {
                                    selectedPacks.remove(pack.id)
                                }
                            }
                        )) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(pack.name)
                                    .font(VZ.Font.body.weight(.medium))
                                    .foregroundStyle(VZ.Palette.ink)
                                Text(pack.desc)
                                    .font(VZ.Font.caption)
                                    .foregroundStyle(VZ.Palette.inkSecondary)
                                    .lineLimit(1)
                            }
                        }
                        .toggleStyle(.switch)
                        .tint(VZ.Palette.beacon)
                    }
                }
            }

            // Actions
            HStack(spacing: VZ.Space.sm) {
                Button("Review Later", action: onDismissLater)
                    .buttonStyle(.borderless)
                    .foregroundStyle(VZ.Palette.inkSecondary)
                Spacer()
                Button("Reject", role: .destructive, action: onReject)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Approve & Pair") {
                    let ordered = availablePackIDs.filter { selectedPacks.contains($0) }
                    onApprove(ordered)
                }
                .buttonStyle(.borderedProminent)
                .tint(VZ.Palette.ledGreen)
                .disabled(selectedPacks.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(VZ.Space.xl)
        .frame(width: 460)
        .background(VZ.Palette.ground)
        .onAppear {
            if selectedPacks.isEmpty {
                let enabled = packs.filter(\.enabled).map(\.id)
                selectedPacks = Set(enabled.isEmpty ? availablePackIDs : enabled)
            }
        }
    }
}
