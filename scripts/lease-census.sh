#!/usr/bin/env bash
# lease-census.sh — dump every model-call step that was requested more than once. READ-ONLY.
#
#   scripts/lease-census.sh dump [from=2026-12-12T04:00] [to=2026-12-12T16:00] > dup_calls.psv
#   python3 scripts/lease-census.py dup_calls.psv
#   PSQL='psql -h <host> -U postgres harness_dev' scripts/lease-census.sh dump from=2026-12-12T04:00 > dup_calls.psv   # another journal
#   scripts/lease-census.sh retries [from=..] [to=..]     # one line per run: rows, callers, retries, stalled, truncated, calls > 300 s
#
# One row per model_calls row of every caller (`run:<run id>:<step seq>`) that has two rows with the same `attempt`: the
# same step claimed and asked again, which is what the vendor's 300 s step lease does to a call that is still decoding
# (the stall retry of GuardedReqLLM numbers its rows 2, 3 within one claim and is not a lease repeat). Columns (pipe-separated):
# run_key, step seq, model, status, attempt, stalled, started_at (epoch s), completed_at (epoch s, 0 = never),
# duration_us (-1 = none), finish_reason, hex(usage), id, journaled (assistant steps the journal holds at this seq: must
# be 0 or 1), match (1-based byte offset of this call's first 24 bytes of answer text inside the journaled assistant
# step, 0 = not there, empty = no text to test), run status, run step_seq, run step_count, the completed_at of the Oban
# step job that made this call (epoch s; independent of model_calls; empty = job pruned). Times are UTC.
# `PSQL` names the psql invocation, as in local-latency.sh.
set -euo pipefail
if command -v docker >/dev/null 2>&1; then
  PSQL="${PSQL:-docker exec -i ash-harness-postgres-1 psql -U postgres harness_dev}"
else
  PSQL="${PSQL:-psql -U postgres harness_dev}"
fi
CMD="${1:-}"; shift || true
FROM=""; TO=""
for kv in "$@"; do
  v="${kv#*=}"
  case "${kv%%=*}" in from) FROM="${v/T/ }" ;; to) TO="${v/T/ }" ;; *) echo "unknown filter $kv" >&2; exit 2 ;; esac
done
WHERE="true"
[ -n "$FROM" ] && WHERE="$WHERE and started_at >= '$FROM'"
[ -n "$TO" ] && WHERE="$WHERE and started_at < '$TO'"
case "$CMD" in
  dump)
    $PSQL -X -At -F '|' -f - <<SQL
with dup as (
  select caller from model_calls where caller like 'run:%' and $WHERE group by caller, attempt having count(*) > 1
), t as (
  select m.*, split_part(m.caller, ':', 2) as run_id, split_part(m.caller, ':', 3)::int as seq,
         position('\x6f75747075745f74657874'::bytea in m.output) as p
  from model_calls m where m.caller in (select caller from dup)
)
select r.run_key, t.seq, t.model, t.status, t.attempt, t.stalled,
       extract(epoch from t.started_at)::float8, coalesce(extract(epoch from t.completed_at)::float8, 0),
       coalesce(t.duration_us, -1), coalesce(t.finish_reason, ''), coalesce(encode(t.usage, 'hex'), ''), t.id,
       (select count(*) from agent_steps s where s.run_id = r.id and s.seq = t.seq and s.role = 'assistant'),
       case when t.p > 0 and get_byte(t.output, t.p + 10) = 109
                 and (get_byte(t.output, t.p + 11) * 16777216 + get_byte(t.output, t.p + 12) * 65536
                      + get_byte(t.output, t.p + 13) * 256 + get_byte(t.output, t.p + 14)) >= 28
            then (select position(substring(t.output from t.p + 18 for 24) in convert_to(s.parts::text, 'UTF8'))
                  from agent_steps s where s.run_id = r.id and s.seq = t.seq and s.role = 'assistant')
       end,
       r.status, r.step_seq, r.step_count,
       (select coalesce(extract(epoch from j.completed_at)::float8, 0) from oban_jobs j
         where j.worker like '%.Worker.Step' and j.args->'primary_key'->>'id' = t.run_id
           and j.attempted_at between t.started_at - interval '3 seconds' and t.started_at
         order by j.attempted_at desc limit 1)
from t join runs r on r.id::text = t.run_id
order by r.run_key, t.seq, t.started_at
SQL
    ;;
  retries)
    # The step-lease fix's pass readout. wall = completed_at - started_at (the journal's duration_us can sit on the wrong
    # row of two overlapping calls). rows - retries = callers asked once: it equals callers when no step was claimed twice.
    $PSQL -X -At -F '|' -f - <<SQL
select r.run_key, count(*) as rows, count(distinct m.caller) as callers, sum((m.attempt > 1)::int) as retries,
       sum(m.stalled::int) as stalled, sum((m.error like '%truncated%')::int) as truncated,
       sum((extract(epoch from m.completed_at - m.started_at) > 300)::int) as over_300s,
       round(max(extract(epoch from m.completed_at - m.started_at))::numeric) as max_s,
       round(min(case when m.stalled then extract(epoch from m.completed_at - m.started_at) end)::numeric) as min_stalled_s,
       (select count(*) from agent_steps s where s.run_id = r.id and s.role = 'assistant') as assistant_steps, r.step_count, r.status
from model_calls m join runs r on r.id::text = split_part(m.caller, ':', 2)
where m.caller like 'run:%' and $WHERE
group by r.id, r.run_key, r.step_count, r.status order by r.run_key
SQL
    ;;
  *) sed -n '2,16p' "$0" >&2; exit 2 ;;
esac
