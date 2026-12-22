# vzrmcp Wire Protocol Specification (`v1.0`)

vzrmcp exposes three consistent control interfaces backed by the exact same `phonecore` policy firewall and PII redaction pipeline:

| Interface | Endpoint / Transport | Auth | Primary Consumers |
| :--- | :--- | :--- | :--- |
| **Streamable HTTP MCP (`2025-11-25` / `2025-06-18`)** | `POST /mcp` | Paired client (`vzc_`) or Admin (`vz_`) Bearer token | LocalMCPKit iOS apps, Vezir iOS, remote MCP clients |
| **Stdio MCP (JSON-RPC 2.0)** | `phoned mcp` (stdin/stdout) | Local OS process | Claude Code, Codex, Cursor, local agents |
| **REST + Vezir Bridge Envelope** | `/api/v1/*` | Bearer required on all non-public routes when `VZRMCP_AUTH` is configured; host-admin routes require loopback + Admin token |

---

## HTTP Endpoints (`phoned serve`)

| Method | Path | Description |
| :--- | :--- | :--- |
| `GET` | `/` | Embedded interactive vzrmcp Live Web Console |
| `GET` | `/mcp` | Human-readable Streamable HTTP MCP discovery JSON |
| `POST` | `/mcp` | JSON-RPC 2.0 MCP endpoint (`initialize`, `notifications/initialized`, `tools/list`, `tools/call`, `prompts/list`, `prompts/get`, `resources/list`, `resources/read`) |
| `GET` | `/api/v1/health` | Daemon liveness & active transport summary |
| `GET` | `/api/v1/devices` | Lists all discovered CoreDevice iPhones, Simulators, iPhone Mirroring, and active transport |
| `POST` | `/api/v1/transport/select` | Switches the active live transport (`macos_continuity_mirror`, `simctl`, `coredevice`, `virtual_demo`) or picks a device with `{"device_id":"My iPhone"}` |
| `POST` | `/api/v1/observe` | Captures a PII-redacted `0..1000` normalized `ScreenSnapshot` (with live JPEG preview when available) |
| `POST` | `/api/v1/act` | Submits an `ActionCommand` through the deterministic Policy Firewall |
| `POST` | `/api/v1/task` | Runs an ordered `steps` plan in one call (same engine as the `phone_task` MCP tool) |
| `GET` | `/api/v1/discovery` | Safe unauthenticated metadata (includes `pairing_version: 2`, `pairing_endpoint`) |
| `POST` | `/api/v1/pairing/request` | Submit ephemeral v2 QR pairing request (`pair_id`, `pair_secret`, `client_name`, `device_model`, `app_bundle_id`); returns `request_id`, `poll_secret`, `verification_code` |
| `POST` | `/api/v1/pairing/poll` | Long-poll pairing decision (`request_id`, `poll_secret`); returns one-time `vzc_` client token on approval |
| `POST` / `DELETE` | `/api/v1/pairing/session` | **Admin (loopback + `vz_`):** start or cancel the active single-use QR session |
| `GET` | `/api/v1/pairing/requests` | **Admin (loopback + `vz_`):** active QR session metadata and pending pairing requests |
| `POST` | `/api/v1/pairing/decide` | **Admin (loopback + `vz_`):** approve (with `allowed_packs`) or reject a pairing request |
| `GET` | `/api/v1/clients` | **Admin (loopback + `vz_`):** list paired clients (metadata + prefix only, never token hashes) |
| `POST` | `/api/v1/clients/create` | **Admin (loopback + `vz_`):** mint a named revocable `vzc_` token (returned once) |
| `POST` | `/api/v1/clients/revoke` / `revoke_all` | **Admin (loopback + `vz_`):** revoke one or all paired client tokens |
| `GET` | `/api/v1/approvals` | Lists pending Policy Firewall approval tickets |
| `POST` | `/api/v1/approvals/decide` | **Admin (loopback + `vz_`):** approves or rejects a pending ticket (`{"ticket_id":"...","approve":true}`) |
| `GET` / `POST` | `/api/v1/vezir/envelope` | Native Vezir Bridge envelope (`heartbeat`, `tools_list`, `tool_call` → `tool_result`) |
| `GET` | `/api/v1/frame.jpg` | Latest live phone frame (see Preview stream below) |
| `GET` | `/api/v1/vm` | Linux VM machine status: runtime (Apple container CLI, image, port), state (`not_created`, `building_image`, `starting`, `running`, `stopped`, `error`), specs (2 CPUs, 2 GB RAM by default, Linux arm64, Chromium), shared `/workspace`, current browser page, `screen_rev` (ms of the last screen-changing browser action; refetch `/api/v1/vm/screen` only when it changes) and the last 8 commands (oldest → newest) |
| `POST` | `/api/v1/vm/start` | Build the VM image if needed and boot the Linux VM; poll `/api/v1/vm` until `state` is `running` |
| `POST` | `/api/v1/vm/stop` | Stop the Linux VM (the `/workspace` files and history stay on the Mac) |
| `POST` | `/api/v1/vm/exec` | Run a shell command in the VM: `{"command":"uname -a","timeout_s":30,"cwd":"sub"}` (timeout 1–120 s, output capped near 24 KB) |
| `POST` | `/api/v1/vm/browser` | Drive the VM's headless Chromium: `{"action":"open"\|"read"\|"click"\|"type"\|"scroll"\|"eval"\|"back"\|"reload", …}` |
| `GET` | `/api/v1/vm/screen` | Latest Chromium screenshot, 404 until the browser answers. Query: `w`/`h` (64–1920, longest side), `format=jpeg` (or `jpg`; WebP requests fall back to JPEG) or `png` (default, full 1280×800 when no size). Sends `ETag` + `Cache-Control: no-store`; `If-None-Match` returns `304 Not Modified`. Resized/transcoded variants are cached for 450 ms; JPEG quality 70 is ~5× smaller than PNG for the preview card. |
| `POST` | `/api/v1/vm/control` | Issues a time-boxed browser-input token `{ok, token, expires_in, scope:"vm-browser-input"}` (default 120 s, `VZRMCP_VM_CONTROL_TTL` 15–600). Intended for Vezir's full-screen preview after an explicit user confirmation. |
| `POST` | `/api/v1/vm/input` | Forwards one user-confirmed gesture with the token: `{"token":"…","action":"tap","x":500,"y":420}` (0..1000), `scroll` (`dy`), `type` (`text` up to 2000 chars), `key` (`Enter`, `Backspace`, `Tab`, `Escape`, arrows, `Home`, `End`), `back`, `reload`. Missing/expired token is rejected; every accepted input is audited and bumps `screen_rev`. |
| `POST` | `/api/v1/vm/task` | REST equivalent of MCP `vm_task`: ordered VM plan (`steps`, 1–24) in one call; also available over MCP as `vm_task`. |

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
| `phone_policy_status` | `true` | `false` | List pending human-approval tickets (approvals are performed only in the Mac app) |
| `vm_status` | `true` | `false` | Linux VM machine on the Mac: state, specs, `/workspace`, browser page and recent commands |
| `vm_start` | `false` | `false` | Build the image if needed (first time, minutes) and boot the Linux VM (Apple container) |
| `vm_stop` | `false` | `false` | Stop the Linux VM; `/workspace` files stay on the Mac |
| `vm_exec` | `false` | `false` | Run a non-interactive shell command inside the VM (`command`, optional `timeout_s`, `cwd`) |
| `vm_read_file` | `true` | `false` | Read a text file from `/workspace` (relative path, up to 200 KB) |
| `vm_write_file` | `false` | `false` | Write a text file (up to 200 KB) into `/workspace` |
| `vm_list_files` | `true` | `false` | List files and folders under `/workspace` |
| `browser_open` | `false` | `false` | Open a URL in the VM's headless Chromium (visible in Vezir's preview card) |
| `browser_read` | `true` | `false` | Read the current page's url, title and visible text |
| `browser_click` | `false` | `false` | Click an element by CSS `selector` or visible `text` |
| `browser_type` | `false` | `false` | Fill a field (`selector` or `text`) with `value`; `submit` presses Enter |
| `browser_scroll` | `false` | `false` | Scroll the page by `dy` pixels |
| `browser_eval` | `false` | `false` | Evaluate JavaScript in the page and return its JSON result |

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

