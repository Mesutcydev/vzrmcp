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

    private var selectionBinding: Binding<SidebarSection?> {
        Binding(
            get: { controller.selectedSection },
            set: { next in
                if let next { controller.onSectionChanged(next) }
            }
        )
    }

    var body: some View {
        NavigationSplitView {
            SidebarListView(
                selection: selectionBinding,
                enabledToolCount: controller.toolPacks.totalEnabledTools,
                packStates: controller.toolPacks.packs.map(\.enabled),
                appVersion: controller.appVersion,
                pendingApprovalCount: controller.approvals.pending.count,
                vmRunning: controller.vmStore.vm.isRunning,
                isBridgeRunning: controller.isRunning,
                port: controller.port
            )
            .navigationSplitViewColumnWidth(min: VZ.Layout.sidebarMin, ideal: VZ.Layout.sidebarIdeal, max: VZ.Layout.sidebarMax)
        } detail: {
            VStack(spacing: 0) {
                if !controller.approvals.pending.isEmpty && controller.selectedSection != .approvals {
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
    @Binding var selection: SidebarSection?
    let enabledToolCount: Int
    let packStates: [Bool]
    let appVersion: String
    let pendingApprovalCount: Int
    let vmRunning: Bool
    let isBridgeRunning: Bool
    let port: Int

    var body: some View {
        List(selection: $selection) {
            Section("Workspace") {
                sidebarRow(.tools)
                    .badge(enabledToolCount > 0 ? String(enabledToolCount) : "")
                sidebarRow(.overview)
                    .badge(vmRunning ? "On" : "")
                sidebarRow(.phone)
                sidebarRow(.approvals)
                    .badge(pendingApprovalCount)
            }

            Section("Bridge") {
                sidebarRow(.connect)
                sidebarRow(.activity)
            }
        }
        .listStyle(.sidebar)
        .safeAreaInset(edge: .top) {
            VStack(spacing: 0) {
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
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                DotRule(color: VZ.Palette.hairlineStrong)
                    .padding(.horizontal, 12)
            }
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                DotRule(color: VZ.Palette.hairlineStrong)
                    .padding(.horizontal, 12)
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
                    .help("Active tool packs")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
        }
    }

    private func sidebarRow(_ section: SidebarSection) -> some View {
        Label(section.title, systemImage: section.symbol)
            .tag(section)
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
