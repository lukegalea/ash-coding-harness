#!/usr/bin/env bash
# Start the harness runtime from its own checkout under the service account.
set -euo pipefail

ROOT="${ASH_HARNESS_ROOT:-$HOME/ash-coding-harness}"
DEVENV="${DEVENV_BIN:-devenv}"

cd "$ROOT"
exec "$DEVENV" shell -- "$ROOT/bin/harness" serve
