# LocalMCPKit

Zero-dependency, **100% App-Store-safe** Swift 6 Package for connecting any iOS 18+ (or macOS 15+) local AI agent app to **`vzrmcp`** — or any other Streamable HTTP MCP server (`2025-11-25` / `2025-06-18`) on the local Wi-Fi network.

## Features

- **Zero-config Bonjour discovery** (`MCPBonjourDiscovery`) for `_mcp._tcp` servers with TXT metadata (`path`, `version`, `app`, `packs`).
- **Universal pairing parser & v2 approval handshake** (`MCPPairingPayload.parse` + `LocalMCPClient.completePairing`) supporting ephemeral v2 QR JSON payloads (`pair_url`, `pair_id`, `code`), `vzrmcp://pair?...` / `mcp://pair?...` deep links, and plain HTTP/HTTPS URLs.
- **Streamable HTTP MCP client** (`actor LocalMCPClient`) with Bearer auth, `Mcp-Session-Id` tracking, protocol version negotiation (`2025-11-25` / `2025-06-18`), `ping`, `tools/list`, `tools/call`, `prompts/list`, `resources/list`, `/api/v1/discovery`, and `/api/v1/approvals`.
- **LLM tool schema exporters**: `.openAIFunctionDefinition()` (for MLX / llama.cpp / OpenAI-compatible loops) and `.anthropicToolDefinition()`.
- **Policy Firewall approval detection**: `result.pendingApproval` automatically extracts approval tickets when a sensitive Mac or phone action pauses for user review.
- **Drop-in SwiftUI picker** (`MCPServerPickerView`, `MCPConnectionStatusRow`).

## Add via SwiftPM

Add the local package path or Git URL:

```swift
dependencies: [
    .package(url: "https://github.com/Mesutcydev/vzrmcp.git", from: "1.0.0"),
]
```

And select the `LocalMCPKit` library product located under `apple/LocalMCPKit` (or add `apple/LocalMCPKit` directly as a local Swift Package).

## Required iOS `Info.plist` Keys

```xml
<key>NSLocalNetworkUsageDescription</key>
<string>Discover and connect to local MCP tool hubs on your Wi-Fi network.</string>
<key>NSBonjourServices</key>
<array>
    <string>_mcp._tcp</string>
</array>
```

## 10-Line Quickstart

```swift
import LocalMCPKit

// 1. Discover nearby vzrmcp hubs on Wi-Fi (or scan QR / parse vzrmcp://pair?...)
let discovery = MCPBonjourDiscovery()
discovery.start()

// 2. Complete v2 QR pairing handshake (waits for approval prompt on Mac) & connect
let payload = MCPPairingPayload.parse(scannedQRString)!
let (approved, client) = try await LocalMCPClient.completePairing(
    from: payload,
    clientName: "My iOS Agent",
    onAwaitingApproval: { code in print("Confirm code \(code) on your Mac") }
)
let info = try await client.connect()

// 3. Export schemas to your local 3B-8B model
let tools = try await client.listTools()
let openAISchemas = tools.map { $0.openAIFunctionDefinition() }

// 4. Call a tool & handle Policy Firewall pauses gracefully
let result = try await client.callTool(name: "web_search", arguments: ["query": "Swift 6", "max_results": 3])
if let ticket = result.pendingApproval {
    print("Waiting for approval on Mac: \(ticket.reason) (\(ticket.ticketId))")
} else {
    print(result.text)
}
```

## App Store Review Checklist

`LocalMCPKit` uses **only** `Foundation`, `Observation`, and optional `SwiftUI` — zero private APIs, zero shell spawning, zero dynamic code execution, and zero sideload dependencies. Make sure your app:
1. Explains clearly in `NSLocalNetworkUsageDescription` why local Wi-Fi access is used.
2. Stores pairing Bearer tokens in the iOS **Keychain** (not `UserDefaults`).
3. Surfaces `result.pendingApproval` clearly to the user when a host action awaits confirmation in `vzrmcp`.
