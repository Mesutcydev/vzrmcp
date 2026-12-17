# vzrmcp

**Clean-room, local-first iPhone phone-use engine & cross-platform bridge** — zero-dependency Rust core, native macOS & Linux ON/OFF desktop apps with embedded Live Console, Streamable HTTP MCP (`2025-06-18`), deterministic 4-tier Policy Firewall, and strict App Store vs. Sideload Swift target isolation.

[![License: MIT](https://img.shields.io/badge/license-MIT-2ea44f.svg)](LICENSE)
[![Rust: Zero-Deps](https://img.shields.io/badge/rust-zero%20external%20deps-f74c00.svg)](crates/phonecore)
[![Swift: 6.0+](https://img.shields.io/badge/swift-6.0%2B-F05138.svg)](apple/PhoneUseKit)
[![MCP: 2025-06-18](https://img.shields.io/badge/MCP-Streamable%20HTTP%20%2B%20stdio-3b82f6.svg)](docs/PROTOCOL.md)
[![Platforms: macOS | Linux | iOS](https://img.shields.io/badge/platforms-macOS%20%7C%20Linux%20%7C%20iOS-34d399.svg)](#platform-support)

> **New to developer tools?** Start with the plain-English, zero-jargon walkthrough: **[How to Use vzrmcp (Step-by-Step Guide)](docs/HOW_TO_USE.md)**.

## Downloads (`v0.5.0`)

| Download | Platform | What's Inside |
| :--- | :--- | :--- |
| **[`Vezir-sideload-universal-1.0-81.ipa`](https://github.com/Mesutcydev/vzrmcp/releases/download/v0.2.0/Vezir-sideload-universal-1.0-81.ipa)** | **iOS 27+ (Sideload)** | Clean universal IPA (no restricted entitlements, 1 App ID, no ExtensionKit issues) — works with AltStore, SideStore, Sideloadly, Feather & Free Apple IDs |
| **[`vzrmcp-macOS-v0.5.0.zip`](https://github.com/Mesutcydev/vzrmcp/releases/download/v0.5.0/vzrmcp-macOS-v0.5.0.zip)** | macOS 15+ (Apple Silicon) | Ready-to-run `vzrmcp.app` — **Watchtower UI** with a **Models** page: local GGUF models in Linux micro-VMs via Apple containers (no Docker), OpenAI-compatible endpoint for Vezir, event feed, live phone stage, Guard approval queue, ⌘K command palette; new app icon; ON/OFF bridge, live CoreDevice + iPhone Mirroring + Simulator drivers, QR pairing & Menu Bar |
| **[`SHA256SUMS.txt`](https://github.com/Mesutcydev/vzrmcp/releases/download/v0.5.0/SHA256SUMS.txt)** | All | SHA-256 verification checksums |


![vzrmcp macOS app — Watchtower UI](docs/screenshots/watchtower.jpg)

*The macOS app now ships with the **Watchtower** UI: an event feed, live phone stage, a Guard queue that pauses sensitive agent steps for approval, and a ⌘K command palette.*
---

## Linux VM models (Apple containers, no Docker)

vzrmcp can run local GGUF models on your Mac **inside a real Linux VM per model** using Apple's native `container` runtime — no Docker Desktop, no Python, no GPU requirement — and exposes each one as an **OpenAI-compatible endpoint** your iPhone apps (including **Vezir**) can use over Wi-Fi.

![vzrmcp Models page — Linux VM models in Apple containers](docs/screenshots/models.jpg)

- **Apple's `container` CLI** boots a Linux micro-VM per model and runs llama.cpp's server image (`ghcr.io/ggml-org/llama.cpp:server`, arm64). The model file is bind-mounted read-only from `~/Library/Application Support/vzrmcp/Models`.
- **Catalog:** `qwen2.5-1.5b` (1.1 GB, fastest), `qwen2.5-3b` (2.1 GB) and `qwen2.5-7b` (4.7 GB, best quality). First start downloads the GGUF with progress, then boots the VM in a few seconds.
- **Endpoint:** `http://<your-Mac-IP>:7755/v1`, protected by the same **bearer token** as the bridge (`/api/v1/models` still requires the token from non-loopback clients). The model id is e.g. `qwen2.5-1.5b-instruct`.
- **MCP tools** for Vezir and desktop agents: `model_vm_list`, `model_vm_start`, `model_vm_stop`, `model_vm_logs`.
- **In Vezir:** Settings › API providers › **Add** › **Linux VM** — paste the endpoint and the bridge token (or leave the key empty for a keyless server), then pick the model as the API-mode target.

Prerequisite (once): `brew install container` and `container system kernel set --recommended`.

```bash
curl -s http://127.0.0.1:7740/api/v1/models                       # catalog + states + endpoint
curl -s -X POST http://127.0.0.1:7740/api/v1/models/start \
     -H 'Content-Type: application/json' -d '{"id":"qwen2.5-1.5b"}'
curl -s http://192.168.1.24:7755/v1/chat/completions \
     -H "Authorization: Bearer <vzrmcp-token>" -H 'Content-Type: application/json' \
     -d '{"model":"qwen2.5-1.5b-instruct","messages":[{"role":"user","content":"Hello"}]}'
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
| **Local Models** | Tied to Docker / desktop runtimes | **Linux VM models in Apple containers** — llama.cpp in a micro-VM per model, OpenAI-compatible endpoint for Vezir |

---

## System Architecture

```mermaid
flowchart TB
    subgraph Clients["Desktop Apps, Vezir & AI Agents"]
        MacApp["macOS App\nvzrmcp.app\n(SwiftUI + WKWebView + Menu Bar)"]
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
