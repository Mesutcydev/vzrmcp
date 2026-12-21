import SwiftUI

struct ConnectView: View {
    let controller: BridgeController

    @State private var showToken = false
    @State private var confirmRotate = false

    var body: some View {
        Form {
            Section {
                HStack {
                    Spacer()
                    VStack(spacing: VZ.Space.sm) {
                        PairingQRCodeView(payload: controller.pairingQRPayload)
                        Text("Scan with any iOS AI agent app supporting vzrmcp / LocalMCPKit")
                            .font(VZ.Font.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                }
                .padding(.vertical, VZ.Space.sm)

                LabeledContent("Bonjour Discovery") {
                    bonjourBadge
                }

                LabeledContent("MCP Endpoint") {
                    HStack(spacing: VZ.Space.sm) {
                        Text(verbatim: controller.mcpURLString)
                            .font(VZ.Font.mono)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        VZIconButton(title: "Copy Endpoint", symbol: "doc.on.doc") {
                            controller.copy(controller.mcpURLString, label: "MCP endpoint")
                        }
                    }
                }

                LabeledContent("Pairing Link") {
                    HStack(spacing: VZ.Space.sm) {
                        Text(verbatim: controller.pairingDeepLink)
                            .font(VZ.Font.monoSmall)
                            .textSelection(.enabled)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        VZIconButton(title: "Copy Pairing Link", symbol: "link") {
                            controller.copy(controller.pairingDeepLink, label: "Pairing link")
                        }
                    }
                }

                LabeledContent("Bearer Token") {
                    HStack(spacing: VZ.Space.sm) {
                        Text(verbatim: showToken ? controller.authToken : String(repeating: "•", count: 16))
                            .font(VZ.Font.mono)
                            .textSelection(.enabled)
                            .lineLimit(1)
                        VZIconButton(title: showToken ? "Hide Token" : "Reveal Token", symbol: showToken ? "eye.slash" : "eye") {
                            showToken.toggle()
                        }
                        VZIconButton(title: "Copy Token", symbol: "doc.on.doc") {
                            controller.copy(controller.authToken, label: "Bearer token")
                        }
                        VZIconButton(title: "Rotate Token…", symbol: "arrow.triangle.2.circlepath") {
                            confirmRotate = true
                        }
                    }
                }

                Toggle(isOn: Binding(
                    get: { controller.bindLAN },
                    set: { controller.setBindLAN($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Allow Wi-Fi access")
                        Text("Lets iOS apps reach this Mac on the same network.")
                            .font(VZ.Font.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                Toggle(isOn: Binding(
                    get: { controller.bonjourEnabled },
                    set: { controller.setBonjourEnabled($0) }
                )) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Advertise via Bonjour (_mcp._tcp)")
                        Text("Zero-config LAN discovery for LocalMCPKit and MCP browsers.")
                            .font(VZ.Font.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .disabled(!controller.bindLAN)
            } header: {
                Text("iOS AI Agent Apps")
            } footer: {
                Text("Compatible with Vezir and any iOS app embedding LocalMCPKit. Scan the QR code, open the pairing link, or discover automatically over Wi-Fi.")
            }

            Section("iOS Developer Kit (LocalMCPKit)") {
                Text("Drop-in Swift 6 Package (App-Store-safe, zero dependencies) for any iOS 18+ AI agent app.")
                    .foregroundStyle(.secondary)
                VZCodeBlock(text: controller.localMCPKitSnippet)
                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                Button("Copy Swift Snippet", systemImage: "doc.on.doc") {
                    controller.copy(controller.localMCPKitSnippet, label: "LocalMCPKit snippet")
                }
            }

            Section("Desktop Agents") {
                Text("Add vzrmcp to Claude Code, Codex, Cursor or Antigravity over stdio.")
                    .foregroundStyle(.secondary)
                VZCodeBlock(text: controller.claudeMCPConfigSnippet)
                    .listRowInsets(EdgeInsets(top: 4, leading: 12, bottom: 4, trailing: 12))
                HStack {
                    Button("Copy JSON", systemImage: "doc.on.doc") {
                        controller.copy(controller.claudeMCPConfigSnippet, label: "MCP JSON")
                    }
                    Button("Copy Command", systemImage: "terminal") {
                        let cmd = controller.resolvePhonedBinary()?.path ?? "phoned"
                        controller.copy("\(cmd) mcp", label: "stdio command")
                    }
                }
            }

            Section("Bridge") {
                LabeledContent("Status") {
                    StatusBadge(
                        text: controller.isRunning ? "Listening on :\(String(controller.port))" : "Stopped",
                        status: controller.isRunning ? .success : .neutral
                    )
                }
                VZKeyValue(key: "Address", value: controller.bindLAN ? "0.0.0.0 (\(controller.lanIP))" : "127.0.0.1")
                VZKeyValue(key: "Device", value: controller.activeDevice?.name ?? "None")
                VZKeyValue(key: "Version", value: controller.appVersion)
                Button("Open Web Console", systemImage: "safari") {
                    if !controller.isRunning { controller.start() }
                    Task {
                        _ = await controller.waitForBridgeHealth(timeoutSeconds: 3.0)
                        NSWorkspace.shared.open(controller.consoleURL)
                    }
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Connect")
        .navigationSubtitle(controller.mcpURLString)
        .alert("Rotate Bearer Token?", isPresented: $confirmRotate) {
            Button("Rotate Token", role: .destructive) { controller.rotateToken() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This restarts the bridge and disconnects paired clients until they use the new token.")
        }
    }

    @ViewBuilder
    private var bonjourBadge: some View {
        switch controller.bonjourState {
        case .advertising:
            StatusBadge(text: "Advertising _mcp._tcp", status: .success)
        case .starting:
            StatusBadge(text: "Awaiting Local Network permission…", status: .info)
        case .failed(let msg):
            StatusBadge(text: "Local Network permission needed", status: .caution)
                .help(msg)
        case .off:
            StatusBadge(
                text: controller.bindLAN && controller.bonjourEnabled ? "Waiting for bridge" : "Off",
                status: .neutral
            )
        }
    }
}

private struct PairingQRCodeView: View {
    let payload: String

    var body: some View {
        if let qr = QRCodeCache.shared.image(for: payload) {
            Image(nsImage: qr)
                .interpolation(.none)
                .resizable()
                .frame(width: VZ.Layout.qrSize, height: VZ.Layout.qrSize)
                .padding(VZ.Space.md)
                .background(Color.white, in: RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous))
                .accessibilityLabel("Pairing QR code")
        }
    }
}
