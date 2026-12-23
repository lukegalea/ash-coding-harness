#!/usr/bin/env bash
# call-level.sh — the call-level instruments' replay. READ-ONLY: no model call, no
# fire; it writes nothing but its own stdout (and the dump file you redirect it to).
#
#   scripts/call-level.sh dump > host.jsonl          # the bench journals of ONE database -> JSONL
#   scripts/call-level.sh run  [--lib DIR] [--tsv F]... [--corpus A,B] [--pairs|--noise|--refusals|--samples N] HOST=host.jsonl...
#
# `dump` reads the database the PSQL command reaches (default: harness_dev in the dev postgres
# container; PSQL overrides, e.g. over the docker CLI to another host:
#
#   DOCKER_HOST=ssh://<user>@<host> PSQL='docker exec -i ash-harness-postgres-1 psql -U postgres harness_dev' \
#     scripts/call-level.sh dump > local.jsonl
#
# One line per row, `t` naming the table: `run` (runs), `call` (tool_calls, whole result text),
# `model` (model_calls, metadata only: no input/output blobs), `inv` (invocations: the step each
# tool call was issued in, which tool_calls does not carry). Bench runs (agent_key coder-bench*)
# and Drive runs (run_key drive-*) both dump — cost and instruments select by run key, not by
# the agent-key prefix, which a Drive run never matches. The corpora are cut in Elixir
# (Harness.Bench.CallLevel.Corpora), where the arm windows are written down.
#
# `run` replays the dumps (absolute paths) through the pure instruments and prints the report. It
# runs where the harness compiles (the app container), in LIB's priv/bench/call_level.exs:
#
#   bin/devc.sh exec bash scripts/call-level.sh run --lib /workspace/harness --tsv /tmp/draw.tsv host-a=/tmp/host-a.jsonl
#
# Modes of `run` (default: every selected arm's instruments): `--pairs` the paired comparisons with
# intervals, `--noise` the false-alarm rate of those intervals (same-interface arms compared pairwise),
# `--refusals` the run_contract census and alias replay, `--samples N` N hand-check rows per instrument.
# `--tsv` files (acceptance/ab/*.tsv of the draws, the `run=` key in check_detail) add each cell's
# resolved flag and wall; without them the resolved-conditioned numbers and the wall split print n/a.
set -euo pipefail
PSQL="${PSQL:-docker exec -i ash-harness-postgres-1 psql -U postgres harness_dev}"

# The SQL goes in on stdin (`psql -f -`) so a PSQL that is an ssh/docker pipeline needs no quoting.
q() { $PSQL -At -f - ; }

dump() {
  # model_calls.attempt/stalled arrived with the stall fix: a host without that migration has
  # neither column, and its rows read as attempt 1, not stalled.
  local cols
  cols=$(echo "select count(*) from information_schema.columns where table_name='model_calls' and column_name='stalled'" | q)
  local extra="1 as attempt, false as stalled"
  [ "$cols" = "1" ] && extra="m.attempt, m.stalled"

  q <<'SQL'
select row_to_json(x) from (
  select 'run' as t, r.run_key, r.agent_key, r.status, r.step_count, r.tool_call_count,
         r.prompt_tokens_used, r.output_tokens_used
  from runs r
  where r.agent_key like 'coder-bench%' or r.run_key like 'drive-%') x;
SQL
  q <<'SQL'
select row_to_json(x) from (
  select 'call' as t, r.run_key, extract(epoch from c.recorded_at)::float8 as ts, c.tool, c.args::text as args, c.result,
         c.exit_code, c.duration_ms
  from tool_calls c join runs r on r.id = c.run_id
  where r.agent_key like 'coder-bench%' or r.run_key like 'drive-%'
  order by r.run_key, c.recorded_at, c.ctid) x;
SQL
  q <<SQL
select row_to_json(x) from (
  select 'model' as t, r.run_key, split_part(m.caller, ':', 3) as step, m.status,
         extract(epoch from m.started_at)::float8 as started_at, m.duration_us, m.ttft_us, m.finish_reason,
         $extra, m.cost_micro_usd, m.served_model
  from model_calls m join runs r on r.id::text = split_part(m.caller, ':', 2)
  where r.agent_key like 'coder-bench%' or r.run_key like 'drive-%'
  order by r.run_key, m.started_at) x;
SQL
  q <<'SQL'
select row_to_json(x) from (
  select 'inv' as t, r.run_key, i.step_seq, i.tool_call_id, regexp_replace(i.target, '^.*\.(kit_)?', '') as tool,
         i.status, i.args::text as args
  from invocations i join runs r on r.id = i.run_id
  where (r.agent_key like 'coder-bench%' or r.run_key like 'drive-%') and i.kind = 'tool_call'
  order by r.run_key, i.step_seq) x;
SQL
}

case "${1:-}" in
  dump) dump ;;
  run)
    shift
    LIB=/workspace/harness
    if [ "${1:-}" = "--lib" ]; then LIB="$2"; shift 2; fi
    cd "$LIB"
    exec mix run --no-start priv/bench/call_level.exs "$@" ;;
  *) echo "usage: call-level.sh dump | run [--lib DIR] [--tsv F]... [--corpus A,B] [--pairs|--noise|--refusals|--samples N] HOST=dump.jsonl..." >&2; exit 2 ;;
esac
