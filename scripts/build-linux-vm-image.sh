#!/bin/bash
# Builds the vzrmcp Linux VM OCI image and saves it as an OCI tar so later
# first-starts can `container image load` it without a network build.
# Usage: scripts/build-linux-vm-image.sh [output-tar]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VM_DIR="${VZRMCP_VM_DIR:-$HOME/Library/Application Support/vzrmcp/VirtualMachine}"
OUT="${1:-${VZRMCP_VM_IMAGE_TAR:-$VM_DIR/linux-vm-image.tar}}"
CONTAINER_BIN="${CONTAINER_BIN:-container}"
IMAGE="vzrmcp-linux-vm:latest"

if ! command -v "$CONTAINER_BIN" >/dev/null 2>&1; then
  echo "Apple container CLI not found. Install it with: brew install container" >&2
  exit 1
fi

mkdir -p "$VM_DIR" "$(dirname "$OUT")"
cp "$ROOT/crates/phoned/assets/linux_vm/Dockerfile" "$VM_DIR/Dockerfile"
"$CONTAINER_BIN" build --dns 1.1.1.1 --platform linux/arm64 -t "$IMAGE" -f "$VM_DIR/Dockerfile" "$VM_DIR"
"$CONTAINER_BIN" image save --platform linux/arm64 --output "$OUT" "$IMAGE"
echo "Saved prebuilt Linux VM image: $OUT"
ls -lh "$OUT"