### Linux VM sandbox (Apple containers)

`phoned serve` can run one persistent Linux VM machine in **Apple `container` micro-VMs** (no Docker, `linux/arm64`): Debian with a Python 3.12 shell and headless Chromium (Playwright). The image `vzrmcp-linux-vm:latest` is built on first start from `crates/phoned/assets/linux_vm/Dockerfile` (`container build --dns 1.1.1.1`; a few minutes, one time). The VM runs with 2 CPUs, 2 GB RAM by default and `--dns 1.1.1.1`; `/workspace` is bind-mounted from `~/Library/Application Support/vzrmcp/VirtualMachine/workspace`, and `.vzrmcp/browser_bridge.py` (embedded in `crates/phoned/src/linux_vm.rs`) is the container's main process. The browser bridge listens on container port 9223, published **only on `127.0.0.1:9223`** of the Mac. The most recent 8 commands persist in `VirtualMachine/history.json` (oldest → newest in `machine.history`) and every VM/browser/control/lifecycle event is appended to `VirtualMachine/audit.jsonl` (source, command, exit code, duration, ok, output tail). Override the state folder with `VZRMCP_VM_DIR`, the loopback bridge port with `VZRMCP_VM_BRIDGE_PORT`, CPU/RAM with `VZRMCP_VM_CPUS` (1–8, default 2) and `VZRMCP_VM_MEMORY_MB` (256–16384, default 2048; the macOS app passes its RAM menu choice — persisted as `vzrmcp.vm.memoryMB` — as this env var and restarts the VM to apply it), and idle auto-stop with `VZRMCP_VM_IDLE_SECS` (default 1200; 0 disables; screen polling counts as activity). `.vzrmcp/` on the shared workspace is reserved for vzrmcp helpers: file tools reject it and `vm_exec` refuses commands that mention it. `machine.policy` reports the workspace-sandbox classification and per-tool classes. Tools: the 13 `vm_*` / `browser_*` entries above plus the composite `vm_task` MCP tool; REST: `/api/v1/vm*`.

