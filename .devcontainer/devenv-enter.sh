#!/usr/bin/env bash
# The devcontainer equivalent of devenv.nix's `enterShell`. Sourced by
# bin/devenv-shim.sh; keeps the two environments behaviorally identical:
#  - MIX_HOME/HEX_HOME point at the persistent state dir (no ~/.mix leakage)
#  - ulimit -n capped at 65536 (ERTS sizes its fd tables from the hard limit)
#  - PGPORT resolved from the live postgres config when present
#  - empty provider keys dropped (an empty key is worse than an absent one)
set -euo pipefail

STATE="${HARNESS_STATE:-${MIX_HOME%/*}}"   # /state: mix/ + hex/ + erlang-history

mkdir -p "$MIX_HOME" "$HEX_HOME" "$STATE/erlang-history"
export MIX_HOME HEX_HOME HARNESS_STATE="$STATE"
export PATH="$MIX_HOME/bin:$MIX_HOME/escripts:$HEX_HOME/bin:$PATH"

# Cap open files at 65536, soft AND hard (the nix enterShell rationale).
if [ "$(ulimit -Hn)" = "unlimited" ] || [ "$(ulimit -Hn)" -gt 65536 ]; then
  ulimit -n 65536
fi

# In the compose network postgres is always `postgres:5432`; the nix host
# resolves its dynamic port from postgresql.conf. Honor an explicit PGPORT.
if [ -z "${PGPORT:-}" ] && [ -f "$STATE/postgres/postgresql.conf" ]; then
  _pgport="$(sed -n 's/^port = \([0-9]\+\).*/\1/p' "$STATE/postgres/postgresql.conf" | tail -n1)"
  [ -n "$_pgport" ] && export PGPORT="$_pgport"
  unset _pgport
fi
: "${PGPORT:=5432}"
export PGPORT

# Empty provider keys are worse than absent ones (ReqLLM mis-reports).
for _key in ANTHROPIC_API_KEY OPENAI_API_KEY OPENROUTER_API_KEY GOOGLE_API_KEY; do
  [ -z "${!_key:-}" ] && unset "$_key" || true
done
unset _key

export ERL_AFLAGS="-kernel shell_history enabled -kernel shell_history_path '\"$STATE/erlang-history\"'"
