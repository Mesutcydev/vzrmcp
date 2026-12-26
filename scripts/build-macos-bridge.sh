#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_APP="$HOME/Desktop/vzrmcp.app"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
APP_VERSION="${APP_VERSION:-1.1.0}"
APP_BUILD="${APP_BUILD:-13}"
SPARKLE_DIR="${SPARKLE_DIR:-$ROOT/.sparkle}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-vzrmcp}"
SU_FEED_URL="${SU_FEED_URL:-https://mesutcydev.github.io/vzrmcp/appcast.xml}"

for arg in "$@"; do
  case "$arg" in
    --developer-id) SIGN_IDENTITY="auto" ;;
    --adhoc) SIGN_IDENTITY="-" ;;
    *) OUT_APP="$arg" ;;
  esac
done

resolve_developer_id_sha1() {
  # Filter out revoked duplicate certs with the same common name by selecting SHA-1 directly.
  security find-identity -v -p codesigning 2>/dev/null \
    | awk '/Developer ID Application/ && !/REVOKED/ { print $2; exit }'
}

if [[ "$SIGN_IDENTITY" == "auto" ]]; then
  SIGN_IDENTITY="$(resolve_developer_id_sha1)"
  if [[ -z "$SIGN_IDENTITY" ]]; then
    echo "ERROR: No valid, unrevoked 'Developer ID Application' certificate found." >&2
    exit 1
  fi
  echo "Using valid Developer ID SHA-1: $SIGN_IDENTITY"
fi

if [[ ! -d "$SPARKLE_DIR/Sparkle.framework" ]]; then
  echo "ERROR: Sparkle.framework not found at $SPARKLE_DIR/Sparkle.framework." >&2
  echo "Download it with: mkdir -p .sparkle && gh release download --repo sparkle-project/Sparkle --pattern 'Sparkle-2.*.tar.xz' --dir .sparkle && tar -xJf .sparkle/Sparkle-2.*.tar.xz -C .sparkle" >&2
  exit 1
fi

SPARKLE_PUBLIC_KEY="${SPARKLE_PUBLIC_KEY:-}"
if [[ -z "$SPARKLE_PUBLIC_KEY" && -x "$SPARKLE_DIR/bin/generate_keys" ]]; then
  SPARKLE_PUBLIC_KEY="$("$SPARKLE_DIR/bin/generate_keys" --account "$SPARKLE_ACCOUNT" -p 2>/dev/null || true)"
fi
if [[ "$SIGN_IDENTITY" != "-" && -z "$SPARKLE_PUBLIC_KEY" ]]; then
  echo "ERROR: No Sparkle EdDSA public key found for account '$SPARKLE_ACCOUNT'." >&2
  echo "Run: $SPARKLE_DIR/bin/generate_keys --account $SPARKLE_ACCOUNT" >&2
  exit 1
fi

cd "$ROOT"
echo "=== 1/4 Building release phoned ==="
cargo build --release -p phoned

echo "=== 2/4 Building release continuity-adapter ==="
(cd apple/PhoneUseKit && swift build -c release --product continuity-adapter)

echo "=== 3/4 Generating macOS AppIcon.icns (Vamp dot-matrix Bond box) ==="
ICON_TMP="$(mktemp -d)"
trap 'rm -rf "$ICON_TMP"' EXIT
mkdir -p "$ICON_TMP/AppIcon.iconset" "$ROOT/apps/desktop-bridge/Resources"
cat > "$ICON_TMP/gen_icon.swift" <<'SWIFT'
import AppKit
import CoreGraphics

let outDir = CommandLine.arguments[1]
let sizes: [(String, Int)] = [
    ("icon_16x16.png", 16), ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32), ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128), ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256), ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512), ("icon_512x512@2x.png", 1024),
]

// Matches Vamp Assistant's exact 11-column dot-matrix language:
// pure black squircle, white circular dots, single crimson lock dot.
// Framed Twin-Clasp Bond box (hard-shell attaché case).
let rows: [String] = [
    ". . . W W W W W . . .", // handle grip
    ". . . W . . . W . . .", // handle uprights
    "W W W W W W W W W W W", // flat hard-shell top
    "W W W W W W W W W W W", // hard-shell lid
    "W . W . . R . . W . W", // side walls + twin clasps + centered red lock
    "W . . . . . . . . . W", // recessed hollow front
    "W . . . . . . . . . W", // recessed hollow front
    "W W W W W W W W W W W", // hard-shell base
    "W W W W W W W W W W W", // flat rectangular bottom
]
let parsedRows = rows.map { $0.split(separator: " ").map(String.init) }
let rowCount = parsedRows.count
let colCount = parsedRows.first?.count ?? 0

