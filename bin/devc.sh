#!/usr/bin/env bash
# Host-side driver for the harness devcontainer. Runs on any docker host:
# the win11 Docker Desktop box (via Git-Bash or WSL2) and the linux boxes.
#
#   devc.sh up                 # build if needed, start postgres + app (detached)
#   devc.sh down               # stop + remove containers (volumes kept)
#   devc.sh destroy            # down + delete the pg/state volumes (clean slate)
#   devc.sh ps                 # container status
#   devc.sh logs [svc]         # follow logs (default: all)
#   devc.sh migrate            # apply migrations to harness_test + harness_dev
#                              # (a fresh box needs this before the suite; the
#                              #   nix operators do it by hand too)
#   devc.sh shell [cmd...]     # enter the devenv environment in `app`
#   devc.sh exec <cmd...>      # raw exec in `app` (no environment entry)
#
# Gate usage (identical to the nix hosts):
#   bin/devc.sh up
#   bin/devc.sh shell bash scripts/bench-ab.sh
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE=(docker compose -f "$ROOT/.devcontainer/docker-compose.yml" -p ash-harness)
# Per-machine tuning (gitignored): env, limits, postgres flags for this host's
# cores and memory per host.
if [ -f "$ROOT/.devcontainer/docker-compose.local.yml" ]; then
  COMPOSE=(docker compose -f "$ROOT/.devcontainer/docker-compose.yml" -f "$ROOT/.devcontainer/docker-compose.local.yml" -p ash-harness)
fi

cmd="${1:-ps}"
[ $# -gt 0 ] && shift || true

case "$cmd" in
  up)
    "${COMPOSE[@]}" up -d --build "$@"
    ;;
  down)
    "${COMPOSE[@]}" down "$@"
    ;;
  destroy)
    "${COMPOSE[@]}" down -v
    ;;
  ps)
    "${COMPOSE[@]}" ps
    ;;
  logs)
    if [ $# -eq 0 ]; then
      exec "${COMPOSE[@]}" logs -f --tail=200
    else
      exec "${COMPOSE[@]}" logs -f --tail=200 "$@"
    fi
    ;;
  migrate)
    # Test DB: drop+create+migrate. The memory tests' ensure_schema can leave
    # tables behind on a non-sandbox connection, which would make a plain
    # re-migrate crash on duplicate_table; the recreation is deterministic.
    # Dev DB: plain migrate (idempotent; nothing in the suite writes to it).
    exec "${COMPOSE[@]}" exec -i app bash -c \
      'cd "$HARNESS_WORKSPACE/harness" && MIX_ENV=test mix ecto.drop --force 2>/dev/null; MIX_ENV=test mix ecto.create && MIX_ENV=test mix ecto.migrate && mix ecto.migrate'
    ;;
  shell)
    if [ $# -eq 0 ]; then
      exec "${COMPOSE[@]}" exec -it app devenv shell
    else
      exec "${COMPOSE[@]}" exec -i app devenv shell -- "$@"
    fi
    ;;
  exec)
    [ $# -gt 0 ] || { echo "devc.sh: exec needs a command" >&2; exit 2; }
    exec "${COMPOSE[@]}" exec -i app "$@"
    ;;
  *)
    echo "usage: devc.sh up|down|destroy|ps|logs|shell|exec [args...]" >&2
    exit 2
    ;;
esac
