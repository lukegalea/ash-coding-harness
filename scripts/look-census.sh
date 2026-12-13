#!/usr/bin/env bash
# look-census.sh — the observation-door replay census (,
#). READ-ONLY: no model call, no fire.
#
#   scripts/look-census.sh dump             # journal (>= 12-10) -> JSONL on stdout (run where the postgres container lives)
#   scripts/look-census.sh run [dump.jsonl]  # dump (or read dump.jsonl) and print the census
#
# On the gate host:
#   scp scripts/look-census.sh scripts/look_census.py user@gate-host:/tmp/ \
#     && ssh user@gate-host 'bash /tmp/look-census.sh run'
#
# PSQL overrides the psql invocation (default: the dev postgres container).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PSQL="${PSQL:-docker exec -i ash-harness-postgres-1 psql -U postgres harness_dev}"

dump() {
  $PSQL -At -c "select row_to_json(x) from (select r.run_key, r.agent_key, r.status, r.step_count, r.budget_spent, t.seq, t.tool, t.args, t.result, t.exit_code, t.duration_ms, t.recorded_at from tool_calls t join runs r on r.id=t.run_id where t.recorded_at >= '2026-12-10' order by r.run_key, t.recorded_at, t.seq, t.id) x"
}

case "${1:-run}" in
  dump) dump ;;
  run)
    src="${2:-}"
    if [ -z "$src" ]; then src="$(mktemp)"; trap 'rm -f "$src"' EXIT; dump > "$src"; fi
    python3 "$HERE/look_census.py" "$src" ;;
  *) echo "usage: look-census.sh dump | run [dump.jsonl]" >&2; exit 2 ;;
esac
