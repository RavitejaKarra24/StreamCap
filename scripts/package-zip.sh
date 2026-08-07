#!/usr/bin/env bash
# Produce the downloadable StreamCap.zip.
#
# Build a release bundle, ad-hoc sign it, archive it with `ditto` (the `zip` command
# drops the metadata that the code signature covers, producing an app that will not
# launch on Apple silicon), then unpack that archive and re-verify the copy a user
# would actually run. A broken archive should fail here, not on a stranger's Mac.
#
# Usage: ./scripts/package-zip.sh [output.zip]
set -euo pipefail

export PATH="/usr/bin:/bin:/usr/sbin:/sbin:/opt/homebrew/bin:$PATH"

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
APP_NAME="StreamCap.app"
STAGE_DIR="$ROOT_DIR/.build/release/$APP_NAME"
ZIP_PATH="${1:-$ROOT_DIR/StreamCap.zip}"

echo "→ Building and ad-hoc signing the release bundle…"
# Universal: this is the copy strangers download, and an arm64-only build simply
# will not launch on an Intel Mac.
STREAMCAP_INSTALL=0 STREAMCAP_SIGN_MODE=adhoc STREAMCAP_UNIVERSAL=1 \
  "$ROOT_DIR/scripts/build-app.sh" release

VERIFY_DIR="$(/usr/bin/mktemp -d "${TMPDIR:-/tmp}/streamcap-package.XXXXXX")"
cleanup() { /bin/rm -rf "$VERIFY_DIR"; }
trap cleanup EXIT

echo "→ Archiving with ditto…"
/bin/rm -f "$ZIP_PATH"
/usr/bin/ditto -c -k --keepParent "$STAGE_DIR" "$ZIP_PATH"

echo "→ Unpacking the archive and re-verifying the signature…"
/usr/bin/ditto -x -k "$ZIP_PATH" "$VERIFY_DIR"

UNPACKED="$VERIFY_DIR/$APP_NAME"
[[ -d "$UNPACKED" ]] || {
  echo "ERROR: $ZIP_PATH does not contain $APP_NAME at its top level." >&2
  exit 1
}
[[ -f "$UNPACKED/Contents/Resources/AppIcon.icns" ]] || {
  echo "ERROR: The archived bundle is missing its icon." >&2
  exit 1
}
/usr/bin/plutil -lint "$UNPACKED/Contents/Info.plist" >/dev/null
/usr/bin/codesign --verify --deep --strict --verbose=2 "$UNPACKED"

# An arm64-only zip launches fine on the machine that built it and fails silently on
# every Intel Mac, so check the slices on the copy that actually ships.
ARCHS="$(/usr/bin/lipo -archs "$UNPACKED/Contents/MacOS/StreamCap")"
for required in arm64 x86_64; do
  case " $ARCHS " in
    *" $required "*) ;;
    *)
      echo "ERROR: the packaged binary is missing the $required slice (has: $ARCHS)." >&2
      exit 1
      ;;
  esac
done
echo "→ Architectures: $ARCHS"

VERSION="$(/usr/bin/plutil -extract CFBundleShortVersionString raw -o - "$UNPACKED/Contents/Info.plist")"
SIZE="$(/usr/bin/du -h "$ZIP_PATH" | /usr/bin/awk '{print $1}')"

echo ""
echo "Packaged: $ZIP_PATH"
echo "Version:  $VERSION"
echo "Size:     $SIZE"
echo "Signature: ad-hoc (valid, not notarized — first launch needs Open Anyway)"
echo ""
echo "Commit this zip in the same change as any user-facing update, so nobody downloads stale code."
