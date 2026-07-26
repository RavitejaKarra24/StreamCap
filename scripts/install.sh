#!/usr/bin/env bash
# Backward-compatible installer entry point. Prefer ./install.sh from the repository root.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
exec "$ROOT_DIR/install.sh"
