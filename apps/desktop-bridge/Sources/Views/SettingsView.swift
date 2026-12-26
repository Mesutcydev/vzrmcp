import SwiftUI

struct SettingsView: View {
    let controller: BridgeController
    let vmStore: VMStore

    @State private var portText: String = ""
    @State private var confirmRotate = false
    @State private var confirmRevokeAll = false

    private let ramOptions = [1024, 2048, 4096, 8192]

    var body: some View {
        Form {
            Section("General") {
                Toggle("Start bridge automatically when vzrmcp opens", isOn: Binding(
                    get: { controller.autoStartOnLaunch },
                    set: { controller.setAutoStart($0) }
                ))

                Toggle("Launch vzrmcp at login", isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.launchAtLogin = $0 }
                ))

                Toggle("Keep running in menu bar when window closes", isOn: Binding(
                    get: { controller.keepInMenuBarOnClose },
                    set: { controller.setKeepInMenuBarOnClose($0) }
                ))
            }

            Section("Network & Security") {
                Toggle("Allow Wi-Fi LAN access (0.0.0.0)", isOn: Binding(
                    get: { controller.bindLAN },
                    set: { controller.setBindLAN($0) }
                ))

                Toggle("Advertise on local network (Bonjour _mcp._tcp)", isOn: Binding(
                    get: { controller.bonjourEnabled },
                    set: { controller.setBonjourEnabled($0) }
                ))
                .disabled(!controller.bindLAN)

                HStack {
                    Text("Bridge Port")
                    Spacer()
                    TextField("7740", text: $portText)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 84)
                        .multilineTextAlignment(.trailing)
                        .onSubmit(commitPort)
                    Button("Apply", action: commitPort)
                        .disabled(Int(portText) == nil || Int(portText) == controller.port)
                }

                LabeledContent("MCP Endpoint") {
                    Text(verbatim: controller.mcpURLString)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                HStack {
                    Text(verbatim: "Paired Devices (\(String(controller.pairing.pairedClients.count)))")
                    Spacer()
                    Button("Revoke All…", role: .destructive) {
                        confirmRevokeAll = true
                    }
                    .disabled(controller.pairing.pairedClients.isEmpty || !controller.isRunning)
                }

                HStack {
                    Text("Internal Bridge Key")
                    Spacer()
                    Button("Rotate…", role: .destructive) {
                        confirmRotate = true
                    }
                }
            }

            Section("Linux VM") {
                Picker("Memory Allocation", selection: Binding(
                    get: { vmStore.memoryMB },
                    set: { controller.setVMMemoryMB($0) }
                )) {
                    ForEach(ramOptions, id: \.self) { mb in
                        Text(vmStore.memoryLabel(mb)).tag(mb)
                    }
                }

                LabeledContent("Shared Workspace") {
                    Button("Reveal in Finder") {
                        controller.revealLinuxVMWorkspace()
                    }
                    .disabled(vmStore.vm.workspaceHost.isEmpty)
                }
            }

            Section("Updates") {
                LabeledContent("Version") {
                    HStack(spacing: 10) {
                        Text(verbatim: versionDisplay)
                            .font(.system(.caption, design: .monospaced))
                            .foregroundStyle(.secondary)
                        CheckForUpdatesButton()
                            .controlSize(.small)
                    }
                }

                Toggle("Automatically check for updates", isOn: Binding(
                    get: { AppUpdater.shared.automaticallyChecksForUpdates },
                    set: { AppUpdater.shared.setAutomaticallyChecksForUpdates($0) }
                ))
                .disabled(!AppUpdater.shared.isConfigured)
            }
        }
        .formStyle(.grouped)
        .scrollContentBackground(.hidden)
        .background(VZ.Palette.ground)
        .frame(width: 500, height: 590)
        .onAppear { portText = String(controller.port) }
        .alert("Rotate Internal Bridge Key?", isPresented: $confirmRotate) {
            Button("Rotate", role: .destructive) { controller.rotateToken() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Restarts the local bridge daemon with a new internal admin key. Paired devices stay paired.")
        }
        .alert("Revoke All Paired Devices?", isPresented: $confirmRevokeAll) {
            Button("Revoke All", role: .destructive) {
                Task { await controller.revokeAllClients() }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("All paired iOS and MCP clients will be disconnected immediately and must pair again.")
        }
    }

    private var versionDisplay: String {
        let info = Bundle.main.infoDictionary ?? [:]
        let short = info["CFBundleShortVersionString"] as? String ?? controller.appVersion
        let build = info["CFBundleVersion"] as? String ?? ""
        return build.isEmpty ? short : "\(short) (\(build))"
    }

    private func commitPort() {
        guard let parsed = Int(portText.trimmingCharacters(in: .whitespaces)),
              (1024...65535).contains(parsed) else {
            portText = String(controller.port)
            return
        }
        controller.setPort(parsed)
    }
}
