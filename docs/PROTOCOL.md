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
| `GET` | `/api/v1/frame.jpg` | Latest live phone frame (see Preview stream below) |
| `GET` | `/api/v1/models` | Linux VM model catalog: per-model state (`not_downloaded`, `downloading`, `pulling_image`, `starting`, `ready`, `stopped`, `error`), download progress, runtime availability and the OpenAI-compatible base URL |
| `POST` | `/api/v1/models/start` | Start a catalog model in its own Apple-container Linux VM (`{"id":"qwen2.5-1.5b"}`); first start downloads the GGUF and the llama.cpp image in the background |
| `POST` | `/api/v1/models/stop` | Stop a model's Linux VM (`{"id":"qwen2.5-1.5b"}`) or cancel its download |
| `GET` | `/api/v1/models/logs?id=<id>&lines=<n>` | Trailing logs from the model VM container (or the download/image-pull log) |

### Live preview stream (`GET /api/v1/frame.jpg`)

- **Cache, not capture per poll:** `observe` publishes its own JPEG into a shared preview cache; other requests are served from it. At most one capture runs per 450 ms window, and concurrent pollers reuse the same result.
- **ETag / 304:** every frame carries `ETag`. Send `If-None-Match` to receive `304 Not Modified` (no body) while the screen is unchanged.
- **Headers:** `X-Vzrmcp-Device` and `X-Vzrmcp-Device-Id` name the active device, `X-Vzrmcp-Frame` is the frame sequence, `X-Vzrmcp-Overlay` describes the action drawn on the frame (`tap:x:y`, `box:x1:y1:x2:y2`, `swipe:x1:y1:x2:y2` on the 0..1000 grid), and `X-Vzrmcp-Redactions` lists masked regions (`kind:x1:y1:x2:y2;...`, including `secure` boxes).
- **Device guard:** optional `?device_id=<id-or-name>` returns `409 Conflict` if that device is not active, so a card never shows another phone.
- **Privacy:** non-loopback callers receive `423 Locked` while a secure field or redacted region is on screen; no frame pixels are served or retained for that screen.
- **No pairing change:** the endpoint uses the same `--token` / `VZRMCP_AUTH` Bearer auth as the rest of `/api/v1/*` (required for non-loopback when configured).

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
| `model_vm_list` | `true` | `false` | List LLM models runnable in Apple-container Linux VMs (states, resources, OpenAI-compatible base URL) |
| `model_vm_start` | `false` | `false` | Start a catalog model in its own Linux VM and expose `/v1` (downloads the GGUF + llama.cpp image on first use) |
| `model_vm_stop` | `false` | `false` | Stop a model VM (or cancel its download); the downloaded model stays on disk |
| `model_vm_logs` | `true` | `false` | Show recent logs from a model VM / its download or image pull |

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

### Linux VM models (Apple containers)

`phoned serve` can host local GGUF models in **Apple `container` micro-VMs** (no Docker): one VM per model running `ghcr.io/ggml-org/llama.cpp:server` on `linux/arm64`, with the model bind-mounted read-only from `~/Library/Application Support/vzrmcp/Models` (override `VZRMCP_MODELS_DIR`). Each VM publishes port `7755` (override `VZRMCP_MODEL_PORT`) and serves the OpenAI-compatible API at `http://<mac-lan-ip>:7755/v1`, protected by the bridge bearer token (`--api-key`). The catalog lives in `crates/phoned/src/models.rs` (`qwen2.5-1.5b`, `qwen2.5-3b`, `qwen2.5-7b`); `model_vm_start`/`-stop`/`-logs`/`-list` are the MCP tools and `/api/v1/models*` the REST equivalents. This module is separate from `phone_*` tools: it does not touch the Policy Firewall. Setup once: `brew install container` and `container system kernel set --recommended`.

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
