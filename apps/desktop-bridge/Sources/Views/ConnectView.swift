import AppKit
import SwiftUI

struct ConnectView: View {
    let controller: BridgeController

    @State private var showToken = false
    @State private var confirmRotate = false

    var body: some View {
        VZPage {
            // 1. iOS AI Agent Apps Pairing Module
            DotCard("iOS AI Agent Apps", subtitle: "QR · Deep Link · Bonjour") {
                VStack(alignment: .leading, spacing: VZ.Space.lg) {
                    // Dot-matrix QR staging pad
                    HStack {
                        Spacer()
                        VStack(spacing: VZ.Space.sm) {
                            PairingQRCodeView(payload: controller.pairingQRPayload)
                            HStack(spacing: 6) {
                                DotBondMark(ink: VZ.Palette.ink, beacon: VZ.Palette.beacon, width: 16)
                                FieldPrint(text: "Scan with any LocalMCPKit or Vezir app", color: VZ.Palette.inkTertiary, size: 9.5)
                            }
                        }
                        Spacer()
                    }
                    .padding(.vertical, VZ.Space.md)
                    .background {
                        ZStack {
                            RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous)
                                .fill(VZ.Palette.inset)
                            DotMatrixBackdrop(color: VZ.Palette.ink.opacity(0.08), pitch: 12, dotSize: 1.3)
                                .clipShape(RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous))
                        }
                    }
                    .overlay(
                        RoundedRectangle(cornerRadius: VZ.Radius.control, style: .continuous)
                            .strokeBorder(VZ.Palette.hairline, lineWidth: 0.75)
                    )

                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            FieldPrint(text: "Bonjour Discovery", color: VZ.Palette.inkSecondary)
                            Spacer()
                            bonjourBadge
                        }
                        if case .starting = controller.bonjourState {
                            Text("Allow Local Network access if prompted: System Settings → Privacy & Security → Local Network.")
                                .font(VZ.Font.caption)
                                .foregroundStyle(VZ.Palette.inkTertiary)
                        } else if case .failed = controller.bonjourState {
                            Text("Enable vzrmcp in System Settings → Privacy & Security → Local Network.")
                                .font(VZ.Font.caption)
                                .foregroundStyle(VZ.Palette.ledAmber)
                        }
                    }

                    DotRule(color: VZ.Palette.hairlineStrong)

                    VZCopyField(label: "MCP Endpoint", value: controller.mcpURLString) {
                        controller.copy(controller.mcpURLString, label: "MCP endpoint")
                    }

                    VZCopyField(label: "Pairing Link", value: controller.pairingDeepLink) {
                        controller.copy(controller.pairingDeepLink, label: "Pairing link")
                    }

                    VStack(alignment: .leading, spacing: VZ.Space.xs) {
                        FieldPrint(text: "Bearer Token")
                        HStack(spacing: VZ.Space.sm) {
                            Text(verbatim: showToken ? controller.authToken : String(repeating: "•", count: 16))
                                .font(VZ.Font.mono)
                                .foregroundStyle(VZ.Palette.ink)
                                .textSelection(.enabled)
                                .lineLimit(1)
                                .frame(maxWidth: .infinity, alignment: .leading)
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
                        .vzInset()
                    }

                    DotRule(color: VZ.Palette.hairlineStrong)

                    VStack(spacing: VZ.Space.md) {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Allow Wi-Fi access")
                                    .font(VZ.Font.body.weight(.medium))
                                    .foregroundStyle(VZ.Palette.ink)
                                Text("Lets iOS apps reach this Mac on the same network.")
                                    .font(VZ.Font.caption)
                                    .foregroundStyle(VZ.Palette.inkSecondary)
                            }
                            Spacer()
                            Toggle("Allow Wi-Fi access", isOn: Binding(
                                get: { controller.bindLAN },
                                set: { controller.setBindLAN($0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(VZ.Palette.beacon)
                        }

                        DotRule(color: VZ.Palette.hairline)

                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Advertise via Bonjour (_mcp._tcp)")
                                    .font(VZ.Font.body.weight(.medium))
                                    .foregroundStyle(VZ.Palette.ink)
                                Text("Zero-config LAN discovery for LocalMCPKit and MCP browsers.")
                                    .font(VZ.Font.caption)
                                    .foregroundStyle(VZ.Palette.inkSecondary)
                            }
                            Spacer()
                            Toggle("Advertise via Bonjour", isOn: Binding(
                                get: { controller.bonjourEnabled },
                                set: { controller.setBonjourEnabled($0) }
                            ))
                            .labelsHidden()
                            .toggleStyle(.switch)
                            .tint(VZ.Palette.beacon)
                            .disabled(!controller.bindLAN)
                        }
                    }
                }
            }

            // 2. iOS Integration Kit Module
            DotCard("iOS Developer Kit · LocalMCPKit", subtitle: "Swift 6 · App-Store-safe") {
                VStack(alignment: .leading, spacing: VZ.Space.md) {
                    Text("Drop-in zero-dependency Swift Package for any iOS 18+ AI agent app.")
                        .font(VZ.Font.secondary)
                        .foregroundStyle(VZ.Palette.inkSecondary)
                    VZCodeBlock(text: controller.localMCPKitSnippet)
                    Button("Copy Swift Snippet", systemImage: "doc.on.doc") {
                        controller.copy(controller.localMCPKitSnippet, label: "LocalMCPKit snippet")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }

            // 3. Desktop Agents Module
            DotCard("Desktop Agents", subtitle: "stdio MCP") {
                VStack(alignment: .leading, spacing: VZ.Space.md) {
                    Text("Add vzrmcp to Claude Code, Codex, Cursor or Antigravity over stdio.")
                        .font(VZ.Font.secondary)
                        .foregroundStyle(VZ.Palette.inkSecondary)
                    VZCodeBlock(text: controller.claudeMCPConfigSnippet)
                    HStack(spacing: VZ.Space.sm) {
                        Button("Copy JSON", systemImage: "doc.on.doc") {
                            controller.copy(controller.claudeMCPConfigSnippet, label: "MCP JSON")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Button("Copy Command", systemImage: "terminal") {
                            let cmd = controller.resolvePhonedBinary()?.path ?? "phoned"
                            controller.copy("\(cmd) mcp", label: "stdio command")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            // 4. Bridge Status Module
            DotCard("Bridge Status") {
                VStack(alignment: .leading, spacing: VZ.Space.md) {
                    HStack {
                        FieldPrint(text: "Status")
                        Spacer()
                        StatusBadge(
                            text: controller.isRunning ? "Listening on :\(String(controller.port))" : "Stopped",
                            status: controller.isRunning ? .success : .neutral
                        )
                    }
                    DotRule(color: VZ.Palette.hairline)
                    VZKeyValue(key: "Address", value: controller.bindLAN ? "0.0.0.0 (\(controller.lanIP))" : "127.0.0.1")
                    VZKeyValue(key: "Device", value: controller.activeDevice?.name ?? "None")
                    VZKeyValue(key: "Version", value: controller.appVersion)
                    DotRule(color: VZ.Palette.hairline)
                    Button("Open Web Console", systemImage: "safari") {
                        if !controller.isRunning { controller.start() }
                        Task {
                            _ = await controller.waitForBridgeHealth(timeoutSeconds: 3.0)
                            NSWorkspace.shared.open(controller.consoleURL)
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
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
            StatusBadge(text: "Awaiting permission…", status: .info)
        case .failed(let msg):
            StatusBadge(text: "Permission needed", status: .caution)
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
                .overlay(
                    RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous)
                        .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.75)
                )
                .accessibilityLabel("Pairing QR code")
        }
    }
}
