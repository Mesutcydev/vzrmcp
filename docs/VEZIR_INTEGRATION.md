# Integrating PhoneLoom With Vezir (App Store vs. Sideload)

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
