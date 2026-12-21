#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_APP="$HOME/Desktop/vzrmcp.app"
SIGN_IDENTITY="${SIGN_IDENTITY:--}"
APP_VERSION="1.0.0"
APP_BUILD="12"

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

cd "$ROOT"
echo "=== 1/4 Building release phoned ==="
cargo build --release -p phoned

echo "=== 2/4 Building release continuity-adapter ==="
(cd apple/PhoneUseKit && swift build -c release --product continuity-adapter)

echo "=== 3/4 Generating macOS AppIcon.icns ==="
ICON_TMP="$(mktemp -d)"
trap 'rm -rf "$ICON_TMP"' EXIT
mkdir -p "$ICON_TMP/AppIcon.iconset"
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
let cs = CGColorSpaceCreateDeviceRGB()
func col(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: cs, components: [r, g, b, a])!
}
for (name, px) in sizes {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.clear(CGRect(x: 0, y: 0, width: s, height: s))
    ctx.interpolationQuality = .high

    let inset = s * 0.088
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let body = CGPath(roundedRect: rect, cornerWidth: rect.width * 0.226, cornerHeight: rect.width * 0.226, transform: nil)

    // Clipped icon body
    ctx.saveGState()
    ctx.addPath(body)
    ctx.clip()

    // Deep navy ink gradient
    let bg = CGGradient(colorsSpace: cs, colors: [col(0.098, 0.149, 0.235), col(0.043, 0.067, 0.110), col(0.020, 0.032, 0.055)] as CFArray, locations: [0, 0.55, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: rect.minX, y: rect.maxY), end: CGPoint(x: rect.maxX, y: rect.minY), options: [])

    // Warm amber glow behind the mark
    let glowC = CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.50)
    let glow = CGGradient(colorsSpace: cs, colors: [col(1.0, 0.69, 0.22, 0.24), col(1.0, 0.62, 0.16, 0.09), col(1.0, 0.55, 0.10, 0.0)] as CFArray, locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(glow, startCenter: glowC, startRadius: 0, endCenter: glowC, endRadius: rect.width * 0.58, options: [])

    // Faint blueprint grid (watchtower motif)
    let step = rect.width / 9.0
    ctx.setStrokeColor(col(0.62, 0.74, 0.90, 0.07))
    ctx.setLineWidth(max(0.8, s * 0.0035))
    var gx = rect.minX + step
    while gx < rect.maxX { ctx.move(to: CGPoint(x: gx, y: rect.minY)); ctx.addLine(to: CGPoint(x: gx, y: rect.maxY)); gx += step }
    var gy = rect.minY + step
    while gy < rect.maxY { ctx.move(to: CGPoint(x: rect.minX, y: gy)); ctx.addLine(to: CGPoint(x: rect.maxX, y: gy)); gy += step }
    ctx.strokePath()

    // Loom mark: woven M in amber
    let w = rect.width
    let h = rect.height
    let leftX = rect.minX + w * 0.285
    let rightX = rect.minX + w * 0.715
    let topY = rect.minY + h * 0.648
    let bottomY = rect.minY + h * 0.336
    let midY = rect.minY + h * 0.512
    let mark = CGMutablePath()
    mark.move(to: CGPoint(x: leftX, y: bottomY))
    mark.addLine(to: CGPoint(x: leftX, y: topY))
    mark.addLine(to: CGPoint(x: rect.midX, y: midY))
    mark.addLine(to: CGPoint(x: rightX, y: topY))
    mark.addLine(to: CGPoint(x: rightX, y: bottomY))
    let lineW = s * 0.074
    let stroked = mark.copy(strokingWithWidth: lineW, lineCap: .round, lineJoin: .round, miterLimit: 10)

    // Soft controlled glow under the stroke
    ctx.saveGState()
    ctx.setShadow(offset: CGSize(width: 0, height: -s * 0.008), blur: s * 0.036, color: col(1.0, 0.58, 0.10, 0.34))
    ctx.addPath(stroked)
    ctx.setFillColor(col(1.0, 0.69, 0.20))
    ctx.fillPath()
    ctx.restoreGState()

    // Amber gradient inside the stroke
    ctx.saveGState()
    ctx.addPath(stroked)
    ctx.clip()
    let amber = CGGradient(colorsSpace: cs, colors: [col(1.0, 0.86, 0.56), col(1.0, 0.71, 0.22), col(0.949, 0.573, 0.075)] as CFArray, locations: [0, 0.5, 1])!
    ctx.drawLinearGradient(amber, start: CGPoint(x: rect.midX, y: topY + lineW), end: CGPoint(x: rect.midX, y: bottomY - lineW), options: [])
    ctx.restoreGState()

    // Live dot above the valley
    let dotR = s * 0.043
    let dotC = CGPoint(x: rect.midX, y: rect.minY + h * 0.742)
    let dGlow = CGGradient(colorsSpace: cs, colors: [col(0.243, 0.878, 0.561, 0.50), col(0.243, 0.878, 0.561, 0.0)] as CFArray, locations: [0, 1])!
    ctx.drawRadialGradient(dGlow, startCenter: dotC, startRadius: 0, endCenter: dotC, endRadius: dotR * 3.0, options: [])
    ctx.setFillColor(col(0.243, 0.878, 0.561))
    ctx.fillEllipse(in: CGRect(x: dotC.x - dotR, y: dotC.y - dotR, width: dotR * 2, height: dotR * 2))
    ctx.setFillColor(col(1, 1, 1, 0.42))
    ctx.fillEllipse(in: CGRect(x: dotC.x - dotR * 0.36, y: dotC.y + dotR * 0.12, width: dotR * 0.5, height: dotR * 0.5))

    // Vignette for depth
    let vig = CGGradient(colorsSpace: cs, colors: [col(0, 0, 0, 0.0), col(0, 0, 0, 0.28)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(vig, start: CGPoint(x: rect.midX, y: rect.midY), end: CGPoint(x: rect.midX, y: rect.minY), options: [])

    ctx.restoreGState()

    // Hairline rim
    ctx.addPath(body)
    ctx.setStrokeColor(col(1, 1, 1, 0.14))
    ctx.setLineWidth(max(1.0, s * 0.006))
    ctx.strokePath()

    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: "\(outDir)/\(name)"))
}
SWIFT
swift "$ICON_TMP/gen_icon.swift" "$ICON_TMP/AppIcon.iconset"
iconutil -c icns "$ICON_TMP/AppIcon.iconset" -o "$ICON_TMP/AppIcon.icns"

