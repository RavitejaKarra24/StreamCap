#!/bin/zsh
# Build (release) and install StreamCap into ~/Applications.
set -euo pipefail
ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
STREAMCAP_INSTALL=1 exec "$ROOT_DIR/scripts/build-app.sh" release
