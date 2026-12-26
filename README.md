# vzrmcp

**Universal local MCP tool hub for iOS AI agent apps & clean-room phone-use engine** — zero-dependency Rust core, Bonjour `_mcp._tcp` discovery, toggleable Tool Packs (Web Research, Mac Workspace, Linux Sandbox & Browser, Phone Control), native macOS 15+ SwiftUI hub, deterministic 4-tier Policy Firewall, App-Store-safe **`LocalMCPKit`** Swift 6 package for iOS, and Developer ID notarization pipeline.

[![License: MIT](https://img.shields.io/badge/license-MIT-2ea44f.svg)](LICENSE)
[![Rust: Zero-Deps](https://img.shields.io/badge/rust-zero%20external%20deps-f74c00.svg)](crates/phonecore)
[![Swift: 6.0+](https://img.shields.io/badge/swift-6.0%2B-F05138.svg)](apple/LocalMCPKit)
[![MCP: 2025-11-25](https://img.shields.io/badge/MCP-Streamable%20HTTP%20%2B%20stdio-3b82f6.svg)](docs/PROTOCOL.md)
[![Platforms: macOS | Linux | iOS](https://img.shields.io/badge/platforms-macOS%20%7C%20Linux%20%7C%20iOS-34d399.svg)](#platform-support)

> **New to developer tools?** Start with **[How to Use vzrmcp](docs/HOW_TO_USE.md)**.
> **Building an iOS AI agent app?** Embed **[`apple/LocalMCPKit`](apple/LocalMCPKit/README.md)** (zero dependencies, 100% App-Store-safe).
> **Shipping macOS builds?** See **[Developer ID & Notarization Guide](docs/DISTRIBUTION.md)**.

<p align="center">
  <a href="https://mesutcydev.github.io/vzrmcp/video/vzrmcp-promo.mp4"><img src="docs/video/vzrmcp-promo-play.jpg" width="360" alt="Watch the 33-second vzrmcp promo video"></a>
</p>

## Universal Tool Packs (`v1.1.0`)

On-device iOS models (3B–8B) have tight context windows. Toggle packs individually in **vzrmcp → Tools** (persisted in `~/Library/Application Support/vzrmcp/config.json`) to expose only what each agent needs. The 4 core packs default **ON**; the 4 opt-in packs default **OFF**:

| Pack | Tools | Default | Safety & Notes |
| :--- | :--- | :---: | :--- |
| **Web Research** | `web_search`, `web_fetch`, `web_rss_fetch` | ON | SSRF-protected (public IPs only, DNS-pinned every hop), HTML → Markdown with links, RSS/Atom |
| **Mac Workspace** | `mac_list_files`, `mac_read_file`, `mac_read_document`, `mac_search_files`, `mac_spotlight_search`, `mac_write_file`, `mac_edit_file`, `mac_clipboard_read`, `mac_clipboard_write`, `mac_run_shortcut`, `mac_notify`, `mac_system_info`, `mac_open` | ON | Strictly confined to user-shared folders (canonical symlink guard); writes/edits, Shortcuts, and open require Policy Firewall approval |
| **Linux Sandbox & Browser** | `vm_*`, `browser_*`, `vm_task` | ON | Apple `container` arm64 micro-VM with Python 3.12, workspace edit/delete, headless Chromium & `browser_elements` |
| **Phone Control** | `phone_*` | ON | iPhone Mirroring, CoreDevice & Simulator automation behind the 4-tier Policy Firewall |
| **Shared Memory** | `memory_save`, `memory_search`, `memory_list`, `memory_delete` | OFF | Persistent cross-agent store (`0o600` JSON) shared between iOS and desktop agents |
| **Developer & Git** | `git_status`, `git_diff`, `git_log`, `git_commit`, `mac_run_command` | OFF | Scoped to shared folders; commits (Medium) and shell commands (High) require approval |
| **Apple PIM** | `mac_calendar_*`, `mac_reminders_*`, `mac_notes_*` | OFF | Calendar, Reminders, and Apple Notes via JXA (`argv`-safe); all writes require approval |
| **Mac Media & Screen** | `mac_screen_read`, `mac_media_control` | OFF | Vision OCR with local PII redaction; Music/Spotify & system volume control |

**Zero-config discovery & auto-updates**: When Wi-Fi LAN access is on, `vzrmcp` advertises `_mcp._tcp` over Bonjour with TXT metadata (`path=/mcp`, `version=1.1.0`, `packs=...`) and exposes unauthenticated capability metadata at `GET /api/v1/discovery`. The macOS app includes **Sparkle 2** automatic updates signed with EdDSA via [`docs/appcast.xml`](https://mesutcydev.github.io/vzrmcp/appcast.xml).

## Downloads (`v1.1.0`)

| Download | Platform | What's Inside |
| :--- | :--- | :--- |
| **[`vzrmcp-v1.1.0-arm64.dmg`](https://github.com/Mesutcydev/vzrmcp/releases/download/v1.1.0/vzrmcp-v1.1.0-arm64.dmg)** | **macOS 15+ (Apple Silicon)** | **Apple Notarized & Stapled** installer DMG (Developer ID signed, Hardened Runtime, Sparkle 2 auto-updates) — drag `vzrmcp.app` to Applications |
| **[`vzrmcp-v1.1.0-arm64.zip`](https://github.com/Mesutcydev/vzrmcp/releases/download/v1.1.0/vzrmcp-v1.1.0-arm64.zip)** | macOS 15+ (Apple Silicon) | Notarized & stapled `vzrmcp.app` archive (also used by Sparkle `appcast.xml`) |
| **[`LocalMCPKit-v1.0.0-handoff.zip`](https://github.com/Mesutcydev/vzrmcp/releases/download/v1.0.0/LocalMCPKit-v1.0.0-handoff.zip)** | **iOS 18+ / macOS 15+ (Swift 6)** | Standalone **App-Store-safe** `LocalMCPKit` SwiftPM package + `HANDOFF.md` developer integration guide (Bonjour `_mcp._tcp`, pairing parser, Streamable HTTP MCP client, SwiftUI picker) |
| **[`SHA256SUMS.txt`](https://github.com/Mesutcydev/vzrmcp/releases/download/v1.1.0/SHA256SUMS.txt)** | All | SHA-256 verification checksums |


![vzrmcp macOS app](docs/screenshots/v1-tools-dark.jpg)

*The macOS app uses a single unified native macOS 15 interface (`NavigationSplitView` sidebar, unified toolbar with active device switcher, native `Settings` window `⌘,`, and vibrant translucent `MenuBarExtra` popover) that adapts automatically to Light, Dark, and High Contrast appearances. Closing the window keeps `phoned` running quietly in the menu bar at 0% idle CPU via Server-Sent Events (`/api/v1/events`) instead of polling.*
---

## Linux VM sandbox with a browser (Apple containers, no Docker)

vzrmcp can run a **Linux VM machine on your Mac** with Apple's native `container` runtime — no Docker Desktop, no Python on the host — and let **Vezir's API models and on-device models use it**: run shell commands, read and write files, and drive a headless Chromium browser (open pages, click, type, scroll, read text) through MCP tools. The VM's browser screen appears live in Vezir's preview card and expands to full screen.

- **The machine:** one persistent Linux VM (`vzrmcp-linux-vm`, Debian, `linux/arm64`) in an Apple container micro-VM — 2 CPUs, 2 GB RAM (default; pick 1–8 GB from the RAM menu in the app), a Python 3.12 shell and headless Chromium driven by Playwright. The first start builds its image (`vzrmcp-linux-vm:latest`, a few minutes); later starts take seconds. Requires `brew install container` and `container system kernel set --recommended` once.
- **Workspace:** `/workspace` is shared with the Mac at `~/Library/Application Support/vzrmcp/VirtualMachine/workspace`; files and the last 8 commands persist across stops and bridge restarts.
- **Browser bridge:** a small HTTP server inside the VM (port 9223, published **loopback-only** on the Mac) exposes Chromium to the daemon; screenshots are served to the iPhone through `/api/v1/vm/screen` with the bridge bearer token, never directly.
- **MCP tools** for Vezir and desktop agents (13): `vm_status`, `vm_start`, `vm_stop`, `vm_exec`, `vm_read_file`, `vm_write_file`, `vm_list_files`, `browser_open`, `browser_read`, `browser_click`, `browser_type`, `browser_scroll`, `browser_eval` (24 tools including the 11 `phone_*` tools).
- **In Vezir:** open the vzrmcp connection — a **Linux VM machine** block lists the specs and how to use it; ask any API model or the on-device model “Open example.com in the Linux VM and tell me what it says” or “Run uname -a in the Linux VM”. The preview card shows the VM's browser live; tap it for full screen.

```bash
curl -s http://127.0.0.1:7740/api/v1/vm                        # machine state, specs, browser page, recent commands
curl -s -X POST http://127.0.0.1:7740/api/v1/vm/start          # boot it (builds the image on first start)
curl -s -X POST http://127.0.0.1:7740/api/v1/vm/exec \
     -H 'Content-Type: application/json' -d '{"command":"uname -a"}'
curl -s -X POST http://127.0.0.1:7740/api/v1/vm/browser \
     -H 'Content-Type: application/json' -d '{"action":"open","url":"example.com"}'
curl -s -o screen.png http://127.0.0.1:7740/api/v1/vm/screen    # latest browser screen (PNG)
```

## Why vzrmcp Exists

Most iPhone automation tools hardcode a single brittle driver, send unredacted full-resolution screenshots (including 2FA codes and passwords) to cloud LLMs on every tap, and rely on prompt instructions for safety. **vzrmcp** is designed from scratch as a clean-room architecture addressing all five gaps:

| Capability | Typical Phone-Use Wrapper | vzrmcp |
| :--- | :--- | :--- |
| **Runtime Dependencies** | Python + Node + Appium + WDA + 100+ packages | **Zero-dependency pure Rust core** (`phonecore` + `phoned`) |
| **Deployment Model** | Separate codebases for host vs. on-device | **One Rust core** compiled as host daemon **and** C-ABI iOS staticlib (`phonecore-ffi`) |
| **Screen Change Detection** | Single global hash or raw pixels every step | **4×8 Regional Tile Hash** (ignores status bar clock/battery, localizes content diffs) |
| **Privacy & Secret Hygiene** | Raw screenshots/trees sent directly to cloud LLMs | **Local PII Redactor** masks OTPs, Luhn payment cards, API keys, emails & secure fields *first* |
| **Action Safety** | Prompt text (`"please don't buy anything"`) | **Out-of-Band 4-Tier Policy Firewall** + **Anti-TOCTOU** frame-sequence verification |
| **Repeated Workflows** | Re-burns 10+ VLM calls every run | **Compiled Playbook IR** (0-token deterministic replay + single-step VLM drift recovery) |
| **App Store Hygiene** | Mixes private APIs into app targets | **Hard SwiftPM target isolation** (`PhoneUseCore` App-Store-safe vs. `PhoneUseLoopback` sideload-only) |
| **Model Sandbox** | Tied to Docker / desktop runtimes | **Linux VM in Apple containers** — a shell, workspace and headless Chromium that Vezir’s API and on-device models use as tools; live browser screen in the preview card |

---

## System Architecture

```mermaid
flowchart TB
    subgraph Clients["Desktop Apps, Vezir & AI Agents"]
        MacApp["macOS App\nvzrmcp.app\n(Native SwiftUI + MenuBarExtra)"]
        LinuxApp["Linux App\nvzrmcp-bridge\n(GTK + WebKit2GTK + systemd)"]
        Vezir["Vezir Personal Assistant\n(Settings > Connections > vzrmcp)"]
        Agents["Claude Code · Codex · Cursor\n(stdio / Streamable HTTP MCP)"]
    end

    subgraph Core["Clean-Room Rust Engine (crates/phonecore + phoned)"]
        API["Control Plane\nStreamable HTTP MCP (/mcp) · stdio MCP · REST · Vezir Envelope"]
        Firewall["Deterministic Policy Firewall\nSAFE_READ · LOW · MEDIUM · HIGH + Anti-TOCTOU"]
        Redactor["Local PII & Secret Redactor\nOTP · Luhn Cards · API Keys · Emails · Secure Fields"]
        Tile["4x8 Regional Tile Hasher + Compiled Playbook IR"]
        Router["Capability-Negotiated Transport Router"]
    end

    subgraph Transports["Pluggable Transports"]
        T1["CoreDevice (iOS 27+)\ndisplayservice + coredevice.hid"]
        T2["macOS Continuity Mirror\nScreenCaptureKit + Vision OCR"]
        T3["iOS Simulator\nxcrun simctl"]
        T4["ReplayKit + BLE/USB-C HID\nApp-Store-Safe Hardware Path"]
        T5["On-Device Loopback\nSideload / GitHub Only"]
    end

    MacApp --> API
    LinuxApp --> API
    Vezir --> API
    Agents --> API
    API --> Firewall --> Redactor --> Tile --> Router
    Router --> T1
    Router --> T2
    Router --> T3
    Router --> T4
    Router --> T5
```

---

## Platform Support

| Platform | Binary / App | Embedded Live Console | Streamable HTTP MCP | stdio MCP | Installer |
| :--- | :--- | :---: | :---: | :---: | :--- |
| **macOS 15–27** | `vzrmcp.app` (SwiftUI + `WKWebView` + Menu Bar) | Yes | Yes | Yes | `./scripts/build-macos-bridge.sh` |
| **Linux (x86_64 / arm64)** | `vzrmcp-bridge` (GTK3 + `WebKit2GTK` + `.desktop` + `systemd`) | Yes | Yes | Yes | `./apps/linux-bridge/install-linux.sh` |
| **iOS (App Store Safe)** | `PhoneUseCore` + `PhoneUseReplayKit` SwiftPM libraries | Via paired bridge | Client (Vezir) | N/A | SwiftPM `apple/PhoneUseKit` |
| **iOS (Sideload / Dev Mode)** | `PhoneUseLoopback` + `libphonecore_ffi.a` | On-device | Loopback | N/A | SwiftPM + `crates/phonecore-ffi` |

---

## 4-Tier Deterministic Policy Firewall

Every action proposed by an LLM, MCP client, or Playbook is evaluated **outside the model** before any transport executes it (aligned 1:1 with Vezir's paired agent risk levels):

| Risk Tier | Example Actions | Default Policy | Anti-TOCTOU Guard |
| :--- | :--- | :--- | :---: |
| `SAFE_READ` | `observe`, `wait`, `phone_list_devices`, `phone_policy_status` | Auto-allow | N/A |
| `LOW_RISK_ACTION` | Standard navigation taps, swipes, Home/Volume buttons, non-submitting text | Auto-allow | Checked |
| `MEDIUM_RISK_ACTION` | `send`, `post`, `share`, `submit`, `call`, `subscribe`, `install`, Lock/Siri button, blind taps | **Pause → Require Approval** | **Enforced** |
| `HIGH_RISK_ACTION` | `pay`, `buy`, `transfer`, `checkout`, `delete`, `erase`, secure password fields, Wallet/Passwords/Settings apps, suspected prompt-injection text | **Fail-Closed → Require Explicit Ticket** | **Enforced** |

---

## Quick Start

### 1. Build & Test the Zero-Dependency Rust Core (macOS or Linux)
```bash
git clone https://github.com/Mesutcydev/vzrmcp.git vzrmcp
cd vzrmcp
cargo test --workspace
```

### 2. macOS — Build the One-Click Desktop App (`vzrmcp.app`)
```bash
./scripts/build-macos-bridge.sh "$HOME/Desktop/vzrmcp.app"
open "$HOME/Desktop/vzrmcp.app"
```
For a physical iPhone, CoreDevice launches/URLs/screenshots work out of the box; **touch, swipe and typing** use CoreDevice HID through `pymobiledevice3` (headless, no TCC prompt):
```bash
pipx install pymobiledevice3
```
Without it, vzrmcp falls back to an open Xcode DeviceHub or iPhone Mirroring window.

### 3. Linux — Install the Native Desktop App & Optional `systemd` Service
```bash
# Debian / Ubuntu (optional embedded console dependencies)
sudo apt install python3-gi gir1.2-gtk-3.0 gir1.2-webkit2-4.1

./apps/linux-bridge/install-linux.sh
```
Launch **vzrmcp** from your Applications menu / Desktop, or run headless:
```bash
systemctl --user enable --now vzrmcp-bridge.service
```

### 4. Connect from Claude Code / Codex / Cursor (stdio MCP)
```json
{
  "mcpServers": {
    "vzrmcp": {
      "command": "/path/to/phoned",
      "args": ["mcp"]
    }
  }
}
```

### 5. Connect from Vezir on iPhone (App Store Safe!)
1. Turn **vzrmcp** **ON** on your Mac or Linux machine.
2. Copy the **MCP Endpoint URL** (`http://<your-ip>:7740/mcp`) and **Bearer Token** from the **Connect Vezir** tab.
3. On iPhone, open **Vezir → Settings → Connections → Add a connection → vzrmcp**, paste the URL and token, and tap Connect.

---

## Repository Layout

| Path | Language | Role | App Store Safe? |
| :--- | :--- | :--- | :---: |
| [`crates/phonecore`](crates/phonecore) | Rust (stdlib only) | JSON engine, `0..1000` schema, 4×8 tile hash, PII redactor, Policy Firewall, Playbook IR, Transport traits | Yes |
| [`crates/phonecore-ffi`](crates/phonecore-ffi) | Rust + C ABI | `staticlib`/`cdylib` + `phonecore.h` for embedding in iOS/macOS Swift | Sideload/Host |
| [`crates/phoned`](crates/phoned) | Rust (stdlib only) | Multi-transport daemon, Streamable HTTP MCP (`/mcp`), stdio MCP, REST, Vezir Envelope, embedded Web Console | Host Daemon |
| [`apps/web-console`](apps/web-console) | HTML / CSS / JS | Sculpted Titanium iPhone viewport console, `0..1000` inspector, Policy Approval queue | Embedded |
| [`apps/desktop-bridge`](apps/desktop-bridge) | SwiftUI + AppKit + WebKit | Native macOS `vzrmcp.app` (ON/OFF switch, QR pairing, embedded console, Menu Bar) | macOS App |
| [`apps/linux-bridge`](apps/linux-bridge) | Python + GTK + WebKit2GTK | Native Linux `vzrmcp-bridge` app, `.desktop` launcher, SVG icon, `systemd` user unit | Linux App |
| [`apple/PhoneUseKit`](apple/PhoneUseKit) | Swift 6.0+ | Isolated SPM targets: `PhoneUseCore` & `PhoneUseReplayKit` (App Store safe), `PhoneUseLoopback` (sideload-only), `continuity-adapter` | Strictly Split |
| [`firmware/hid-dongle-esp32s3`](firmware/hid-dongle-esp32s3) | Protocol Spec | Compact `PL` binary frame protocol for optional BLE/USB-C HID accessory with iOS keyboard parking | Hardware Companion |

---

## Documentation

| Document | Audience | Contents |
| :--- | :--- | :--- |
| **[How to Use vzrmcp](docs/HOW_TO_USE.md)** | Everyone (non-technical friendly) | Plain-English setup for macOS, Linux, Vezir on iPhone, safety approvals, and troubleshooting |
| **[Wire Protocol](docs/PROTOCOL.md)** | Integrators & Agent Developers | Streamable HTTP MCP (`2025-06-18`), REST API, `ScreenSnapshot` schema, and Vezir envelopes |
| **[Security & Threat Model](docs/SECURITY.md)** | Security Reviewers | Out-of-band Policy Firewall, local PII redaction, anti-TOCTOU, and App Store binary isolation |
| **[Vezir Integration](docs/VEZIR_INTEGRATION.md)** | Vezir Contributors | Dual-track App Store vs. AltStore/Sideload integration architecture |

## License

MIT License — see [LICENSE](LICENSE). Independent open-source project; not affiliated with or endorsed by Apple Inc.
