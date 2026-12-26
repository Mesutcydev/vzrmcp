#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DIST="$ROOT/dist"
APP_VERSION="${APP_VERSION:-1.1.0}"
APP_BUILD="${APP_BUILD:-13}"
SPARKLE_DIR="${SPARKLE_DIR:-$ROOT/.sparkle}"
SPARKLE_ACCOUNT="${SPARKLE_ACCOUNT:-vzrmcp}"
SU_FEED_URL="${SU_FEED_URL:-https://mesutcydev.github.io/vzrmcp/appcast.xml}"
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
rm -rf "$APP_BUNDLE" "$DMG_PATH" "$ZIP_PATH" "$DIST/SHA256SUMS.txt" "$DIST/appcast.xml"

STAGE_DIR="$(mktemp -d)"
trap 'rm -rf "$STAGE_DIR"' EXIT

echo "=== 1/5 Building Developer ID signed vzrmcp.app v${APP_VERSION} (${APP_BUILD}, SHA-1: $SIGN_IDENTITY) ==="
SIGN_IDENTITY="$SIGN_IDENTITY" \
  APP_VERSION="$APP_VERSION" \
  APP_BUILD="$APP_BUILD" \
  SPARKLE_DIR="$SPARKLE_DIR" \
  SPARKLE_ACCOUNT="$SPARKLE_ACCOUNT" \
  SU_FEED_URL="$SU_FEED_URL" \
  bash "$ROOT/scripts/build-macos-bridge.sh" "$APP_BUNDLE"

echo "=== 2/5 Creating DMG and ZIP artifacts ==="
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
  elif [[ -f "$HOME/.blitz/asc-credentials.json" ]]; then
    ASC_TMP_KEY="$STAGE_DIR/asc-notary.p8"
    ASC_META="$(python3 - "$HOME/.blitz/asc-credentials.json" "$ASC_TMP_KEY" <<'PY'
import json, os, sys
src, dst = sys.argv[1], sys.argv[2]
data = json.load(open(src))
key = data.get("privateKey", "").strip()
key_id = data.get("keyId", "").strip()
issuer = data.get("issuerId", "").strip()
if not (key and key_id and issuer):
    raise SystemExit(1)
if not key.endswith("\n"):
    key += "\n"
fd = os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
with os.fdopen(fd, "w") as f:
    f.write(key)
print(f"{key_id} {issuer}")
PY
)" || true
    if [[ -n "$ASC_META" && -f "$ASC_TMP_KEY" ]]; then
      read -r ASC_KEY_ID ASC_ISSUER_ID <<< "$ASC_META"
      NOTARY_ARGS=(--key "$ASC_TMP_KEY" --key-id "$ASC_KEY_ID" --issuer "$ASC_ISSUER_ID")
      echo "Using App Store Connect API credentials from ~/.blitz/asc-credentials.json (key ID: $ASC_KEY_ID)"
    fi
  fi
fi

