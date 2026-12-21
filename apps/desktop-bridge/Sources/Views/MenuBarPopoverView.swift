import SwiftUI

/// Native vibrant macOS menu-bar popover (rendered inside MenuBarExtra(.window)).
/// Leaves the background translucent so macOS vibrancy material shines through naturally.
struct MenuBarPopoverView: View {
    let controller: BridgeController
    let vmStore: VMStore
    let approvals: ApprovalStore
    let onOpenMainWindow: (SidebarSection?) -> Void
    let onOpenSettings: () -> Void
    let onQuit: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Header
            HStack(spacing: 8) {
                Image(systemName: controller.isRunning ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                    .foregroundStyle(controller.isRunning ? .green : .secondary)
                    .font(.headline)
                VStack(alignment: .leading, spacing: 1) {
                    Text("vzrmcp")
                        .font(.headline)
                    Text(verbatim: controller.isRunning ? "Listening on :\(controller.port)" : "Standby")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                StatusBadge(
                    text: controller.isRunning ? "Running" : "Stopped",
                    tint: controller.isRunning ? .green : .secondary
                )
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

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
                            Text("\(approvals.pending.count) Approval Waiting")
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

            Divider()

            // Quick switches
            VStack(spacing: 10) {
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
                    .controlSize(.small)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)

            Divider()

            // Local VMs section
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Virtual Machines")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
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

                Button("Settings…", systemImage: "gearshape", action: onOpenSettings)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Settings (⌘,)")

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
