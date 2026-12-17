# Integrating vzrmcp With Vezir (App Store vs. Sideload)

Vezir (`~/Desktop/vezir`) already maintains separate App Store and Sideload/AltStore entitlement profiles (`IOSLocalLLM-AppStore.entitlements` vs `IOSLocalLLM.entitlements`) and a 4-tier risk model (`SAFE_READ`, `LOW_RISK_ACTION`, `MEDIUM_RISK_ACTION`, `HIGH_RISK_ACTION`).

## 1. Vezir App Store Build (100% Apple-Compliant)
Link **ONLY** `PhoneUseCore` (and optionally `PhoneUseReplayKit`) from `apple/PhoneUseKit`:

- **Zero private APIs, zero CoreDevice/DDI symbols, zero loopback VPN entitlements.**
- Connects to a paired Mac running `phoned serve` over Vezir's existing TLS-pinned `BridgeManager` / Wi-Fi Aware transport using `POST /api/v1/vezir/envelope`.
- Optionally lets users enable a standard ReplayKit Broadcast Extension + BLE/USB-C HID accessory (`PhoneUseReplayKit`) for zero-Developer-Mode automation.

## 2. Vezir GitHub / AltStore Sideload Build (Zero-Mac Self-Driving)
Under a dedicated build flag (`VEZIR_SIDELOAD_PHONE_USE`), link **both** `PhoneUseLoopback` and `libphonecore_ffi.a`:

- Runs Vezir's own offline local VLMs (`FastVLM`, `Qwen3-VL-2B`, `LFM3-VL-2B`, `MiniCPM-V`) + `LiveOCRService` directly inside the phone-use perception loop.
- Routes every tool action through `phonecore`'s deterministic Policy Firewall + `DeviceSafetyMonitor` thermal/memory admission before touching `com.apple.coredevice.hid`.
- Surfaces step progress and 1-tap emergency **Stop / Approve** inside Vezir's Live Activity extension (`DownloadActivityExtension` pattern).

## 3. Linux VM Sandbox Through the vzrmcp Connection
The vzrmcp MCP connection also exposes the Mac's Linux VM machine: `vm_status`, `vm_start`, `vm_stop`, `vm_exec`, `vm_read_file`, `vm_write_file`, `vm_list_files`, `browser_open`, `browser_read`, `browser_click`, `browser_type`, `browser_scroll` and `browser_eval`. Vezir's API models and on-device models can call them like any other MCP tool; the app gates them on the question's words ("Linux VM", "browser", "shell", "command", "workspace", …) without needing the connection name, adds the VM's specs and rules to every backend's prompt while they are offered, and shows the VM's browser screen in the preview card above the composer (tap → full screen). The Linux VM lives in an Apple container on the Mac; Vezir only talks to `phoned` over the connection's bearer token.
