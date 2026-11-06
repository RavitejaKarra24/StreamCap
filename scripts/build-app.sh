#!/usr/bin/env bash
# Build StreamCap from source, validate the finished app bundle, and optionally install it.
#
# Two signing modes:
#   local (default) — a stable per-machine identity, so macOS retains TCC permissions
#                     (Screen, Camera, Microphone) across local rebuilds.
#   adhoc           — `codesign --sign -`, the portable signature used for the
#                     downloadable zip. See scripts/package-zip.sh.
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:$PATH"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIGURATION="${1:-release}"
INSTALL="${STREAMCAP_INSTALL:-1}"
SIGN_MODE="${STREAMCAP_SIGN_MODE:-local}"
INSTALL_DIR="${STREAMCAP_INSTALL_DIR:-$HOME/Applications}"
APP_NAME="StreamCap.app"
BUNDLE_ID="com.streamcap.app"
ICON_PATH="$ROOT_DIR/Sources/StreamCap/Resources/AppIcon.icns"
KEYCHAIN="$HOME/Library/Application Support/StreamCap Development Signing/StreamCapCodeSigning.keychain"
PASSWORD_FILE="$HOME/Library/Application Support/StreamCap Development Signing/keychain-password"

require_tool() {
  command -v "$1" >/dev/null 2>&1 || {
    echo "ERROR: $1 is required." >&2
    exit 1
  }
}

verify_bundle() {
  local bundle="$1"
  /usr/bin/plutil -lint "$bundle/Contents/Info.plist" >/dev/null
  /usr/bin/codesign --verify --deep --strict --verbose=2 "$bundle"
}

stop_installed_app() {
  local executable="$1"
  /usr/bin/pkill -x "$executable" 2>/dev/null || true

  for _ in {1..20}; do
    if ! /usr/bin/pgrep -x "$executable" >/dev/null 2>&1; then
      return 0
    fi
    /bin/sleep 0.1
  done

  echo "ERROR: $executable is still running; quit it and try again." >&2
  exit 1
}

case "$SIGN_MODE" in
  local | adhoc) ;;
  *)
    echo "ERROR: STREAMCAP_SIGN_MODE must be 'local' or 'adhoc' (got '$SIGN_MODE')." >&2
    exit 1
    ;;
esac

require_tool xcrun
require_tool swift
require_tool codesign
require_tool plutil
require_tool ditto
require_tool iconutil

if ! xcrun --find swift >/dev/null 2>&1; then
  echo "ERROR: Install the Xcode Command Line Tools with: xcode-select --install" >&2
  exit 1
fi

[[ -f "$ICON_PATH" ]] || {
  echo "ERROR: Missing app icon at $ICON_PATH. Run ./scripts/build-icon.sh first." >&2
  exit 1
}

cd "$ROOT_DIR"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$ROOT_DIR/.build/clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$ROOT_DIR/.build/swiftpm-cache}"
/bin/mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFTPM_MODULECACHE_OVERRIDE"

build_args=(--disable-sandbox --configuration "$CONFIGURATION")
if swift build --help 2>/dev/null | /usr/bin/grep -q 'swiftbuild'; then
  build_args=(--build-system swiftbuild "${build_args[@]}")
fi

# A universal binary runs on Intel Macs as well as Apple silicon, which is the whole
# point for a download strangers install. It costs roughly twice the build time, so
# local iteration builds only for this machine and the distributable turns it on.
if [[ "${STREAMCAP_UNIVERSAL:-0}" == "1" ]]; then
  build_args+=(--arch arm64 --arch x86_64)
  echo "→ Building a universal (arm64 + x86_64) binary…"
fi

echo "→ Building ($CONFIGURATION)…"
swift build "${build_args[@]}"
BIN_DIR="$(swift build "${build_args[@]}" --show-bin-path)"

STAGE_DIR="$ROOT_DIR/.build/$CONFIGURATION/$APP_NAME"
CONTENTS_DIR="$STAGE_DIR/Contents"

# Signatures nest inside-out, so any nested bundle would have to be signed before the
# outer .app. StreamCap has none: the executable is a single binary and the icon is a
# plain resource file, so signing the bundle once is sufficient.
sign_args=(--force --deep --identifier "$BUNDLE_ID")

if [[ "$SIGN_MODE" == "adhoc" ]]; then
  echo "→ Signing mode: ad-hoc (portable, for distribution)"
  sign_args+=(--sign - --timestamp=none)
else
  echo "→ Resolving stable signing identity…"
  SIGN_IDENTITY="$("$ROOT_DIR/scripts/ensure-identity.sh")"
  echo "→ Signing identity: $SIGN_IDENTITY"
  sign_args+=(--keychain "$KEYCHAIN" --sign "$SIGN_IDENTITY")

  if [[ -f "$KEYCHAIN" && -f "$PASSWORD_FILE" ]]; then
    /usr/bin/security unlock-keychain -p "$(<"$PASSWORD_FILE")" "$KEYCHAIN" 2>/dev/null || true
    existing=()
    while IFS= read -r path; do
      path="$(printf '%s' "$path" | /usr/bin/sed -E 's/^[[:space:]]*//; s/^"//; s/"$//')"
      [[ -n "$path" && "$path" != "$KEYCHAIN" ]] && existing+=("$path")
    done < <(/usr/bin/security list-keychains -d user)
    /usr/bin/security list-keychains -d user -s "$KEYCHAIN" "${existing[@]}" 2>/dev/null || true
  fi
fi

/bin/rm -rf "$STAGE_DIR"
/bin/mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"
/bin/cp "$BIN_DIR/StreamCap" "$CONTENTS_DIR/MacOS/StreamCap"
/bin/chmod 755 "$CONTENTS_DIR/MacOS/StreamCap"
/bin/cp "$ROOT_DIR/Sources/StreamCap/Info.plist" "$CONTENTS_DIR/Info.plist"
/bin/cp "$ICON_PATH" "$CONTENTS_DIR/Resources/AppIcon.icns"
/usr/bin/printf 'APPL????' > "$CONTENTS_DIR/PkgInfo"

/usr/bin/codesign "${sign_args[@]}" "$STAGE_DIR"
verify_bundle "$STAGE_DIR"

echo "→ Staged and verified: $STAGE_DIR"

if [[ "$INSTALL" == "1" ]]; then
  DEST="$INSTALL_DIR/$APP_NAME"
  /bin/mkdir -p "$INSTALL_DIR"

  if [[ -d "$DEST" ]]; then
    echo "→ Updating existing install at $DEST"
    stop_installed_app StreamCap
    /bin/rm -rf "$DEST/Contents"
    /usr/bin/ditto "$STAGE_DIR/Contents" "$DEST/Contents"
  else
    echo "→ Installing to $DEST"
    /usr/bin/ditto "$STAGE_DIR" "$DEST"
  fi

  /usr/bin/codesign "${sign_args[@]}" "$DEST"
  verify_bundle "$DEST"

  /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true
  # Notify Finder that the existing bundle's resources changed during an update.
  /usr/bin/touch "$DEST"

  echo ""
  echo "Installed and verified: $DEST"
  echo "Signed by: $(/usr/bin/codesign -dv --verbose=2 "$DEST" 2>&1 | /usr/bin/awk -F= '/^Authority=/ && !found {print $2; found=1} END {if (!found) print "ad-hoc"}')"
  echo "Open with:  open \"$DEST\""
  echo ""
  echo "Launch this installed copy so macOS can associate its permissions with the stable app identity."
else
  echo "Run with: open \"$STAGE_DIR\""
fi