let cs = CGColorSpaceCreateDeviceRGB()
func col(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [r, g, b, a])!
}

for (name, px) in sizes {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: px,
        pixelsHigh: px,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    )!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))
    ctx.setAllowsAntialiasing(true)
    ctx.setShouldAntialias(true)

    let inset = s * (100.0 / 1024.0)
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2.0, height: s - inset * 2.0)
    let corner = rect.width * 0.2237
    let body = CGPath(roundedRect: rect, cornerWidth: corner, cornerHeight: corner, transform: nil)

    ctx.addPath(body)
    ctx.setFillColor(col(0, 0, 0, 1))
    ctx.fillPath()

    let pitch = s * (57.7 / 1024.0)
    let whiteRadius = s * (19.5 / 1024.0)
    let redRadius = s * (23.0 / 1024.0)

    let gridW = CGFloat(colCount - 1) * pitch
    let gridH = CGFloat(rowCount - 1) * pitch
    let startX = (s - gridW) / 2.0
    let topY = (s + gridH) / 2.0

    for (r, cells) in parsedRows.enumerated() {
        let cy = topY - CGFloat(r) * pitch
        for (c, cell) in cells.enumerated() {
            let cx = startX + CGFloat(c) * pitch
            switch cell {
            case "W":
                ctx.setFillColor(col(1, 1, 1, 1))
                ctx.fillEllipse(in: CGRect(x: cx - whiteRadius, y: cy - whiteRadius, width: whiteRadius * 2, height: whiteRadius * 2))
            case "R":
                ctx.setFillColor(col(215.0 / 255.0, 25.0 / 255.0, 33.0 / 255.0, 1))
                ctx.fillEllipse(in: CGRect(x: cx - redRadius, y: cy - redRadius, width: redRadius * 2, height: redRadius * 2))
            default:
                break
            }
        }
    }

    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
}
SWIFT
swift "$ICON_TMP/gen_icon.swift" "$ICON_TMP/AppIcon.iconset"
cp "$ICON_TMP/AppIcon.iconset/icon_512x512@2x.png" "$ROOT/apps/desktop-bridge/Resources/AppIcon-1024.png"
iconutil -c icns "$ICON_TMP/AppIcon.iconset" -o "$ICON_TMP/AppIcon.icns"

echo "=== 4/4 Assembling & signing $OUT_APP ==="
rm -rf "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources" "$OUT_APP/Contents/Frameworks"
cp target/release/phoned "$OUT_APP/Contents/MacOS/phoned"
chmod +x "$OUT_APP/Contents/MacOS/phoned"
cp apple/PhoneUseKit/.build/release/continuity-adapter "$OUT_APP/Contents/MacOS/continuity-adapter"
chmod +x "$OUT_APP/Contents/MacOS/continuity-adapter"
cp "$ICON_TMP/AppIcon.icns" "$OUT_APP/Contents/Resources/AppIcon.icns"
ditto "$SPARKLE_DIR/Sparkle.framework" "$OUT_APP/Contents/Frameworks/Sparkle.framework"

SWIFT_SOURCES=(
  apps/desktop-bridge/Sources/Design/Tokens.swift
  apps/desktop-bridge/Sources/Design/DotPrimitives.swift
  apps/desktop-bridge/Sources/Design/Components.swift
  apps/desktop-bridge/Sources/Models.swift
  apps/desktop-bridge/Sources/AppUpdater.swift
  apps/desktop-bridge/Sources/Services.swift
  apps/desktop-bridge/Sources/Stores.swift
  apps/desktop-bridge/Sources/Views/ToolsView.swift
  apps/desktop-bridge/Sources/Views/OverviewVMView.swift
  apps/desktop-bridge/Sources/Views/PhoneView.swift
  apps/desktop-bridge/Sources/Views/ApprovalsView.swift
  apps/desktop-bridge/Sources/Views/PairingApprovalSheet.swift
  apps/desktop-bridge/Sources/Views/ConnectView.swift
  apps/desktop-bridge/Sources/Views/ActivityView.swift
  apps/desktop-bridge/Sources/Views/SettingsView.swift
  apps/desktop-bridge/Sources/Views/MenuBarPopoverView.swift
  apps/desktop-bridge/Sources/Views/MainWindowView.swift
  apps/desktop-bridge/Sources/VzrmcpApp.swift
)

