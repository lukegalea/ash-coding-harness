#!/usr/bin/env bash
# create-census.sh — the write-door replay census (,
#). READ-ONLY: no model call, no fire.
#
#   scripts/create-census.sh dump            # journal -> JSONL on stdout (run where the postgres container lives)
#   scripts/create-census.sh run [dump.jsonl] # dump (or read dump.jsonl) and print the census
#
# On the gate host:
#   scp scripts/create-census.sh scripts/create_census.py user@gate-host:/tmp/ \
#     && ssh user@gate-host 'bash /tmp/create-census.sh run'
#
# PSQL overrides the psql invocation (default: the dev postgres container).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PSQL="${PSQL:-docker exec -i ash-harness-postgres-1 psql -U postgres harness_dev}"

dump() {
  $PSQL -At -c "select row_to_json(x) from (select r.run_key, r.agent_key, r.status, t.seq, t.tool, t.args, t.result, t.exit_code, t.recorded_at from tool_calls t join runs r on r.id=t.run_id order by r.run_key, t.recorded_at, t.seq) x"
}

case "${1:-run}" in
  dump) dump ;;
  run)
    src="${2:-}"
    if [ -z "$src" ]; then src="$(mktemp)"; trap 'rm -f "$src"' EXIT; dump > "$src"; fi
    python3 "$HERE/create_census.py" "$src" ;;
  *) echo "usage: create-census.sh dump | run [dump.jsonl]" >&2; exit 2 ;;
esac
