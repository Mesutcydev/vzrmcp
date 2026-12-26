import AppKit
import SwiftUI

// MARK: - App Delegate (Lifecycle, Clean Daemon Shutdown, CLI Snapshot Support)

@MainActor
final class VzrmcpAppDelegate: NSObject, NSApplicationDelegate {
    let controller = BridgeController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        let args = CommandLine.arguments
        if args.contains("--light") {
            NSApp.appearance = NSAppearance(named: .aqua)
        } else if args.contains("--dark") {
            NSApp.appearance = NSAppearance(named: .darkAqua)
        }

        if let tabArg = args.first(where: { $0.hasPrefix("--tab=") }) {
            let raw = tabArg.replacingOccurrences(of: "--tab=", with: "").lowercased()
            switch raw {
            case "tools", "packs": controller.selectedSection = .tools
            case "phone", "live": controller.selectedSection = .phone
            case "approvals", "guard": controller.selectedSection = .approvals
            case "connect": controller.selectedSection = .connect
            case "activity", "feed", "logs": controller.selectedSection = .activity
            case "vm", "overview": controller.selectedSection = .overview
            default: controller.selectedSection = .tools
            }
        }

        if let si = args.firstIndex(of: "--snapshot"), si + 1 < args.count {
            let path = args[si + 1]
            controller.suppressBonjour = true
            controller.start()
            NSApp.activate(ignoringOtherApps: true)
            Task { @MainActor in
                _ = await controller.waitForBridgeHealth(timeoutSeconds: 4.0)
                await controller.refreshToolPacks()
                await controller.refreshDevices()
                await controller.refreshPairing()
                if controller.selectedSection == .connect {
                    await controller.startPairingSession()
                }
                await controller.refreshLinuxVM()
                await controller.refreshContainerVMs()

                // Wait up to 2s for SwiftUI to create the main window before snapshotting.
                for _ in 0..<20 {
                    if let win = NSApp.windows.first(where: { $0.frame.width > 400 }) {
                        win.orderFrontRegardless()
                        win.displayIfNeeded()
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                try? await Task.sleep(for: .milliseconds(600))
                self.captureMainWindowSnapshot(to: path)
                self.controller.stop()
                NSApp.terminate(nil)
            }
            return
        }

        if args.contains("--autostart") || controller.autoStartOnLaunch {
            controller.start()
        }
        AppUpdater.shared.start()
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.stop()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !controller.keepInMenuBarOnClose
    }

    private func captureMainWindowSnapshot(to path: String) {
        guard let win = NSApp.windows.first(where: { $0.frame.width > 400 }),
              let view = win.contentView else { return }
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0 else { return }
        if let rep = view.bitmapImageRepForCachingDisplay(in: bounds) {
            view.cacheDisplay(in: bounds, to: rep)
            if let png = rep.representation(using: .png, properties: [:]) {
                try? png.write(to: URL(fileURLWithPath: path))
            }
        }
    }
}

// MARK: - Native macOS 15 SwiftUI App

@main
struct VzrmcpApp: App {
    @NSApplicationDelegateAdaptor(VzrmcpAppDelegate.self) private var appDelegate
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings

    var body: some Scene {
        Window("vzrmcp", id: "main") {
            MainWindowView(controller: appDelegate.controller)
        }
        .defaultSize(width: 960, height: 660)
        .windowToolbarStyle(.unified)
        .commands {
            CommandGroup(after: .appInfo) {
                CheckForUpdatesButton()
            }

            CommandMenu("Bridge") {
                Button(appDelegate.controller.isRunning ? "Stop Bridge" : "Start Bridge") {
                    appDelegate.controller.toggleBridge()
                }
                .keyboardShortcut("b", modifiers: [.command, .shift])

                Button(appDelegate.controller.mirrorEnabled ? "Turn Off Phone Mirroring" : "Turn On Phone Mirroring") {
                    appDelegate.controller.setMirror(!appDelegate.controller.mirrorEnabled)
                }

                Divider()

                ForEach(SidebarSection.allCases) { section in
                    Button(section.title) {
                        appDelegate.controller.onSectionChanged(section)
                        openWindow(id: "main")
                        NSApp.activate()
                    }
                    .keyboardShortcut(section.shortcutKey, modifiers: .command)
                }
            }
        }

        Settings {
            SettingsView(
                controller: appDelegate.controller,
                vmStore: appDelegate.controller.vmStore
            )
        }

        MenuBarExtra {
            MenuBarPopoverView(
                controller: appDelegate.controller,
                vmStore: appDelegate.controller.vmStore,
                approvals: appDelegate.controller.approvals,
                pairing: appDelegate.controller.pairing,
                onOpenMainWindow: { section in
                    if let section {
                        appDelegate.controller.onSectionChanged(section)
                    }
                    openWindow(id: "main")
                    NSApp.activate()
                },
                onOpenSettings: {
                    openSettings()
                    NSApp.activate()
                },
                onQuit: {
                    appDelegate.controller.stop()
                    NSApp.terminate(nil)
                }
            )
        } label: {
            MenuBarStatusIcon(
                isRunning: appDelegate.controller.isRunning,
                pendingCount: appDelegate.controller.approvals.pending.count + appDelegate.controller.pairing.pendingRequests.count
            )
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarStatusIcon: View {
    let isRunning: Bool
    let pendingCount: Int

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbolName)
            if pendingCount > 0 {
                Text("\(pendingCount)")
                    .monospacedDigit()
            }
        }
        .accessibilityLabel(pendingCount > 0 ? "vzrmcp (\(pendingCount) pending approvals)" : "vzrmcp")
    }

    private var symbolName: String {
        if pendingCount > 0 {
            return "exclamationmark.shield.fill"
        }
        return isRunning
            ? "antenna.radiowaves.left.and.right"
            : "antenna.radiowaves.left.and.right.slash"
    }
}