swiftc -O -parse-as-library \
  -target arm64-apple-macos15.0 \
  -F "$SPARKLE_DIR" \
  -framework AppKit -framework SwiftUI -framework Foundation \
  -framework CoreImage -framework ImageIO \
  -framework ServiceManagement -framework UserNotifications \
  -framework Sparkle \
  -Xlinker -rpath -Xlinker @executable_path/../Frameworks \
  "${SWIFT_SOURCES[@]}" \
  -o "$OUT_APP/Contents/MacOS/VzrmcpBridge"

cat > "$OUT_APP/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>vzrmcp</string>
  <key>CFBundleExecutable</key><string>VzrmcpBridge</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>com.vzrmcp.bridge</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>vzrmcp</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>${APP_VERSION}</string>
  <key>CFBundleVersion</key><string>${APP_BUILD}</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.developer-tools</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsLocalNetworking</key><true/></dict>
  <key>NSLocalNetworkUsageDescription</key>
  <string>vzrmcp advertises its local MCP server over Wi-Fi so paired iOS AI agent apps can discover and connect to it.</string>
  <key>NSBonjourServices</key>
  <array>
    <string>_mcp._tcp</string>
    <string>_vzrmcp._tcp</string>
  </array>
  <key>NSScreenCaptureUsageDescription</key>
  <string>vzrmcp uses Screen Recording only when you opt in to live iPhone Mirroring capture.</string>
  <key>NSAppleEventsUsageDescription</key>
  <string>vzrmcp uses Apple Events only for user-approved Mac notifications and automation actions.</string>
  <key>SUFeedURL</key>
  <string>${SU_FEED_URL}</string>
  <key>SUEnableAutomaticChecks</key>
  <true/>
  <key>SUScheduledCheckInterval</key>
  <integer>86400</integer>
</dict>
</plist>
PLIST

if [[ -n "$SPARKLE_PUBLIC_KEY" ]]; then
  /usr/libexec/PlistBuddy -c "Add :SUPublicEDKey string $SPARKLE_PUBLIC_KEY" "$OUT_APP/Contents/Info.plist"
fi

ENTITLEMENTS="$ROOT/apps/desktop-bridge/Entitlements.plist"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  codesign --force --deep --sign - "$OUT_APP"
else
  # Sign Sparkle nested binaries inside-out with Hardened Runtime + secure timestamp first.
  SPARKLE_FW="$OUT_APP/Contents/Frameworks/Sparkle.framework"
  if [[ -d "$SPARKLE_FW/Versions/B/XPCServices/Installer.xpc" ]]; then
    codesign --force --options runtime --timestamp --preserve-metadata=entitlements --sign "$SIGN_IDENTITY" "$SPARKLE_FW/Versions/B/XPCServices/Installer.xpc"
  fi
  if [[ -d "$SPARKLE_FW/Versions/B/XPCServices/Downloader.xpc" ]]; then
    codesign --force --options runtime --timestamp --preserve-metadata=entitlements --sign "$SIGN_IDENTITY" "$SPARKLE_FW/Versions/B/XPCServices/Downloader.xpc"
  fi
  if [[ -d "$SPARKLE_FW/Versions/B/Updater.app" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$SPARKLE_FW/Versions/B/Updater.app"
  fi
  if [[ -f "$SPARKLE_FW/Versions/B/Autoupdate" ]]; then
    codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$SPARKLE_FW/Versions/B/Autoupdate"
  fi
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$SPARKLE_FW"

  # Sign inner helper binaries individually first with Hardened Runtime + secure timestamp.
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$OUT_APP/Contents/MacOS/phoned"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$OUT_APP/Contents/MacOS/continuity-adapter"
  codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$OUT_APP/Contents/MacOS/VzrmcpBridge"
  codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$OUT_APP"
fi
codesign --verify --deep --strict --verbose=2 "$OUT_APP"
echo "Built: $OUT_APP (v${APP_VERSION}, sign=${SIGN_IDENTITY})"
