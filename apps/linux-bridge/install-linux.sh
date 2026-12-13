#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
BIN_DIR="${HOME}/.local/bin"
APP_DIR="${HOME}/.local/share/applications"
ICON_DIR="${HOME}/.local/share/icons/hicolor/scalable/apps"
SYSTEMD_DIR="${HOME}/.config/systemd/user"

echo "=== 1/4 Building release phoned binary ==="
(cd "$ROOT" && cargo build --release -p phoned)

echo "=== 2/4 Installing binaries into $BIN_DIR ==="
mkdir -p "$BIN_DIR" "$APP_DIR" "$ICON_DIR" "$SYSTEMD_DIR"
install -m 755 "$ROOT/target/release/phoned" "$BIN_DIR/phoned"
install -m 755 "$ROOT/apps/linux-bridge/phoneloom-bridge-linux.py" "$BIN_DIR/phoneloom-bridge"

echo "=== 3/4 Installing desktop launcher & icon ==="
install -m 644 "$ROOT/apps/linux-bridge/phoneloom-bridge.svg" "$ICON_DIR/phoneloom-bridge.svg"
sed "s|%h|${HOME}|g" "$ROOT/apps/linux-bridge/phoneloom-bridge.desktop" > "$APP_DIR/phoneloom-bridge.desktop"
chmod +x "$APP_DIR/phoneloom-bridge.desktop"
if [[ -d "${HOME}/Desktop" ]]; then
  cp "$APP_DIR/phoneloom-bridge.desktop" "${HOME}/Desktop/phoneloom-bridge.desktop"
  chmod +x "${HOME}/Desktop/phoneloom-bridge.desktop"
fi

echo "=== 4/4 Installing optional systemd user service ==="
sed "s|%h|${HOME}|g" "$ROOT/apps/linux-bridge/phoneloom-bridge.service" > "$SYSTEMD_DIR/phoneloom-bridge.service"

echo ""
echo "Installed PhoneLoom Bridge for Linux!"
echo "  Desktop app : $BIN_DIR/phoneloom-bridge (also in App Menu & Desktop)"
echo "  Headless CLI: $BIN_DIR/phoned serve --host 0.0.0.0 --port 7740"
echo "  Systemd user: systemctl --user enable --now phoneloom-bridge.service"
echo ""
echo "Tip (Debian/Ubuntu): sudo apt install python3-gi gir1.2-gtk-3.0 gir1.2-webkit2-4.1"
