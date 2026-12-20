import SwiftUI

struct ConnectView: View {
    let controller: BridgeController

    @State private var showToken = false
    @State private var confirmRotate = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // 1. Mobile / Vezir Pairing over Streamable HTTP MCP
                GroupBox("Vezir on iPhone (Streamable HTTP MCP)") {
                    HStack(alignment: .top, spacing: 20) {
                        PairingQRCodeView(payload: controller.pairingQRPayload)

                        VStack(alignment: .leading, spacing: 12) {
                            CopyableFieldRow(
                                label: "MCP Endpoint",
                                value: controller.mcpURLString,
                                onCopy: { controller.copy(controller.mcpURLString, label: "MCP endpoint") }
                            )

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Bearer Token")
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    Text(showToken ? controller.authToken : String(repeating: "•", count: 18))
                                        .font(.system(.callout, design: .monospaced))
                                        .lineLimit(1)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                    Button(showToken ? "Hide" : "Reveal") {
                                        showToken.toggle()
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Button("Copy", systemImage: "doc.on.doc") {
                                        controller.copy(controller.authToken, label: "Bearer token")
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    Button("Rotate", systemImage: "arrow.triangle.2.circlepath") {
                                        confirmRotate = true
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .help("Generate a new Bearer token")
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
                            }

                            Toggle(isOn: Binding(
                                get: { controller.bindLAN },
                                set: { controller.setBindLAN($0) }
                            )) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("Allow Wi-Fi LAN Access")
                                        .font(.callout.weight(.medium))
                                    Text("Binds 0.0.0.0 so your iPhone can reach this Mac on the same network.")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .toggleStyle(.switch)
                            .controlSize(.small)

                            Divider()

                            VStack(alignment: .leading, spacing: 4) {
                                Text("How to pair:")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text("1. Open Vezir → Settings → Connections → Add Connection.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("2. Scan the QR code or paste the MCP endpoint and Bearer token.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Text("3. Both devices must be on the same Wi-Fi network.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(8)
                }

                // 2. Desktop MCP Agents (stdio) + Bridge Facts
                HStack(alignment: .top, spacing: 16) {
                    GroupBox {
                        VStack(alignment: .leading, spacing: 10) {
                            Text("Add vzrmcp to Claude Code, Codex, Cursor, or Antigravity:")
                                .font(.callout)
                                .foregroundStyle(.secondary)

                            Text(controller.claudeMCPConfigSnippet)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(10)
                                .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))

                            HStack(spacing: 8) {
                                Button("Copy JSON", systemImage: "doc.on.doc") {
                                    controller.copy(controller.claudeMCPConfigSnippet, label: "MCP JSON")
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)

                                Button("Copy stdio Command", systemImage: "terminal") {
                                    let cmd = controller.resolvePhonedBinary()?.path ?? "phoned"
                                    controller.copy("\(cmd) mcp", label: "stdio command")
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .padding(6)
                    } label: {
                        Text("Desktop Agents (stdio)")
                            .font(.headline)
                    }
                    .frame(maxWidth: .infinity)

                    GroupBox("Bridge Details") {
                        VStack(alignment: .leading, spacing: 8) {
                            LabeledContent("Status", value: controller.isRunning ? "Listening on :\(String(controller.port))" : "Stopped")
                            LabeledContent("Bind Address", value: controller.bindLAN ? "0.0.0.0 (\(controller.lanIP))" : "127.0.0.1")
                            LabeledContent("Active Device", value: controller.activeDevice?.name ?? "None")
                            LabeledContent("Transport", value: controller.activeDevice?.transportLabel ?? "—")
                            LabeledContent("Version", value: controller.appVersion)
                            Divider()
                            Button("Open Web Console in Browser", systemImage: "safari") {
                                if !controller.isRunning { controller.start() }
                                Task {
                                    _ = await controller.waitForBridgeHealth(timeoutSeconds: 3.0)
                                    NSWorkspace.shared.open(controller.consoleURL)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        .font(.callout)
                        .padding(6)
                    }
                    .frame(width: 300)
                }
            }
            .padding(20)
            .frame(maxWidth: 960, alignment: .leading)
            .frame(maxWidth: .infinity)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .navigationTitle("Connect")
        .navigationSubtitle(controller.mcpURLString)
        .alert("Rotate Bearer Token?", isPresented: $confirmRotate) {
            Button("Rotate Token", role: .destructive) { controller.rotateToken() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Generating a new token restarts the bridge and disconnects existing paired clients until they re-pair.")
        }
    }
}

private struct PairingQRCodeView: View {
    let payload: String

    var body: some View {
        VStack(spacing: 8) {
            if let qr = QRCodeCache.shared.image(for: payload) {
                Image(nsImage: qr)
                    .interpolation(.none)
                    .resizable()
                    .frame(width: 152, height: 152)
                    .padding(10)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
            }
            Text("Scan with Vezir")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }
}

private struct CopyableFieldRow: View {
    let label: String
    let value: String
    let onCopy: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Text(value)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Button("Copy", systemImage: "doc.on.doc", action: onCopy)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1))
        }
    }
}