The first start prefers a prebuilt image tar (`VirtualMachine/linux-vm-image.tar` or `VZRMCP_VM_IMAGE_TAR`) and calls `container image load --input`, building from the Dockerfile only when no tar is present. Create one with `scripts/build-linux-vm-image.sh` (the current image tar is ~464 MB). The macOS bridge also keeps a warm CoreDevice HID worker (`crates/phoned/assets/hid_worker.py`) holding one userspace RSD tunnel + Indigo HID service open, so repeated taps/swipes/buttons skip per-action tunnel startup (falls back to the CLI if the worker fails; typing still uses the universal-HID CLI path).

MCP additions: `initialize` advertises `prompts` and `resources`; `prompts/list` returns `linux_vm_guide` plus one `phone_recipe_<key>` prompt per saved recipe, and `resources/list` exposes `vzrmcp://linux-vm/status`, `vzrmcp://linux-vm/guide`, `vzrmcp://linux-vm/screen` (PNG blob) and `vzrmcp://phone/recipes`. Every tool definition carries an object `outputSchema`, and `tools/call` includes `structuredContent` alongside the text payload for object results. This module is separate from the `phone_*` tools: it does not touch the Policy Firewall and never automates the phone. Setup once: `brew install container` and `container system kernel set --recommended`.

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
