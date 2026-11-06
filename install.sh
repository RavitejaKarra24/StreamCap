#!/usr/bin/env bash
# Build, validate, install, and launch StreamCap from source.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")" && pwd)"

if ! xcrun --find swift >/dev/null 2>&1; then
  echo "StreamCap requires the Xcode Command Line Tools." >&2
  echo "Install them with: xcode-select --install" >&2
  exit 1
fi

STREAMCAP_INSTALL=1 "$ROOT_DIR/scripts/build-app.sh" release
open "${STREAMCAP_INSTALL_DIR:-$HOME/Applications}/StreamCap.app"
