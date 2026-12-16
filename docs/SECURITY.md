# vzrmcp Security & App Store Isolation Model

## Core Security Invariants

1. **Safety Lives Outside the LLM:** Prompt instructions are never treated as a security boundary. Every action passes through `phonecore::policy::PolicyFirewall` before any transport executes it.
2. **Local-First PII & Secret Redaction:** Before any snapshot leaves the device or host daemon, `phonecore::redactor` scrubs:
   - One-time verification / 2FA codes (`[REDACTED:OTP]`)
   - Luhn-validated payment card numbers (`[REDACTED:CARD]`)
   - API tokens & keys (`sk-`, `ghp_`, `github_pat_`, `xoxb-`, `AIza`, `AKIA` → `[REDACTED:API_SECRET]`)
   - Email addresses (`[REDACTED:EMAIL]`)
   - Secure password/CVV input fields (`[REDACTED:SECRET]`)
   - Sensitive top-of-screen notification banners (`[REDACTED:NOTIFICATION_BANNER]`)
3. **Anti-TOCTOU (Time-of-Check to Time-of-Use) Protection:** Every human approval ticket is cryptographically/monotonically bound to `expected_frame_seq`. If the device screen mutates before the approved action executes, the firewall denies execution and forces a fresh observation + approval.
4. **Prompt-Injection Defense:** Untrusted screen text cannot expand tool privileges, bypass app allowlists, or approve its own tickets. Known prompt-injection phrases typed into inputs automatically escalate to `HIGH_RISK_ACTION`.
5. **Opt-In Authenticated Network Surfaces:** `phoned serve` supports `--token <secret>` / `VZRMCP_AUTH` Bearer authentication: required for `/mcp`, `/api/v1/vezir/envelope`, and — when a token is configured — every other `/api/v1/*` route for non-loopback callers (loopback desktop/web-console calls stay exempt). It defaults to `127.0.0.1` unless LAN binding is explicitly enabled by the user.

---

## App Store vs. Sideload Binary Isolation

vzrmcp enforces **compile-time target isolation** in `apple/PhoneUseKit/Package.swift` so App Store builds never link private APIs or non-App-Store entitlements:

| SwiftPM Product / Build Flag | Allowed APIs | Private APIs / Loopback VPN? | App Store Eligible? |
| :--- | :--- | :---: | :---: |
| `PhoneUseCore` | `Foundation`, `URLSession`, `Vision`, `AppIntents` | **None (0 symbols)** | **Yes (100%)** |
| `PhoneUseReplayKit` | `ReplayKit`, public BLE/USB-C HID wire frames | **None (0 symbols)** | **Yes (100%)** |
| `PhoneUseLoopback` + `libphonecore_ffi.a` | Loopback Packet Tunnel + CoreDevice DDI/HID | Sideload / Developer Mode only | **No — GitHub/AltStore only** |
| `ContinuityAdapter` | macOS `ScreenCaptureKit`, `CoreGraphics`, `Vision` | macOS desktop host tool | macOS Host |

Always verify App Store binaries with `otool -L`, `nm -u`, and `codesign -d --entitlements :-` before submission.
