#!/bin/zsh
# Build StreamCap, sign with a *stable* local identity, install to ~/Applications.
#
# macOS TCC (Camera / Mic / Screen) is bound to the app code signature.
# Ad-hoc signing (`codesign -s -`) changes every build → re-prompts forever.
# Same certificate + same bundle id + same ~/Applications path → grants stick.

set -euo pipefail
export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:$PATH"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
CONFIGURATION="${1:-release}"
INSTALL="${STREAMCAP_INSTALL:-1}"
INSTALL_DIR="${STREAMCAP_INSTALL_DIR:-$HOME/Applications}"
APP_NAME="StreamCap.app"
KEYCHAIN="$HOME/Library/Application Support/StreamCap Development Signing/StreamCapCodeSigning.keychain"
PASSWORD_FILE="$HOME/Library/Application Support/StreamCap Development Signing/keychain-password"

cd "$ROOT_DIR"
export CLANG_MODULE_CACHE_PATH="${CLANG_MODULE_CACHE_PATH:-$ROOT_DIR/.build/clang-cache}"
export SWIFTPM_MODULECACHE_OVERRIDE="${SWIFTPM_MODULECACHE_OVERRIDE:-$ROOT_DIR/.build/swiftpm-cache}"
/bin/mkdir -p "$CLANG_MODULE_CACHE_PATH" "$SWIFTPM_MODULECACHE_OVERRIDE"

echo "→ Building ($CONFIGURATION)…"
swift build --disable-sandbox --configuration "$CONFIGURATION"

BIN_DIR="$(swift build --disable-sandbox --configuration "$CONFIGURATION" --show-bin-path)"
STAGE_DIR="$ROOT_DIR/.build/$CONFIGURATION/$APP_NAME"
CONTENTS_DIR="$STAGE_DIR/Contents"

echo "→ Resolving stable signing identity…"
SIGN_IDENTITY="$("$ROOT_DIR/scripts/ensure-identity.sh")"
echo "→ Signing identity: $SIGN_IDENTITY"

if [[ -f "$KEYCHAIN" && -f "$PASSWORD_FILE" ]]; then
  /usr/bin/security unlock-keychain -p "$(/bin/cat "$PASSWORD_FILE")" "$KEYCHAIN" 2>/dev/null || true
  existing=()
  while IFS= read -r path; do
    path=${path#\"}; path=${path%\"}
    path=${path##[[:space:]]#}
    [[ -n "$path" && "$path" != "$KEYCHAIN" ]] && existing+=("$path")
  done < <(/usr/bin/security list-keychains -d user)
  /usr/bin/security list-keychains -d user -s "$KEYCHAIN" "${existing[@]}" 2>/dev/null || true
fi

/bin/rm -rf "$STAGE_DIR"
/bin/mkdir -p "$CONTENTS_DIR/MacOS" "$CONTENTS_DIR/Resources"
/bin/cp "$BIN_DIR/StreamCap" "$CONTENTS_DIR/MacOS/StreamCap"
/bin/cp "$ROOT_DIR/Sources/StreamCap/Info.plist" "$CONTENTS_DIR/Info.plist"
/usr/bin/printf 'APPL????' >"$CONTENTS_DIR/PkgInfo"

/usr/bin/codesign \
  --force --deep \
  --keychain "$KEYCHAIN" \
  --sign "$SIGN_IDENTITY" \
  --identifier "com.streamcap.app" \
  "$STAGE_DIR"

echo "→ Staged: $STAGE_DIR"

if [[ "$INSTALL" == "1" ]]; then
  DEST="$INSTALL_DIR/$APP_NAME"
  /bin/mkdir -p "$INSTALL_DIR"

  if [[ -d "$DEST" ]]; then
    echo "→ Updating existing install at $DEST"
    /bin/rm -rf "$DEST/Contents"
    /usr/bin/ditto "$STAGE_DIR/Contents" "$DEST/Contents"
  else
    echo "→ Installing to $DEST"
    /usr/bin/ditto "$STAGE_DIR" "$DEST"
  fi

  /usr/bin/codesign \
    --force --deep \
    --keychain "$KEYCHAIN" \
    --sign "$SIGN_IDENTITY" \
    --identifier "com.streamcap.app" \
    "$DEST"

  /usr/bin/xattr -dr com.apple.quarantine "$DEST" 2>/dev/null || true

  echo ""
  echo "Installed: $DEST"
  echo "Authority: $(/usr/bin/codesign -dv "$DEST" 2>&1 | /usr/bin/awk -F= '/Authority=/ {print $2; exit}')"
  echo "Open with:  open \"$DEST\""
  echo ""
  echo "Always launch THIS copy (not .build/) so Camera / Mic / Screen permissions stick."
else
  echo "Run with: open \"$STAGE_DIR\""
fi
