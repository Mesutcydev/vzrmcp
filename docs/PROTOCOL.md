# vzrmcp Wire Protocol Specification (`v1.0`)

vzrmcp exposes three consistent control interfaces backed by the exact same `phonecore` policy firewall and PII redaction pipeline:

| Interface | Endpoint / Transport | Auth | Primary Consumers |
| :--- | :--- | :--- | :--- |
| **Streamable HTTP MCP (`2025-06-18`)** | `POST /mcp` | Optional `Authorization: Bearer <token>` | Vezir iOS (`Settings › Connections`), remote MCP clients |
| **Stdio MCP (JSON-RPC 2.0)** | `phoned mcp` (stdin/stdout) | Local OS process | Claude Code, Codex, Cursor, local agents |
| **REST + Vezir Bridge Envelope** | `/api/v1/*` | Bearer required for non-loopback callers when a token is configured; loopback (desktop app, web console) is exempt |

---

## HTTP Endpoints (`phoned serve`)

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/` | Embedded interactive vzrmcp Live Web Console |
| `GET` | `/mcp` | Human-readable Streamable HTTP MCP discovery JSON |
| `POST` | `/mcp` | JSON-RPC 2.0 MCP endpoint (`initialize`, `notifications/initialized`, `tools/list`, `tools/call`) |
| `GET` | `/api/v1/health` | Daemon liveness & active transport summary |
| `GET` | `/api/v1/devices` | Lists all discovered CoreDevice iPhones, Simulators, iPhone Mirroring, and active transport |
| `POST` | `/api/v1/transport/select` | Switches the active live transport (`macos_continuity_mirror`, `simctl`, `coredevice`, `virtual_demo`) or picks a device with `{"device_id":"xoxo7"}` |
| `POST` | `/api/v1/observe` | Captures a PII-redacted `0..1000` normalized `ScreenSnapshot` (with live JPEG preview when available) |
| `POST` | `/api/v1/act` | Submits an `ActionCommand` through the deterministic Policy Firewall |
| `POST` | `/api/v1/task` | Runs an ordered `steps` plan in one call (same engine as the `phone_task` MCP tool) |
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
| `phone_select_transport` | `false` | `false` | Switch active live driver (`macos_continuity_mirror`, `simctl`, `coredevice`, `virtual_demo`) or pick a specific connected device with `device_id` (UDID or name) |
| `phone_observe` | `true` | `false` | Capture redacted `ScreenSnapshot` + `4×8` tile diff from active live device |
| `phone_act` | `false` | `false` | Execute ONE action (`open_url`, `launch_app`, `tap`, `long_press`, `swipe`, `scroll`, `type_text`, `press_button`, `wait`) via Policy Firewall |
| `phone_task` | `false` | `false` | Run an ordered plan of steps in ONE call, with fresh observations between steps (`tap_text`, `type_text` + `into`, `scroll`, `wait`, `observe`, `wait_for_text`, `assert_text`, `scroll_to_text`) |
| `phone_recipe_list` | `true` | `false` | List saved named `phone_task` recipes (`~/Library/Application Support/vzrmcp/recipes.json`) |
| `phone_recipe_save` | `false` | `false` | Save or replace a recipe (`name`, optional `description`, `steps` 1–20) |
| `phone_recipe_run` | `false` | `false` | Run a saved recipe by name through the same Policy Firewall |
| `phone_recipe_delete` | `false` | `true` | Delete a saved recipe by name |
| `phone_approve` | `false` | `true` | Approve or reject a pending Policy Firewall ticket |
| `phone_policy_status` | `true` | `false` | List pending human-approval tickets |

### Multi-step `phone_task`

Agents that switch apps lose foreground on the same phone (for example Vezir driving its own iPhone through vzrmcp), so the whole task must be one tool call. `phone_task` takes `{"steps": [...]}` and executes every step in order; a step that the Policy Firewall pauses or that fails stops the plan and is reported with its verdict/ticket. Each step is a normal action object plus three conveniences:

| Step | Fields | Behavior |
| :--- | :--- | :--- |
| `tap_text` | `text` | Observes the screen and taps the enabled element whose label contains `text` (exact match wins, then shortest label) |
| `type_text` | `text`, optional `submit`, optional `into` | With `into`, observes, taps the field whose label contains it, then types |
| `scroll` | `direction` (`down` default, `up`, `left`, `right`), `amount` 0..1000 | Page-style scroll around the screen center |
| `wait_for_text` | `text`, `timeout_ms` (default 6000, max 15000) | Polls fresh observations until a visible label contains `text`; fails the plan if it never appears |
| `assert_text` | `text`, `timeout_ms` (default 1200, max 15000) | Like `wait_for_text`, but a quick screen assertion: fails the step when the expected label is absent |
| `scroll_to_text` | `text`, `direction` (default `down`), `max_scrolls` (default 3, max 8) | Swipes until an element containing `text` appears, reports how many scrolls it took |

### Recipes

`phone_recipe_save` stores a named `steps` array in `~/Library/Application Support/vzrmcp/recipes.json` (override with `VZRMCP_RECIPES_PATH`). `phone_recipe_list` enumerates them, `phone_recipe_run` executes one by name through `run_task` + the Policy Firewall, and `phone_recipe_delete` removes it. Recipe names are matched case-insensitively; up to 50 recipes, 20 steps each.

```json
{"steps":[
  {"action":"launch_app","app":"maps"},
  {"action":"wait","duration_ms":2500},
  {"action":"type_text","text":"coffee","into":"Search"},
  {"action":"observe"}
]}
```

The result reports `ok`, `completed`/`total`, per-step `executed` + `verdict`/`outcome`, and a final `elements` summary. `POST /api/v1/task` accepts the same `steps` argument.

On a physical iPhone over CoreDevice, touch/drag/buttons/typing are injected headlessly through CoreDevice HID by `pymobiledevice3` (`pipx install pymobiledevice3`); if it is not installed vzrmcp falls back to an open Xcode DeviceHub or iPhone Mirroring window.
