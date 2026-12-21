import AppKit
import SwiftUI

// MARK: - Window Visibility & Occlusion Observer (Suspends Background Work Automatically)

struct WindowVisibilityObserver: NSViewRepresentable {
    let onVisibilityChange: (Bool) -> Void

    func makeNSView(context: Context) -> ObserverNSView {
        let v = ObserverNSView()
        v.onVisibilityChange = onVisibilityChange
        return v
    }

    func updateNSView(_ nsView: ObserverNSView, context: Context) {
        nsView.onVisibilityChange = onVisibilityChange
    }

    final class ObserverNSView: NSView {
        var onVisibilityChange: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            teardown()
            guard let win = window else {
                onVisibilityChange?(false)
                return
            }
            let report = { [weak self, weak win] in
                guard let self, let win else { return }
                let visible = win.isVisible && win.occlusionState.contains(.visible) && !win.isMiniaturized
                self.onVisibilityChange?(visible)
            }
            let nc = NotificationCenter.default
            observers.append(nc.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: win, queue: .main) { _ in report() })
            observers.append(nc.addObserver(forName: NSWindow.didMiniaturizeNotification, object: win, queue: .main) { _ in report() })
            observers.append(nc.addObserver(forName: NSWindow.didDeminiaturizeNotification, object: win, queue: .main) { _ in report() })
            observers.append(nc.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in
                self?.onVisibilityChange?(false)
            })
            DispatchQueue.main.async { report() }
        }

        private func teardown() {
            for obs in observers { NotificationCenter.default.removeObserver(obs) }
            observers.removeAll()
        }

        deinit { teardown() }
    }
}

// MARK: - Unified Native macOS Main Window

struct MainWindowView: View {
    let controller: BridgeController

    var body: some View {
        NavigationSplitView {
            SidebarListView(
                selectedSection: controller.selectedSection,
                onSelect: { controller.onSectionChanged($0) },
                enabledToolCount: controller.toolPacks.totalEnabledTools,
                packStates: controller.toolPacks.packs.map(\.enabled),
                appVersion: controller.appVersion,
                pendingApprovalCount: controller.approvals.pending.count + controller.pairing.pendingRequests.count,
                vmRunning: controller.vmStore.vm.isRunning,
                isBridgeRunning: controller.isRunning,
                port: controller.port
            )
            .navigationSplitViewColumnWidth(min: VZ.Layout.sidebarMin, ideal: VZ.Layout.sidebarIdeal, max: VZ.Layout.sidebarMax)
        } detail: {
            VStack(spacing: 0) {
                if let firstPair = controller.pairing.pendingRequests.first, controller.pairing.activePromptRequest == nil {
                    VZBanner(
                        status: .caution,
                        title: "Pairing request from \(firstPair.clientName)",
                        message: "Confirm code \(firstPair.formattedCode) · \(firstPair.subtitle)"
                    ) {
                        Button("Review") {
                            controller.pairing.activePromptRequest = firstPair
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.orange)
                        .controlSize(.small)
                    }
                    .padding(VZ.Space.sm)
                    Divider()
                } else if !controller.approvals.pending.isEmpty && controller.selectedSection != .approvals {
                    PendingApprovalsInlineBanner(
                        count: controller.approvals.pending.count,
                        firstReason: controller.approvals.pending.first?.cleanReason ?? "",
                        onReview: { controller.onSectionChanged(.approvals) }
                    )
                    Divider()
                }

                DetailSectionRouter(controller: controller)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .overlay(alignment: .bottom) {
                VZToast(message: controller.toast)
            }
        }
        .sheet(item: Binding(
            get: { controller.pairing.activePromptRequest },
            set: { controller.pairing.activePromptRequest = $0 }
        )) { req in
            PairingApprovalSheet(
                request: req,
                packs: controller.toolPacks.packs,
                onApprove: { packs in
                    Task { await controller.decidePairing(requestID: req.id, approve: true, allowedPacks: packs) }
                },
                onReject: {
                    Task { await controller.decidePairing(requestID: req.id, approve: false, allowedPacks: []) }
                },
                onDismissLater: {
                    controller.pairing.activePromptRequest = nil
                }
            )
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                ActiveDeviceToolbarMenu(controller: controller)

                Button {
                    controller.toggleBridge()
                } label: {
                    Label(
                        controller.isRunning ? "Stop Bridge" : "Start Bridge",
                        systemImage: controller.isRunning ? "stop.circle.fill" : "play.circle.fill"
                    )
                }
                .tint(controller.isRunning ? VZ.Palette.ledGreen : VZ.Palette.beacon)
                .help(controller.isRunning ? "Stop phoned daemon (:\(controller.port))" : "Start phoned daemon")

                SettingsLink {
                    Label("Settings", systemImage: "gearshape")
                }
                .help("Settings (⌘,)")
            }
        }
        .background(
            WindowVisibilityObserver { visible in
                controller.setMainWindowVisible(visible)
            }
        )
        .frame(minWidth: VZ.Layout.windowMinWidth, minHeight: VZ.Layout.windowMinHeight)
        .onAppear {
            controller.setMainWindowVisible(true)
            Task {
                await controller.refreshContainerVMs()
                if controller.isRunning {
                    await controller.refreshLinuxVM()
                    if controller.vmStore.vm.screenAvailable && controller.selectedSection == .overview {
                        await controller.refreshLinuxVMScreen(force: false)
                    }
                }
            }
        }
        .onDisappear {
            controller.setMainWindowVisible(false)
        }
    }
}

