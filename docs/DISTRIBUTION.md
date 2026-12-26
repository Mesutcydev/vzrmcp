# Distributing `vzrmcp` (Mac App Store vs. Notarized Direct Download)

## Why Direct Notarized Distribution (Not the Mac App Store)?

`vzrmcp` acts as a local macOS MCP hub for AI agent apps on iOS. Full functionality requires capabilities that **conflict with Mac App Store App Sandbox & Review Guidelines 2.4.5 / 2.5.2**:

| Capability | Mac App Store | Developer ID + Notarized DMG |
| :--- | :---: | :---: |
| Spawn host CLIs (`container`, `xcrun`, `shortcuts`, `pbpaste`/`pbcopy`, `curl`) | Blocked | Allowed |
| Global HID injection & iPhone Mirroring capture (`CGEvent`, ScreenCaptureKit) | Rejected | Allowed (user-granted TCC) |
| Run Apple container Linux micro-VM (`vzrmcp-linux-vm`) | Blocked | Allowed |
| Bonjour `_mcp._tcp` discovery & local HTTP server | Allowed (entitled) | Allowed |
| **Companion iOS Kit (`apple/LocalMCPKit`)** | **100% Allowed** | **100% Allowed** |

Accordingly:
- **macOS Hub (`vzrmcp.app`)**: Distributed via website / GitHub Releases, signed with **Developer ID Application** + **Hardened Runtime** + **Apple Notarization** (zero Gatekeeper warnings on macOS).
- **iOS Integration Kit (`apple/LocalMCPKit`)**: 100% App-Store-safe Swift 6 Package — any iOS AI app on the App Store can embed it directly.

## Code Signing Pitfall (Duplicate Revoked Certificates)

If your Keychain holds both revoked and active certificates sharing the same common name, `codesign --sign "Developer ID Application: ..."` can fail or pick a revoked cert. Both `scripts/build-macos-bridge.sh` and `scripts/release-notarized.sh` automatically resolve the first **valid, unrevoked SHA-1 hash** via:

```bash
security find-identity -v -p codesigning | awk '/Developer ID Application/ && !/REVOKED/ { print $2; exit }'
```

You can override this explicitly via `SIGN_IDENTITY=<40-char-SHA1>`.

## Hardened Runtime Entitlements

`apps/desktop-bridge/Entitlements.plist` grants the minimal runtime entitlements required without enabling App Sandbox:
- `com.apple.security.network.server` (bind local MCP HTTP server)
- `com.apple.security.network.client` (outbound `web_fetch` / `web_search` and SSE client)
- `com.apple.security.automation.apple-events` (user-approved `mac_notify` / automation)

Inner helper binaries (`Contents/MacOS/phoned`, `Contents/MacOS/continuity-adapter`) are signed individually with `--options runtime --timestamp` **before** signing `VzrmcpBridge` and the outer `.app` bundle.

## Building a Notarized Release

### 1. Dry-run (signed DMG + ZIP + SHA256 checksums, no upload)
```bash
bash scripts/release-notarized.sh --skip-notarize
```

### 2. Full Apple Notarization + Stapling
Option A — Keychain profile (recommended):
```bash
xcrun notarytool store-credentials vzrmcp-notary \
  --apple-id <APPLE_ID_EMAIL> \
  --team-id <TEAM_ID> \
  --password <APP_SPECIFIC_PASSWORD>

NOTARY_KEYCHAIN_PROFILE=vzrmcp-notary bash scripts/release-notarized.sh
```

Option B — App Store Connect API key:
```bash
NOTARY_KEY_PATH=/path/to/AuthKey_XXXX.p8 \
NOTARY_KEY_ID=XXXX \
NOTARY_ISSUER_ID=<ISSUER_UUID> \
bash scripts/release-notarized.sh
```

Never commit `.p8` private keys or credential JSON files into the repository.

### 3. Sparkle 2 Auto-Updates & Appcast
`vzrmcp.app` embeds **Sparkle 2** (`Contents/Frameworks/Sparkle.framework`), pointed at:
- Feed URL (`SUFeedURL`): `https://mesutcydev.github.io/vzrmcp/appcast.xml`
- Keychain signing account: `vzrmcp` (generated via `.sparkle/bin/generate_keys --account vzrmcp`)

`scripts/build-macos-bridge.sh` embeds `Sparkle.framework`, signs its XPC services / `Updater.app` / `Autoupdate` inside-out with Hardened Runtime + timestamp, and injects `SUPublicEDKey` into `Info.plist`. `scripts/release-notarized.sh` auto-detects `~/.blitz/asc-credentials.json` (when no explicit notary credentials are passed), submits and staples the DMG + `.app`, re-packs the ZIP, verifies Gatekeeper (`spctl`), and generates + verifies the EdDSA-signed `docs/appcast.xml`.

### 4. Outputs
- `dist/vzrmcp-v1.1.0-arm64.dmg` (signed + stapled drag-to-Applications disk image)
- `dist/vzrmcp-v1.1.0-arm64.zip` (re-packed after stapling `vzrmcp.app`, referenced by Sparkle)
- `dist/SHA256SUMS.txt`
- `docs/appcast.xml` (EdDSA-signed Sparkle feed published via GitHub Pages)
