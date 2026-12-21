#if canImport(SwiftUI)
import SwiftUI

/// Drop-in SwiftUI picker for discovering and pairing a local MCP server on Wi-Fi.
public struct MCPServerPickerView: View {
    public let onConnect: (MCPPairingPayload, MCPServerInfo) -> Void

    @State private var discovery = MCPBonjourDiscovery()
    @State private var selectedURL: String = ""
    @State private var selectedName: String = "vzrmcp"
    @State private var bearerToken: String = ""
    @State private var pairingText: String = ""
    @State private var loadedPayload: MCPPairingPayload?
    @State private var awaitingCode: String?
    @State private var isTesting: Bool = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    public init(onConnect: @escaping (MCPPairingPayload, MCPServerInfo) -> Void) {
        self.onConnect = onConnect
    }

    public var body: some View {
        Form {
            Section("Nearby on Wi-Fi") {
                if discovery.discoveredServers.isEmpty {
                    HStack(spacing: 10) {
                        ProgressView()
                            .controlSize(.small)
                        Text(discovery.isSearching ? "Searching for _mcp._tcp servers…" : "No local servers found.")
                            .foregroundStyle(.secondary)
                    }
                } else {
                    ForEach(discovery.discoveredServers) { server in
                        Button {
                            selectedName = server.name
                            selectedURL = server.url.absoluteString
                            statusMessage = nil
                            errorMessage = nil
                        } label: {
                            MCPConnectionStatusRow(endpoint: server, isSelected: selectedURL == server.url.absoluteString)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            Section("Paste Pairing Link or QR Payload") {
                TextField("vzrmcp://pair?… or JSON", text: $pairingText)
                    .autocorrectionDisabled()
                Button("Parse Payload") {
                    guard let parsed = MCPPairingPayload.parse(pairingText) else {
                        errorMessage = "Could not parse pairing link or QR JSON."
                        return
                    }
                    selectedName = parsed.name
                    selectedURL = parsed.url.absoluteString
                    bearerToken = parsed.bearerToken ?? ""
                    loadedPayload = parsed
                    awaitingCode = nil
                    errorMessage = nil
                    statusMessage = parsed.requiresPairingHandshake
                        ? "Ready to pair with \(parsed.name) (code \(parsed.verificationCode ?? "—"))"
                        : "Loaded \(parsed.name)"
                }
                .disabled(pairingText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Section("Connection Details") {
                TextField("Name", text: $selectedName)
                TextField("http://192.168.1.x:7740/mcp", text: $selectedURL)
                    .autocorrectionDisabled()
                SecureField("Bearer token", text: $bearerToken)

                Button {
                    Task { await testAndConnect() }
                } label: {
                    if isTesting {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Test & Connect")
                    }
                }
                .disabled(isTesting || URL(string: selectedURL) == nil)
            }

            if let awaitingCode {
                Section {
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Waiting for Mac approval…")
                                .font(.body.weight(.medium))
                            Text(verbatim: "Confirm code \(awaitingCode) in vzrmcp.")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            if let statusMessage {
                Section {
                    Label(statusMessage, systemImage: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                }
            }
            if let errorMessage {
                Section {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.red)
                }
            }
        }
        .onAppear { discovery.start() }
        .onDisappear { discovery.stop() }
    }

    @MainActor
    private func testAndConnect() async {
        guard let url = URL(string: selectedURL.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            errorMessage = "Enter a valid http:// or https:// MCP URL."
            return
        }
        isTesting = true
        errorMessage = nil
        statusMessage = nil
        awaitingCode = nil
        defer {
            isTesting = false
            awaitingCode = nil
        }

        let token = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate: MCPPairingPayload
        if let loaded = loadedPayload, loaded.url == url, loaded.requiresPairingHandshake {
            candidate = loaded
        } else {
            candidate = MCPPairingPayload(
                name: selectedName.isEmpty ? (url.host ?? "MCP Server") : selectedName,
                url: url,
                bearerToken: token.isEmpty ? nil : token
            )
        }
        do {
            let (approvedPairing, client) = try await LocalMCPClient.completePairing(
                from: candidate,
                onAwaitingApproval: { code in
                    Task { @MainActor in awaitingCode = code }
                }
            )
            let info = try await client.connect()
            statusMessage = "Connected to \(info.name) v\(info.version)"
            onConnect(approvedPairing, info)
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

/// Compact row displaying a discovered MCP server and its advertised tool packs.
public struct MCPConnectionStatusRow: View {
    public let endpoint: MCPServerEndpoint
    public let isSelected: Bool

    public init(endpoint: MCPServerEndpoint, isSelected: Bool = false) {
        self.endpoint = endpoint
        self.isSelected = isSelected
    }

    public var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(endpoint.name)
                        .font(.body.weight(.medium))
                    if let version = endpoint.version {
                        Text(verbatim: "v\(version)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Text(verbatim: endpoint.url.absoluteString)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if !endpoint.packs.isEmpty {
                    Text(verbatim: endpoint.packs.joined(separator: " · "))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
            if isSelected {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.tint)
            }
        }
        .contentShape(Rectangle())
    }
}
#endif