if [[ "${#NOTARY_ARGS[@]}" -gt 0 ]]; then
  echo "=== 3/5 Submitting to Apple Notary Service ==="
  xcrun notarytool submit "$DMG_PATH" "${NOTARY_ARGS[@]}" --wait
  xcrun stapler staple "$APP_BUNDLE"
  xcrun stapler staple "$DMG_PATH"

  # Re-pack ZIP with the stapled ticket inside vzrmcp.app
  rm -f "$ZIP_PATH"
  ditto -c -k --keepParent "$APP_BUNDLE" "$ZIP_PATH"

  echo "=== 4/5 Verifying Gatekeeper assessment & ZIP integrity ==="
  spctl --assess --type execute --verbose=4 "$APP_BUNDLE"
  spctl --assess --type open --context context:primary-signature --verbose=4 "$DMG_PATH" || true
  UNPACK_DIR="$STAGE_DIR/unpack"
  mkdir -p "$UNPACK_DIR"
  ditto -x -k "$ZIP_PATH" "$UNPACK_DIR"
  codesign --verify --deep --strict --verbose=2 "$UNPACK_DIR/vzrmcp.app"

  if [[ -x "$SPARKLE_DIR/bin/generate_appcast" && -x "$SPARKLE_DIR/bin/sign_update" ]]; then
    echo "=== 5/5 Generating & verifying signed Sparkle appcast.xml ==="
    APPCAST_DIR="$STAGE_DIR/appcast"
    mkdir -p "$APPCAST_DIR"
    cp "$ZIP_PATH" "$APPCAST_DIR/$(basename "$ZIP_PATH")"
    if [[ -f "$ROOT/docs/appcast.xml" ]]; then
      cp "$ROOT/docs/appcast.xml" "$APPCAST_DIR/appcast.xml"
    fi
    "$SPARKLE_DIR/bin/generate_appcast" \
      --account "$SPARKLE_ACCOUNT" \
      --maximum-deltas 0 \
      --link "https://mesutcydev.github.io/vzrmcp/" \
      --download-url-prefix "https://github.com/Mesutcydev/vzrmcp/releases/download/v${APP_VERSION}/" \
      "$APPCAST_DIR"
    "$SPARKLE_DIR/bin/sign_update" --account "$SPARKLE_ACCOUNT" "$APPCAST_DIR/appcast.xml"
    "$SPARKLE_DIR/bin/sign_update" --account "$SPARKLE_ACCOUNT" --verify "$APPCAST_DIR/appcast.xml"
    ARCHIVE_SIG="$(python3 - "$APPCAST_DIR/appcast.xml" "$ZIP_PATH" <<'PY'
import pathlib, sys, xml.etree.ElementTree as ET
feed, archive = sys.argv[1], pathlib.Path(sys.argv[2])
enclosures = [e for e in ET.parse(feed).iter("enclosure")
              if e.get("url", "").endswith("/" + archive.name)]
if len(enclosures) != 1 or int(enclosures[0].get("length", "0")) != archive.stat().st_size:
    raise SystemExit("Appcast archive or length mismatch")
print(enclosures[0].attrib["{http://www.andymatuschak.org/xml-namespaces/sparkle}edSignature"])
PY
)"
    "$SPARKLE_DIR/bin/sign_update" --account "$SPARKLE_ACCOUNT" --verify "$ZIP_PATH" "$ARCHIVE_SIG"
    cp "$APPCAST_DIR/appcast.xml" "$DIST/appcast.xml"
    cp "$APPCAST_DIR/appcast.xml" "$ROOT/docs/appcast.xml"
    echo "Signed Sparkle appcast verified: $ROOT/docs/appcast.xml"
  fi
else
  echo "=== 3/5 Skipping notarization (no credentials provided or --skip-notarize set) ==="
  echo "To notarize with a keychain profile:"
  echo "  xcrun notarytool store-credentials vzrmcp-notary --apple-id <EMAIL> --team-id <TEAM_ID> --password <APP_PASSWORD>"
  echo "  NOTARY_KEYCHAIN_PROFILE=vzrmcp-notary $0"
  echo "Or with an App Store Connect API key:"
  echo "  NOTARY_KEY_PATH=/path/to/AuthKey_XXXX.p8 NOTARY_KEY_ID=XXXX NOTARY_ISSUER_ID=<UUID> $0"
  echo "=== 4/5 Verifying code signature only ==="
  codesign --verify --deep --strict --verbose=2 "$APP_BUNDLE"
  echo "=== 5/5 Skipping appcast signing until notarized ==="
fi

(
  cd "$DIST"
  shasum -a 256 "$(basename "$DMG_PATH")" "$(basename "$ZIP_PATH")" > SHA256SUMS.txt
)

echo "Release artifacts ready in $DIST:"
ls -lh "$DMG_PATH" "$ZIP_PATH" "$DIST/SHA256SUMS.txt"
[[ -f "$DIST/appcast.xml" ]] && ls -lh "$DIST/appcast.xml" || true
