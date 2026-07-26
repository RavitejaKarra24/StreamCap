#!/usr/bin/env bash
# Render StreamCap's vector app icon into the ICNS file included in the app bundle.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OUTPUT_PATH="${1:-$ROOT_DIR/Sources/StreamCap/Resources/AppIcon.icns}"
TEMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/streamcap-icon.XXXXXX")"
ICONSET="$TEMP_DIR/AppIcon.iconset"
SOURCE_PNG="$TEMP_DIR/AppIcon-1024.png"

trap 'rm -rf "$TEMP_DIR"' EXIT

command -v swift >/dev/null 2>&1 || {
  echo "Swift is required. Install the Xcode Command Line Tools with: xcode-select --install" >&2
  exit 1
}
command -v sips >/dev/null 2>&1 || {
  echo "sips is required and should be available on macOS." >&2
  exit 1
}
command -v iconutil >/dev/null 2>&1 || {
  echo "iconutil is required and should be available on macOS." >&2
  exit 1
}

swift "$ROOT_DIR/scripts/generate-icon.swift" "$SOURCE_PNG"
mkdir -p "$ICONSET" "$(dirname "$OUTPUT_PATH")"

render() {
  local pixels="$1"
  local name="$2"
  sips --setProperty format png -z "$pixels" "$pixels" "$SOURCE_PNG" --out "$ICONSET/$name" >/dev/null
}

render 16 icon_16x16.png
render 32 icon_16x16@2x.png
render 32 icon_32x32.png
render 64 icon_32x32@2x.png
render 128 icon_128x128.png
render 256 icon_128x128@2x.png
render 256 icon_256x256.png
render 512 icon_256x256@2x.png
render 512 icon_512x512.png
render 1024 icon_512x512@2x.png

iconutil --convert icns "$ICONSET" --output "$OUTPUT_PATH"
echo "Created $OUTPUT_PATH"
