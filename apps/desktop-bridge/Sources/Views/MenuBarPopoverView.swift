import SwiftUI

/// Native vibrant macOS menu-bar popover (rendered inside MenuBarExtra(.window)).
/// Leaves the background translucent so macOS vibrancy material shines through naturally.
struct MenuBarPopoverView: View {
    let controller: BridgeController
    let vmStore: VMStore
    let approvals: ApprovalStore
    let pairing: PairingStore
    let onOpenMainWindow: (SidebarSection?) -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 10) {
                DotLogoTile(size: 28)
                VStack(alignment: .leading, spacing: 1) {
                    Text("vzrmcp")
                        .font(.headline)
                    HStack(spacing: 5) {
                        DotLED(color: controller.isRunning ? VZ.Palette.ledGreen : VZ.Palette.ledOff, lit: controller.isRunning, size: 5)
                        Text(verbatim: controller.isRunning ? ":\(String(controller.port)) · \(String(controller.toolPacks.totalEnabledTools)) TOOLS" : "STANDBY")
                            .font(VZ.Font.silkscreen)
                            .foregroundStyle(VZ.Palette.inkSecondary)
                    }
                }
                Spacer()
                StatusBadge(
                    text: controller.isRunning ? "On" : "Off",
                    status: controller.isRunning ? .success : .neutral
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            // Pending pairing request callout
            if let pairReq = pairing.pendingRequests.first {
                Divider()
                Button {
                    pairing.activePromptRequest = pairReq
                    onOpenMainWindow(.connect)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "qrcode.viewfinder")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Pairing: \(pairReq.clientName)")
                                .font(.callout.weight(.semibold))
                            Text(verbatim: "Code \(pairReq.formattedCode) · \(pairReq.peerIP)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.orange.opacity(0.12))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            // Pending approval callout (never silently buried!)
            if !approvals.pending.isEmpty {
                Divider()
                Button {
                    onOpenMainWindow(.approvals)
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: "hand.raised.fill")
                            .foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(verbatim: approvals.pending.count == 1 ? "1 Approval Waiting" : "\(String(approvals.pending.count)) Approvals Waiting")
                                .font(.callout.weight(.semibold))
                            Text(approvals.pending.first?.cleanReason ?? "Review in vzrmcp")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 9)
                    .background(Color.orange.opacity(0.10))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            DotRule(color: VZ.Palette.hairlineStrong)
                .padding(.horizontal, 14)

            // Quick switches
            VStack(alignment: .leading, spacing: 10) {
                FieldPrint(text: "Controls", color: VZ.Palette.inkTertiary, size: 9.5)
                HStack {
                    Label("Bridge Server", systemImage: "power")
                        .font(.callout)
                    Spacer()
                    Toggle(
                        "Bridge Server",
                        isOn: Binding(
                            get: { controller.isRunning },
                            set: { $0 ? controller.start() : controller.stop() }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(VZ.Palette.beacon)
                    .controlSize(.small)
                }

                HStack {
                    Label("Mirror Phone", systemImage: "iphone.gen3")
                        .font(.callout)
                    Spacer()
                    Toggle(
                        "Mirror Phone",
                        isOn: Binding(
                            get: { controller.mirrorEnabled },
                            set: { controller.setMirror($0) }
                        )
                    )
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .tint(VZ.Palette.beacon)
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            DotRule(color: VZ.Palette.hairlineStrong)
                .padding(.horizontal, 14)

            // Local VMs section
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    FieldPrint(text: "Virtual Machines", color: VZ.Palette.inkTertiary, size: 9.5)
                    Spacer()
                    Button("Refresh", systemImage: "arrow.clockwise") {
                        Task { await controller.refreshContainerVMs() }
                    }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .help("Refresh VMs")
                }

                if vmStore.containerVMs.isEmpty {
                    Text("No local Apple container VMs found")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.vertical, 6)
                } else {
                    ScrollView {
                        VStack(spacing: 2) {
                            ForEach(vmStore.containerVMs) { vm in
                                ContainerVMRow(
                                    vm: vm,
                                    isBusy: vm.isBusy || vmStore.toggleInFlight == vm.id,
                                    anyToggleInFlight: vmStore.toggleInFlight != nil,
                                    onToggle: { Task { await controller.toggleContainerVM(vm) } }
                                )
                            }
                        }
                    }
                    .frame(maxHeight: 160)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            // Native Footer Actions
            HStack(spacing: 8) {
                Button("Open Window") {
                    onOpenMainWindow(nil)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                Button("Pair…") {
                    onOpenMainWindow(.connect)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                VZIconButton(title: "Settings (⌘,)", symbol: "gearshape", action: onOpenSettings)

                Button("Quit", action: onQuit)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: VZ.Layout.popoverWidth)
        .onAppear { controller.setMenuBarPopoverVisible(true) }
        .onDisappear { controller.setMenuBarPopoverVisible(false) }
    }
}
