#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_APP="${1:-$HOME/Desktop/PhoneLoom Bridge.app}"

cd "$ROOT"
echo "=== 1/4 Building release phoned ==="
cargo build --release -p phoned

echo "=== 2/4 Building release continuity-adapter ==="
(cd apple/PhoneUseKit && swift build -c release --product continuity-adapter)

echo "=== 3/4 Generating macOS AppIcon.icns ==="
ICON_TMP="$(mktemp -d)"
trap 'rm -rf "$ICON_TMP"' EXIT
mkdir -p "$ICON_TMP/AppIcon.iconset"
python3 - "$ICON_TMP/AppIcon.iconset" <<'PY'
import shutil, subprocess, sys
out = sys.argv[1]
PY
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
for (name, px) in sizes {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    let inset = s * 0.08
    let rect = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let path = CGPath(roundedRect: rect, cornerWidth: s * 0.22, cornerHeight: s * 0.22, transform: nil)
    ctx.saveGState()
    ctx.addPath(path)
    ctx.clip()
    let bg = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [CGColor(red: 0.09, green: 0.12, blue: 0.20, alpha: 1), CGColor(red: 0.04, green: 0.05, blue: 0.08, alpha: 1)] as CFArray, locations: [0, 1])!
    ctx.drawLinearGradient(bg, start: CGPoint(x: 0, y: s), end: CGPoint(x: s, y: 0), options: [])
    let glow = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [CGColor(red: 0.23, green: 0.51, blue: 0.96, alpha: 0.42), CGColor(red: 0.20, green: 0.83, blue: 0.60, alpha: 0.14), CGColor(red: 0, green: 0, blue: 0, alpha: 0)] as CFArray, locations: [0, 0.5, 1])!
    ctx.drawRadialGradient(glow, startCenter: CGPoint(x: s * 0.5, y: s * 0.52), startRadius: 0, endCenter: CGPoint(x: s * 0.5, y: s * 0.5), endRadius: s * 0.44, options: [])
    let phoneRect = CGRect(x: s * 0.35, y: s * 0.24, width: s * 0.30, height: s * 0.52)
    ctx.setStrokeColor(CGColor(red: 0.93, green: 0.96, blue: 1, alpha: 0.95))
    ctx.setLineWidth(max(1.2, s * 0.032))
    ctx.addPath(CGPath(roundedRect: phoneRect, cornerWidth: s * 0.06, cornerHeight: s * 0.06, transform: nil))
    ctx.strokePath()
    let dotR = s * 0.055
    ctx.setFillColor(CGColor(red: 0.20, green: 0.85, blue: 0.62, alpha: 1))
    ctx.fillEllipse(in: CGRect(x: s / 2 - dotR, y: s / 2 - dotR, width: dotR * 2, height: dotR * 2))
    ctx.restoreGState()
    ctx.addPath(path)
    ctx.setStrokeColor(CGColor(red: 1, green: 1, blue: 1, alpha: 0.18))
    ctx.setLineWidth(max(1.0, s * 0.012))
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

swiftc -O -parse-as-library \
  -framework AppKit -framework SwiftUI -framework Foundation -framework WebKit -framework CoreImage \
  apps/desktop-bridge/PhoneLoomBridgeApp.swift \
  -o "$OUT_APP/Contents/MacOS/PhoneLoomBridge"

cat > "$OUT_APP/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key><string>en</string>
  <key>CFBundleDisplayName</key><string>PhoneLoom Bridge</string>
  <key>CFBundleExecutable</key><string>PhoneLoomBridge</string>
  <key>CFBundleIconFile</key><string>AppIcon</string>
  <key>CFBundleIdentifier</key><string>com.phoneloom.bridge</string>
  <key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
  <key>CFBundleName</key><string>PhoneLoom Bridge</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.3.0</string>
  <key>CFBundleVersion</key><string>3</string>
  <key>LSMinimumSystemVersion</key><string>15.0</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>NSAppTransportSecurity</key>
  <dict><key>NSAllowsLocalNetworking</key><true/></dict>
</dict>
</plist>
PLIST

codesign --force --deep --sign - "$OUT_APP"
codesign --verify --deep --strict "$OUT_APP"
echo "Built: $OUT_APP"
