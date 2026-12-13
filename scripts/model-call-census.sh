#!/usr/bin/env bash
# model-call-census.sh — the model-call duration / stall census.
# READ-ONLY: no model call, no fire.
#
# Not `harness/priv/bench/stall_census.exs`: that script reads ONE bench invocation's window and
# classifies how its calls ended (the interleaved clause A/B's per-ticket canary). This one reads the
# whole journal's duration distribution to size the harness's own stall limit (GuardedReqLLM).
#
#   scripts/model-call-census.sh dump                 # model_calls joined to runs and chat spans -> JSONL on stdout
#   scripts/model-call-census.sh run [dump.jsonl] [--limit-ms N]   # dump (or read dump.jsonl) and print the census
#
# On the gate host:
#   scp scripts/model-call-census.sh scripts/model_call_census.py user@gate-host:/tmp/ \
#     && ssh user@gate-host 'bash /tmp/model-call-census.sh run'
#
# PSQL overrides the psql invocation (default: the dev postgres container).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PSQL="${PSQL:-docker exec -i ash-harness-postgres-1 psql -U postgres harness_dev}"

# A row's chat span: the telemetry trace of a run is its id without dashes; the span of THIS call is the one
# of the same caller that started within 2 s of the row (a retry of one step shares the caller). Rows that never
# finished have none.
dump() {
  $PSQL -At -c "
select row_to_json(x) from (
  select m.caller, m.status, extract(epoch from m.started_at)::float8 as started_at, m.ttft_us, m.duration_us,
         m.finish_reason, r.run_key, r.agent_key,
         (s.attributes->>'gen_ai.usage.input_tokens')::bigint as in_tokens,
         (s.attributes->>'gen_ai.usage.output_tokens')::bigint as out_tokens,
         (s.attributes->>'gen_ai.usage.reasoning.output_tokens')::bigint as reasoning_tokens
  from model_calls m
  join runs r on r.id::text = split_part(m.caller, ':', 2)
  left join lateral (
    select attributes from telemetry_spans t
    where t.trace_id = replace(split_part(m.caller, ':', 2), '-', '')
      and t.name like 'chat %'
      and t.attributes->>'harness.caller' = m.caller
      and abs(t.start_us - extract(epoch from m.started_at) * 1000000) < 2000000
    limit 1) s on true
  order by m.started_at) x"
}

case "${1:-run}" in
  dump) dump ;;
  run)
    shift
    src=""
    if [ $# -gt 0 ] && [ "${1#--}" != "$1" ]; then :; elif [ $# -gt 0 ]; then src="$1"; shift; fi
    if [ -z "$src" ]; then src="$(mktemp)"; trap 'rm -f "$src"' EXIT; dump > "$src"; fi
    python3 "$HERE/model_call_census.py" "$src" "$@" ;;
  *) echo "usage: model-call-census.sh dump | run [dump.jsonl] [--limit-ms N]" >&2; exit 2 ;;
esac
