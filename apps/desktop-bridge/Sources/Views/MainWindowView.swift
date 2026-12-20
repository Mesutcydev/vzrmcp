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
                pendingApprovalCount: controller.approvals.pending.count,
                vmRunning: controller.vmStore.vm.isRunning,
                isBridgeRunning: controller.isRunning,
                port: controller.port
            )
            .navigationSplitViewColumnWidth(min: 180, ideal: 205, max: 240)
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
                ToastBanner(message: controller.toast)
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
                .tint(controller.isRunning ? .green : .accentColor)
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
        .frame(minWidth: 740, minHeight: 520)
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
    let pendingApprovalCount: Int
    let vmRunning: Bool
    let isBridgeRunning: Bool
    let port: Int

    var body: some View {
        List(selection: $selection) {
            Section("Workspace") {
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
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                Divider()
                HStack(spacing: 7) {
                    Circle()
                        .fill(isBridgeRunning ? Color.green : Color.secondary.opacity(0.5))
                        .frame(width: 8, height: 8)
                    Text(verbatim: isBridgeRunning ? "Bridge :\(port)" : "Bridge Offline")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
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
        HStack(spacing: 10) {
            Image(systemName: "hand.raised.fill")
                .foregroundStyle(.orange)
            Text(count == 1 ? "1 agent action awaiting approval:" : "\(count) agent actions awaiting approval:")
                .font(.callout.weight(.semibold))
            Text(firstReason)
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Button("Review", action: onReview)
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.orange.opacity(0.10))
    }
}

// MARK: - Isolated Toast Overlay

private struct ToastBanner: View {
    let message: String?

    var body: some View {
        if let message {
            Text(message)
                .font(.callout.weight(.medium))
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .overlay(Capsule().strokeBorder(Color(nsColor: .separatorColor), lineWidth: 0.75))
                .shadow(color: .black.opacity(0.14), radius: 8, x: 0, y: 3)
                .padding(.bottom, 16)
                .transition(.move(edge: .bottom).combined(with: .opacity))
                .allowsHitTesting(false)
        }
    }
}