// MARK: - Sidebar

private struct SidebarListView: View {
    let selectedSection: SidebarSection
    let onSelect: (SidebarSection) -> Void
    let enabledToolCount: Int
    let packStates: [Bool]
    let appVersion: String
    let pendingApprovalCount: Int
    let vmRunning: Bool
    let isBridgeRunning: Bool
    let port: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: VZ.Space.md) {
                // Brand header sits naturally below macOS titlebar / traffic lights / sidebar toggle.
                HStack(spacing: VZ.Space.sm) {
                    DotLogoTile(size: 26)
                    VStack(alignment: .leading, spacing: 1) {
                        Text("vzrmcp")
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(VZ.Palette.ink)
                        FieldPrint(text: "v\(appVersion)", color: VZ.Palette.inkTertiary, size: 9)
                    }
                    Spacer()
                }
                .padding(.horizontal, 6)
                .padding(.top, 6)

                DotRule(color: VZ.Palette.hairlineStrong)
                    .padding(.horizontal, 4)

                VStack(alignment: .leading, spacing: 3) {
                    FieldPrint(text: "Workspace", color: VZ.Palette.inkTertiary, size: 9.5)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 2)

                    SidebarNavButton(
                        section: .tools,
                        isSelected: selectedSection == .tools,
                        badgeText: enabledToolCount > 0 ? String(enabledToolCount) : nil,
                        badgeColor: VZ.Palette.inkSecondary,
                        onSelect: { onSelect(.tools) }
                    )
                    SidebarNavButton(
                        section: .overview,
                        isSelected: selectedSection == .overview,
                        badgeText: vmRunning ? "ON" : nil,
                        badgeColor: VZ.Palette.ledGreen,
                        onSelect: { onSelect(.overview) }
                    )
                    SidebarNavButton(
                        section: .phone,
                        isSelected: selectedSection == .phone,
                        badgeText: nil,
                        badgeColor: VZ.Palette.inkSecondary,
                        onSelect: { onSelect(.phone) }
                    )
                    SidebarNavButton(
                        section: .approvals,
                        isSelected: selectedSection == .approvals,
                        badgeText: pendingApprovalCount > 0 ? String(pendingApprovalCount) : nil,
                        badgeColor: VZ.Palette.ledAmber,
                        onSelect: { onSelect(.approvals) }
                    )
                }

                VStack(alignment: .leading, spacing: 3) {
                    FieldPrint(text: "Bridge", color: VZ.Palette.inkTertiary, size: 9.5)
                        .padding(.horizontal, 8)
                        .padding(.bottom, 2)

                    SidebarNavButton(
                        section: .connect,
                        isSelected: selectedSection == .connect,
                        badgeText: nil,
                        badgeColor: VZ.Palette.inkSecondary,
                        onSelect: { onSelect(.connect) }
                    )
                    SidebarNavButton(
                        section: .activity,
                        isSelected: selectedSection == .activity,
                        badgeText: nil,
                        badgeColor: VZ.Palette.inkSecondary,
                        onSelect: { onSelect(.activity) }
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            Spacer(minLength: 8)

            DotRule(color: VZ.Palette.hairlineStrong)
                .padding(.horizontal, 12)

            Button {
                onSelect(.connect)
            } label: {
                HStack(spacing: 7) {
                    DotLED(
                        color: isBridgeRunning ? VZ.Palette.ledGreen : VZ.Palette.ledOff,
                        lit: isBridgeRunning,
                        size: 7
                    )
                    Text(verbatim: isBridgeRunning ? ":\(String(port))" : "OFFLINE")
                        .font(VZ.Font.silkscreen)
                        .foregroundStyle(isBridgeRunning ? VZ.Palette.inkSecondary : VZ.Palette.inkTertiary)
                    Spacer()
                    HStack(spacing: 4) {
                        let states = packStates.isEmpty ? [false, false, false, false] : packStates
                        ForEach(Array(states.prefix(4).enumerated()), id: \.offset) { _, on in
                            DotLED(
                                color: on && isBridgeRunning ? VZ.Palette.beacon : VZ.Palette.ledOff,
                                lit: on && isBridgeRunning,
                                size: 5
                            )
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Open Connect & Pairing")
        }
        .background(VZ.Palette.card)
    }
}

private struct SidebarNavButton: View {
    let section: SidebarSection
    let isSelected: Bool
    let badgeText: String?
    let badgeColor: Color
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous)
        Button(action: onSelect) {
            HStack(spacing: 9) {
                if isSelected {
                    DotLED(color: VZ.Palette.beacon, lit: true, size: 5)
                        .frame(width: 6)
                } else {
                    Color.clear.frame(width: 6, height: 6)
                }

                Image(systemName: section.symbol)
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? VZ.Palette.ink : VZ.Palette.inkSecondary)
                    .frame(width: 18)

                Text(section.title)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? VZ.Palette.ink : VZ.Palette.inkSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                if let badgeText {
                    Text(verbatim: badgeText)
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(badgeColor == VZ.Palette.inkSecondary ? VZ.Palette.inkSecondary : badgeColor)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(badgeColor.opacity(0.14), in: Capsule())
                        .overlay(Capsule().strokeBorder(badgeColor.opacity(0.26), lineWidth: 0.5))
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                shape.fill(
                    isSelected
                        ? VZ.Palette.card
                        : (isHovered ? VZ.Palette.hairline : Color.clear)
                )
            )
            .overlay(
                shape.strokeBorder(
                    isSelected ? VZ.Palette.hairlineStrong : Color.clear,
                    lineWidth: 0.75
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .accessibilityLabel(badgeText.map { "\(section.title), \($0)" } ?? section.title)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

// MARK: - Detail Router

private struct DetailSectionRouter: View {
    let controller: BridgeController

    var body: some View {
        switch controller.selectedSection {
        case .tools:
            ToolsView(controller: controller, toolPacks: controller.toolPacks)
        case .overview:
            OverviewVMView(controller: controller, vmStore: controller.vmStore)
        case .phone:
            PhoneView(controller: controller, stream: controller.stream)
        case .approvals:
            ApprovalsView(
                controller: controller,
                approvals: controller.approvals,
                pairing: controller.pairing,
                activity: controller.activity,
                currentFrameSeq: controller.stream.frameSeq
            )
        case .connect:
            ConnectView(controller: controller)
        case .activity:
            ActivityView(controller: controller, activity: controller.activity)
        }
    }
}

// MARK: - Toolbar Device Switcher

private struct ActiveDeviceToolbarMenu: View {
    let controller: BridgeController

    var body: some View {
        Menu {
            if controller.devices.isEmpty {
                Text(controller.isRunning ? "No devices discovered" : "Start bridge to discover devices")
                if controller.isRunning {
                    Divider()
                    Button("Refresh Devices", systemImage: "arrow.clockwise") {
                        Task { await controller.refreshDevices() }
                    }
                }
            } else {
                ForEach(controller.devices) { dev in
                    Button {
                        Task { await controller.selectDevice(dev) }
                    } label: {
                        if controller.activeDevice?.id == dev.id {
                            Label("\(dev.name) (\(dev.transportLabel))", systemImage: "checkmark")
                        } else {
                            Label("\(dev.name) (\(dev.transportLabel))", systemImage: dev.symbol)
                        }
                    }
                }
                Divider()
                Button("Refresh Devices", systemImage: "arrow.clockwise") {
                    Task { await controller.refreshDevices() }
                }
            }
        } label: {
            Label(
                controller.activeDevice?.name ?? "No Device",
                systemImage: controller.activeDevice?.symbol ?? "iphone.gen3"
            )
        }
        .disabled(!controller.isRunning)
        .help("Select active iOS device or transport")
    }
}

// MARK: - Inline Pending Approvals Alert Banner

private struct PendingApprovalsInlineBanner: View {
    let count: Int
    let firstReason: String
    let onReview: () -> Void

    var body: some View {
        VZBanner(
            status: .caution,
            title: count == 1 ? "1 agent action awaiting approval" : "\(count) agent actions awaiting approval",
            message: firstReason
        ) {
            Button("Review", action: onReview)
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
        }
        .padding(VZ.Space.sm)
    }
}
