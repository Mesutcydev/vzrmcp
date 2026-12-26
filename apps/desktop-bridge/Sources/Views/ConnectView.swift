import AppKit
import SwiftUI

struct ConnectView: View {
    let controller: BridgeController

    @State private var showManualTokenSheet = false
    @State private var editingClient: PairedClientInfo? = nil

    private var pairing: PairingStore { controller.pairing }

    private var activeSession: PairingSessionInfo? {
        pairing.activeSession
    }

    private var isSessionExpired: Bool {
        guard let s = activeSession else { return false }
        return s.isExpired(at: pairing.nowTick)
    }

    var body: some View {
        VZPage {
            // Pending pairing request alert directly inside Connect
            if let req = pairing.pendingRequests.first {
                DotCard("Approval Waiting", subtitle: "\(String(pairing.pendingRequests.count)) pending") {
                    HStack(spacing: VZ.Space.md) {
                        DotLED(color: VZStatus.caution.tint, lit: true, size: 7)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(req.clientName)
                                .font(VZ.Font.cardTitle)
                                .foregroundStyle(VZ.Palette.ink)
                            Text(verbatim: "\(req.subtitle) · Confirm code \(req.formattedCode)")
                                .font(VZ.Font.monoSmall)
                                .foregroundStyle(VZ.Palette.inkSecondary)
                        }
                        Spacer()
                        Button("Review Request") {
                            pairing.activePromptRequest = req
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(VZ.Palette.ledGreen)
                        .controlSize(.small)
                    }
                }
            }

            // 1. Ephemeral QR Pairing Module
            DotCard("iOS AI Agent Apps", subtitle: "One-Time QR · Approval Required") {
                VStack(alignment: .leading, spacing: VZ.Space.lg) {
                    // Dot-matrix QR staging pad
                    HStack {
                        Spacer()
                        VStack(spacing: VZ.Space.sm) {
                            qrStagingArea

                            if let session = activeSession, !isSessionExpired {
                                HStack(spacing: VZ.Space.md) {
                                    Text(verbatim: "CODE \(session.formattedCode)")
                                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                                        .tracking(1.2)
                                        .foregroundStyle(VZ.Palette.ink)
                                    DotLED(
                                        color: session.remainingSeconds(at: pairing.nowTick) <= 30 ? VZ.Palette.ledAmber : VZ.Palette.ledGreen,
                                        lit: true,
                                        size: 5
                                    )
                                    Text(verbatim: "EXPIRES \(session.formattedCountdown(at: pairing.nowTick))")
                                        .font(VZ.Font.silkscreen)
                                        .foregroundStyle(VZ.Palette.inkSecondary)
                                }
                            } else {
                                HStack(spacing: 6) {
                                    DotBondMark(ink: VZ.Palette.ink, beacon: VZ.Palette.beacon, width: 16)
                                    FieldPrint(
                                        text: controller.isRunning ? "Generate a single-use pairing QR" : "Start bridge to pair devices",
                                        color: VZ.Palette.inkTertiary,
                                        size: 9.5
                                    )
                                }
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

                    HStack(spacing: VZ.Space.sm) {
                        Button(activeSession == nil || isSessionExpired ? "Generate QR Code" : "New QR Code", systemImage: "arrow.clockwise") {
                            Task { await controller.startPairingSession() }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!controller.isRunning)

                        Button("Copy Pairing Link", systemImage: "link") {
                            controller.copy(controller.pairingDeepLink, label: "One-time pairing link")
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(activeSession == nil || isSessionExpired)

                        if activeSession != nil && !isSessionExpired {
                            Button("Cancel QR") {
                                Task { await controller.cancelPairingSession() }
                            }
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .foregroundStyle(VZ.Palette.inkSecondary)
                        }
                        Spacer()
                    }

                    Text("Every scan requires explicit approval on this Mac. Paired devices receive their own revocable token — the internal admin key is never placed in QR codes.")
                        .font(VZ.Font.caption)
                        .foregroundStyle(VZ.Palette.inkTertiary)

                    DotRule(color: VZ.Palette.hairlineStrong)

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

                    DotRule(color: VZ.Palette.hairline)

                    VZCopyField(label: "MCP Endpoint", value: controller.mcpURLString) {
                        controller.copy(controller.mcpURLString, label: "MCP endpoint")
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

            // 2. Paired Devices Module
            DotCard(
                "Paired Devices",
                subtitle: pairing.pairedClients.isEmpty ? "0 paired" : "\(String(pairing.pairedClients.count)) paired"
            ) {
                VStack(alignment: .leading, spacing: VZ.Space.md) {
                    if pairing.pairedClients.isEmpty {
                        Text("No devices paired yet. Scan the QR code above or create a manual client token for non-QR MCP apps.")
                            .font(VZ.Font.secondary)
                            .foregroundStyle(VZ.Palette.inkSecondary)
                    } else {
                        VStack(spacing: 0) {
                            ForEach(Array(pairing.pairedClients.enumerated()), id: \.element.id) { index, client in
                                if index > 0 {
                                    DotRule(color: VZ.Palette.hairline)
                                        .padding(.vertical, VZ.Space.sm)
                                }
                                HStack(spacing: VZ.Space.md) {
                                    DotLED(color: VZ.Palette.ledGreen, lit: true, size: 6)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(client.name)
                                                .font(VZ.Font.body.weight(.semibold))
                                                .foregroundStyle(VZ.Palette.ink)
                                            Text(verbatim: client.tokenPrefix)
                                                .font(VZ.Font.monoSmall)
                                                .foregroundStyle(VZ.Palette.inkTertiary)
                                        }
                                        Text(verbatim: clientDetail(client))
                                            .font(VZ.Font.caption)
                                            .foregroundStyle(VZ.Palette.inkSecondary)
                                    }
                                    Spacer()
                                    Button("Packs…") {
                                        editingClient = client
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                    .disabled(!controller.isRunning)
                                    Button("Revoke", role: .destructive) {
                                        Task { await controller.revokeClient(id: client.id, name: client.name) }
                                    }
                                    .buttonStyle(.bordered)
                                    .controlSize(.small)
                                }
                            }
                        }
                    }
                    DotRule(color: VZ.Palette.hairline)
                    HStack {
                        Button("Manual Token…", systemImage: "plus") {
                            showManualTokenSheet = true
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(!controller.isRunning)
                        Spacer()
                    }
                }
            }

            // 3. iOS Integration Kit Module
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

            // 4. Desktop Agents Module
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

            // 5. Bridge Status Module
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
        .onAppear {
            if controller.isRunning {
                Task {
                    await controller.refreshPairing()
                    if controller.pairing.activeSession == nil || controller.pairing.activeSession?.isExpired(at: Date()) == true {
                        await controller.startPairingSession()
                    }
                }
            }
        }
        .sheet(isPresented: $showManualTokenSheet) {
            ManualTokenSheet(controller: controller) {
                showManualTokenSheet = false
            }
        }
        .sheet(item: $editingClient) { client in
            EditClientPacksSheet(controller: controller, client: client) {
                editingClient = nil
            }
        }
    }

    @ViewBuilder
    private var qrStagingArea: some View {
        if let _ = activeSession, !isSessionExpired, !controller.pairingQRPayload.isEmpty {
            PairingQRCodeView(payload: controller.pairingQRPayload)
        } else {
            VStack(spacing: VZ.Space.sm) {
                Image(systemName: isSessionExpired ? "clock.badge.exclamationmark" : "qrcode")
                    .font(.system(size: 32))
                    .foregroundStyle(VZ.Palette.inkTertiary)
                Text(isSessionExpired ? "QR Code Expired" : (controller.isRunning ? "No Active QR" : "Bridge Stopped"))
                    .font(VZ.Font.body.weight(.medium))
                    .foregroundStyle(VZ.Palette.inkSecondary)
                if controller.isRunning {
                    Button("Generate New QR") {
                        Task { await controller.startPairingSession() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .frame(width: VZ.Layout.qrSize, height: VZ.Layout.qrSize)
            .padding(VZ.Space.md)
            .background(VZ.Palette.card, in: RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: VZ.Radius.card, style: .continuous)
                    .strokeBorder(VZ.Palette.hairlineStrong, lineWidth: 0.75)
            )
        }
    }

    private func clientDetail(_ client: PairedClientInfo) -> String {
        var parts = [client.packsSummary]
        if !client.lastSeenIP.isEmpty { parts.append(client.lastSeenIP) }
        return parts.joined(separator: " · ")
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
                .accessibilityLabel("One-time pairing QR code")
        }
    }
}

private struct ManualTokenSheet: View {
    let controller: BridgeController
    let onClose: () -> Void

    @State private var name: String = ""
    @State private var selectedPacks: Set<String> = []
    @State private var mintedToken: String? = nil
    @State private var isCreating = false

    private var availablePackIDs: [String] {
        controller.toolPacks.packs.isEmpty
            ? ["web", "mac_workspace", "linux_vm", "phone", "memory", "dev_git", "apple_pim", "mac_media"]
            : controller.toolPacks.packs.map(\.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VZ.Space.lg) {
            HStack {
                Text(mintedToken == nil ? "Create Manual Client Token" : "Copy Client Token")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(VZ.Palette.ink)
                Spacer()
            }

            if let mintedToken {
                Text("This token is shown only once. vzrmcp stores only its SHA-256 hash.")
                    .font(VZ.Font.secondary)
                    .foregroundStyle(VZ.Palette.inkSecondary)

                VZCopyField(label: "Client Bearer Token", value: mintedToken) {
                    controller.copy(mintedToken, label: "Client token")
                }

                HStack {
                    Spacer()
                    Button("Done", action: onClose)
                        .buttonStyle(.borderedProminent)
                        .keyboardShortcut(.defaultAction)
                }
            } else {
                TextField("Client name (e.g. Cursor, Shortcuts, Test iPhone)", text: $name)
                    .textFieldStyle(.roundedBorder)

                DotCard("Allowed Tool Packs") {
                    VStack(spacing: 0) {
                        let items: [(id: String, name: String)] = controller.toolPacks.packs.isEmpty
                            ? [
                                ("web", "Web Research"),
                                ("mac_workspace", "Mac Workspace"),
                                ("linux_vm", "Linux Sandbox & Browser"),
                                ("phone", "Phone Control"),
                                ("memory", "Shared Memory"),
                                ("dev_git", "Developer & Git"),
                                ("apple_pim", "Apple PIM"),
                                ("mac_media", "Mac Media & Screen"),
                            ]
                            : controller.toolPacks.packs.map { ($0.id, $0.name) }
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, pack in
                            if index > 0 {
                                DotRule(color: VZ.Palette.hairline).padding(.vertical, VZ.Space.xs)
                            }
                            Toggle(pack.name, isOn: Binding(
                                get: { selectedPacks.contains(pack.id) },
                                set: { on in
                                    if on { selectedPacks.insert(pack.id) }
                                    else { selectedPacks.remove(pack.id) }
                                }
                            ))
                            .toggleStyle(.switch)
                            .tint(VZ.Palette.beacon)
                        }
                    }
                }

                HStack {
                    Spacer()
                    Button("Cancel", action: onClose)
                        .buttonStyle(.bordered)
                        .keyboardShortcut(.cancelAction)
                    Button("Create Token") {
                        isCreating = true
                        let packs = availablePackIDs.filter { selectedPacks.contains($0) }
                        let label = name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Manual MCP Client" : name
                        Task {
                            if let res = await controller.createManualClient(name: label, allowedPacks: packs) {
                                mintedToken = res.token
                            }
                            isCreating = false
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isCreating || selectedPacks.isEmpty)
                    .keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(VZ.Space.xl)
        .frame(width: 420)
        .background(VZ.Palette.ground)
        .onAppear {
            if selectedPacks.isEmpty {
                let enabled = controller.toolPacks.packs.filter(\.enabled).map(\.id)
                selectedPacks = Set(enabled.isEmpty ? availablePackIDs : enabled)
            }
        }
    }
}

private struct EditClientPacksSheet: View {
    let controller: BridgeController
    let client: PairedClientInfo
    let onClose: () -> Void

    @State private var selectedPacks: Set<String> = []
    @State private var isSaving = false

    private var availablePackIDs: [String] {
        controller.toolPacks.packs.isEmpty
            ? ["web", "mac_workspace", "linux_vm", "phone", "memory", "dev_git", "apple_pim", "mac_media"]
            : controller.toolPacks.packs.map(\.id)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: VZ.Space.lg) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Edit Tool Packs")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(VZ.Palette.ink)
                Text(verbatim: "\(client.name) · \(client.tokenPrefix)")
                    .font(VZ.Font.monoSmall)
                    .foregroundStyle(VZ.Palette.inkSecondary)
            }

            DotCard("Allowed Tool Packs", subtitle: "\(String(selectedPacks.count)) selected") {
                VStack(spacing: 0) {
                    let items: [(id: String, name: String)] = controller.toolPacks.packs.isEmpty
                        ? [
                            ("web", "Web Research"),
                            ("mac_workspace", "Mac Workspace"),
                            ("linux_vm", "Linux Sandbox & Browser"),
                            ("phone", "Phone Control"),
                            ("memory", "Shared Memory"),
                            ("dev_git", "Developer & Git"),
                            ("apple_pim", "Apple PIM"),
                            ("mac_media", "Mac Media & Screen"),
                        ]
                        : controller.toolPacks.packs.map { ($0.id, $0.name) }
                    ForEach(Array(items.enumerated()), id: \.element.id) { index, pack in
                        if index > 0 {
                            DotRule(color: VZ.Palette.hairline).padding(.vertical, VZ.Space.xs)
                        }
                        Toggle(pack.name, isOn: Binding(
                            get: { selectedPacks.contains(pack.id) },
                            set: { on in
                                if on { selectedPacks.insert(pack.id) }
                                else { selectedPacks.remove(pack.id) }
                            }
                        ))
                        .toggleStyle(.switch)
                        .tint(VZ.Palette.beacon)
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onClose)
                    .buttonStyle(.bordered)
                    .keyboardShortcut(.cancelAction)
                Button("Save Packs") {
                    isSaving = true
                    let ordered = availablePackIDs.filter { selectedPacks.contains($0) }
                    Task {
                        let ok = await controller.updateClientPacks(
                            id: client.id,
                            name: client.name,
                            allowedPacks: ordered
                        )
                        isSaving = false
                        if ok { onClose() }
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(isSaving || selectedPacks.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(VZ.Space.xl)
        .frame(width: 420)
        .background(VZ.Palette.ground)
        .onAppear {
            selectedPacks = Set(client.allowedPacks)
        }
    }
}
