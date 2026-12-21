#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="$ROOT/dist"
APP_VERSION="${APP_VERSION:-1.0.0}"
APP_BUNDLE="$DIST/vzrmcp.app"
DMG_PATH="$DIST/vzrmcp-v${APP_VERSION}-arm64.dmg"
ZIP_PATH="$DIST/vzrmcp-v${APP_VERSION}-arm64.zip"
SKIP_NOTARIZE=0

for arg in "$@"; do
  case "$arg" in
    --skip-notarize) SKIP_NOTARIZE=1 ;;
    *)
      echo "Unknown flag: $arg" >&2
      echo "Usage: $0 [--skip-notarize]" >&2
      exit 2
      ;;
  esac
done

resolve_developer_id_sha1() {
  security find-identity -v -p codesigning 2>/dev/null \
    | awk '/Developer ID Application/ && !/REVOKED/ { print $2; exit }'
}

SIGN_IDENTITY="${SIGN_IDENTITY:-auto}"
if [[ "$SIGN_IDENTITY" == "auto" ]]; then
  SIGN_IDENTITY="$(resolve_developer_id_sha1)"
fi
if [[ -z "$SIGN_IDENTITY" || "$SIGN_IDENTITY" == "-" ]]; then
  echo "ERROR: Valid unrevoked 'Developer ID Application' certificate is required for release packaging." >&2
  exit 1
fi

mkdir -p "$DIST"
rm -rf "$APP_BUNDLE" "$DMG_PATH" "$ZIP_PATH" "$DIST/SHA256SUMS.txt"

echo "=== 1/4 Building Developer ID signed vzrmcp.app (SHA-1: $SIGN_IDENTITY) ==="
SIGN_IDENTITY="$SIGN_IDENTITY" bash "$ROOT/scripts/build-macos-bridge.sh" "$APP_BUNDLE"

echo "=== 2/4 Creating DMG and ZIP artifacts ==="
STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT
cp -R "$APP_BUNDLE" "$STAGE_DIR/vzrmcp.app"
ln -s /Applications "$STAGE_DIR/Applications"

hdiutil create \
  -volname "vzrmcp" \
  -srcfolder "$STAGE_DIR" \
  -ov -format UDZO \
  "$DMG_PATH"

codesign --force --timestamp --sign "$SIGN_IDENTITY" "$DMG_PATH"
ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

NOTARY_ARGS=()
if [[ "$SKIP_NOTARIZE" -eq 0 ]]; then
  if [[ -n "${NOTARY_KEYCHAIN_PROFILE:-}" ]]; then
    NOTARY_ARGS=(--keychain-profile "$NOTARY_KEYCHAIN_PROFILE")
  elif [[ -n "${NOTARY_KEY_PATH:-}" && -n "${NOTARY_KEY_ID:-}" && -n "${NOTARY_ISSUER_ID:-}" ]]; then
    NOTARY_ARGS=(--key "$NOTARY_KEY_PATH" --key-id "$NOTARY_KEY_ID" --issuer "$NOTARY_ISSUER_ID")
  fi
fi

if [[ "${#NOTARY_ARGS[@]}" -gt 0 ]]; then
  echo "=== 3/4 Submitting to Apple Notary Service ==="
  xcrun notarytool submit "$DMG_PATH" "${NOTARY_ARGS[@]}" --wait
  xcrun stapler staple "$APP_BUNDLE"
  xcrun stapler staple "$DMG_PATH"

  # Re-pack ZIP with the stapled ticket inside vzrmcp.app
  rm -f "$ZIP_PATH"
  ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

  echo "=== 4/4 Verifying Gatekeeper assessment ==="
  spctl --assess --type execute --verbose=4 "$APP_BUNDLE"
  spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_PATH" || true
else
  echo "=== 3/4 Skipping notarization (no credentials provided or --skip-notarize set) ==="
  echo "To notarize with a keychain profile:"
  echo "  xcrun notarytool store-credentials vzrmcp-notary --apple-id <EMAIL> --team-id PUH4GMFV56 --password <APP_PASSWORD>"
  echo "  NOTARY_KEYCHAIN_PROFILE=vzrmcp-notary $0"
  echo "Or with an App Store Connect API key:"
  echo "  NOTARY_KEY_PATH=/path/to/AuthKey_XXXX.p8 NOTARY_KEY_ID=XXXX NOTARY_ISSUER_ID=<UUID> $0"
  echo "=== 4/4 Verifying code signature only ==="
  codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
fi

(
  cd "$DIST"
  shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > SHA256SUMS.txt
)

echo "Release artifacts ready in $DIST:"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$DIST/SHA256SUMS.txt"