echo "=== 4/4 Assembling & signing $OUT_APP ==="
rm -rf "$OUT_APP"
mkdir -p "$OUT_APP/Contents/MacOS" "$OUT_APP/Contents/Resources"
cp target/release/phoned "$OUT_APP/Contents/MacOS/phoned"
chmod +x "$OUT_APP/Contents/MacOS/phoned"
cp apple/PhoneUseKit/.build/release/continuity-adapter "$OUT_APP/Contents/MacOS/continuity-adapter"
chmod +x "$OUT_APP/Contents/MacOS/continuity-adapter"
cp "$ICON_TMP/AppIcon.icns" "$OUT_APP/Contents/Resources/AppIcon.icns"

SWIFT_SOURCES=(
  apps/desktop-bridge/Sources/Design/Tokens.swift
  apps/desktop-bridge/Sources/Design/Components.swift
  apps/desktop-bridge/Sources/Models.swift
  apps/desktop-bridge/Sources/Services.swift
  apps/desktop-bridge/Sources/Stores.swift
  apps/desktop-bridge/Sources/Views/ToolsView.swift
  apps/desktop-bridge/Sources/Views/OverviewVMView.swift
  apps/desktop-bridge/Sources/Views/PhoneView.swift
  apps/desktop-bridge/Sources/Views/ApprovalsView.swift
  apps/desktop-bridge/Sources/Views/ConnectView.swift
  apps/desktop-bridge/Sources/Views/ActivityView.swift
  apps/desktop-bridge/Sources/Views/SettingsView.swift
  apps/desktop-bridge/Sources/Views/MenuBarPopoverView.swift
  apps/desktop-bridge/Sources/Views/MainWindowView.swift
  apps/desktop-bridge/Sources/VzrmcpApp.swift
)

swiftc -O -parse-as-library \
  -target arm64-apple-macos15.0 \
  -framework AppKit -framework SwiftUI -framework Foundation \
  -framework CoreImage -framework ImageIO \
  -framework ServiceManagement -framework UserNotifications \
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
</dict>
</plist>
PLIST

ENTITLEMENTS="$ROOT/apps/desktop-bridge/Entitlements.plist"
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  codesign --force --deep --sign - "$OUT_APP"
else
  # Sign inner helper binaries individually first with Hardened Runtime + secure timestamp.
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$OUT_APP/Contents/MacOS/phoned"
  codesign --force --options runtime --timestamp --sign "$SIGN_IDENTITY" "$OUT_APP/Contents/MacOS/continuity-adapter"
  codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$OUT_APP/Contents/MacOS/VzrmcpBridge"
  codesign --force --options runtime --timestamp --entitlements "$ENTITLEMENTS" --sign "$SIGN_IDENTITY" "$OUT_APP"
fi
codesign --verify --deep --strict --verbose=2 "$OUT_APP"
echo "Built: $OUT_APP (v${APP_VERSION}, sign=${SIGN_IDENTITY})"
