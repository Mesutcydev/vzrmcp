# PhoneLoom Wire Protocol Specification (`v1.0`)

PhoneLoom exposes three consistent control interfaces backed by the exact same `phonecore` policy firewall and PII redaction pipeline:

| Interface | Endpoint / Transport | Auth | Primary Consumers |
| :--- | :--- | :--- | :--- |
| **Streamable HTTP MCP (`2025-06-18`)** | `POST /mcp` | Optional `Authorization: Bearer <token>` | Vezir iOS (`Settings › Connections`), remote MCP clients |
| **Stdio MCP (JSON-RPC 2.0)** | `phoned mcp` (stdin/stdout) | Local OS process | Claude Code, Codex, Cursor, local agents |
| **REST + Vezir Bridge Envelope** | `/api/v1/*` | Optional Bearer on `/api/v1/vezir/envelope` | Web Console, custom Mac/Linux/Web apps, Vezir Bridge |

---

## HTTP Endpoints (`phoned serve`)

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/` | Embedded interactive PhoneLoom Live Web Console |
| `GET` | `/mcp` | Human-readable Streamable HTTP MCP discovery JSON |
| `POST` | `/mcp` | JSON-RPC 2.0 MCP endpoint (`initialize`, `notifications/initialized`, `tools/list`, `tools/call`) |
| `GET` | `/api/v1/health` | Daemon liveness & active transport summary |
| `GET` | `/api/v1/devices` | Lists all discovered CoreDevice iPhones, Simulators, iPhone Mirroring, and active transport |
| `POST` | `/api/v1/transport/select` | Switches the active live transport (`macos_continuity_mirror`, `simctl`, `coredevice`, `virtual_demo`) |
| `POST` | `/api/v1/observe` | Captures a PII-redacted `0..1000` normalized `ScreenSnapshot` (with live JPEG preview when available) |
| `POST` | `/api/v1/act` | Submits an `ActionCommand` through the deterministic Policy Firewall |
| `GET` | `/api/v1/approvals` | Lists pending Policy Firewall approval tickets |
| `POST` | `/api/v1/approvals/decide` | Approves or rejects a pending ticket (`{"ticket_id":"...","approve":true}`) |
| `GET` / `POST` | `/api/v1/vezir/envelope` | Native Vezir Bridge envelope (`heartbeat`, `tools_list`, `tool_call` → `tool_result`) |

---

## Canonical `ScreenSnapshot` Schema

All coordinates use a resolution-independent **`0..1000` normalized grid** (`[x1, y1, x2, y2]`):

```json
{
  "version": "1.0",
  "device_id": "virtual-iphone-27",
  "transport": "coredevice_hid",
  "frame_seq": 12,
  "screen_hash": "tile4x8:cb6f959894a02135",
  "changed_tiles": [9, 10],
  "active_app": "com.example.shop",
  "redactions": [
    { "kind": "otp_code", "box": [60, 260, 940, 330] }
  ],
  "elements": [
    {
      "ref": "e1",
      "role": "button",
      "label": "Search Catalog",
      "box": [60, 140, 940, 220],
      "source": "ax",
      "enabled": true
    }
  ]
}
```

---

## MCP Tool Catalog

| Tool Name | `readOnlyHint` | `destructiveHint` | Description |
| :--- | :---: | :---: | :--- |
| `phone_list_devices` | `true` | `false` | Enumerate connected iPhones, Simulators, iPhone Mirroring, and capability flags |
| `phone_select_transport` | `false` | `false` | Switch active live driver (`macos_continuity_mirror`, `simctl`, `coredevice`, `virtual_demo`) |
| `phone_observe` | `true` | `false` | Capture redacted `ScreenSnapshot` + `4×8` tile diff from active live device |
| `phone_act` | `false` | `false` | Execute `tap`, `swipe`, `type_text`, `launch_app`, `press_button`, or `wait` via Policy Firewall |
| `phone_approve` | `false` | `true` | Approve or reject a pending Policy Firewall ticket |
| `phone_policy_status` | `true` | `false` | List pending human-approval tickets |
