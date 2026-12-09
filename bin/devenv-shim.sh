#!/usr/bin/env bash
# The `devenv` shim for the devcontainer (copied to /usr/local/bin by the
# Dockerfile). Reproduces the nix `devenv shell -- CMD...` surface so every
# existing acceptance script and doc keeps working unchanged:
#
#   devenv shell -- bash scripts/bench-ab.sh
#   devenv shell                 # interactive, entered environment
#
# Service management (`devenv up`/`down`) is NOT supported inside the
# container: postgres is a compose sibling started from the host via
# bin/devc.sh. The shim exits loudly if asked for it.
set -euo pipefail

: "${HARNESS_WORKSPACE:?HARNESS_WORKSPACE must be the repo root mount (e.g. /workspace)}"

if [ -n "${1:-}" ] && [ "$1" != "shell" ]; then
  echo "devenv-shim: only 'shell' is supported inside the devcontainer (got '$1')." >&2
  echo "devenv-shim: services are managed from the host: bin/devc.sh up|down|ps" >&2
  exit 2
fi

source "$HARNESS_WORKSPACE/.devcontainer/devenv-enter.sh"

[ "${1:-}" = "shell" ] && shift || true
[ "${1:-}" = "--" ] && shift || true

if [ $# -gt 0 ]; then
  exec "$@"
else
  exec bash
fi
