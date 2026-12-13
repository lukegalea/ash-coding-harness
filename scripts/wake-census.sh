#!/usr/bin/env bash
# wake-census.sh — did every finished tool call wake its run, or did the minutely :step sweep have to? READ-ONLY.
#
#   scripts/wake-census.sh orphans                      scheduler jobs `executing` for over 5 minutes: each one switches a sweep off
#   scripts/wake-census.sh runs   [from=..] [to=..]     one line per run: step jobs, lost wake-ups, their wait, parked
#   scripts/wake-census.sh batches [from=..] [to=..]    tool-call turns by number of calls k: how many lost their wake-up
#   PSQL='psql -h <host> -U postgres harness_dev' scripts/wake-census.sh runs from=2026-12-12T04:00   # another journal
#
# A turn's wake-up is LOST when the run's next step job was inserted by the `:step` sweep (a `Scheduler.Step` job: the job's
# `inserted_at` lies inside the scheduler's execution) within 70 s of the turn's last tool call finishing, and no model call of the
# run began in between: the run had a step to take, the wake-ups enqueued nothing that took it, and it waited for the next whole
# minute (0-60 s, mean 34 s in the journal it was sized on). With the sweep dead (`orphans`) such a run waits for its deadline: "parked" =
# failed `deadline_exceeded` with every invocation final.
# Columns of `runs`: run_key, status, error_code, step_count, step_jobs, lost, lost_wait_s (sum of the sweep's delays), parked.
# Columns of `batches`: k (6 = six or more), turns, lost, percent. Times are UTC. `PSQL` names the psql invocation. The window filters on the step job's `inserted_at`.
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
[ -n "$FROM" ] && WHERE="$WHERE and j.inserted_at >= '$FROM'"
[ -n "$TO" ] && WHERE="$WHERE and j.inserted_at < '$TO'"
# The shared tables of `runs` and `batches` (temp tables of one psql session).
PRELUDE=$(cat <<SQL
create temp table sj as
  select (j.args->'primary_key'->>'id')::uuid as run_id, j.inserted_at,
         exists (select 1 from oban_jobs t where t.worker like '%.AshOban.Scheduler.Step' and t.state = 'completed'
                 and j.inserted_at between t.attempted_at and t.completed_at + interval '20 milliseconds') as swept
  from oban_jobs j where j.worker like '%.AshOban.Worker.Step' and $WHERE;
create index on sj (run_id, inserted_at);
create temp table mc as select split_part(caller, ':', 2)::uuid as run_id, started_at from model_calls where caller like 'run:%';
create index on mc (run_id, started_at);
create temp table grp as
  select i.run_id, i.step_seq, count(*) as k, max(e.completed_at) as last_exec
  from oban_jobs e join invocations i on i.id = (e.args->'primary_key'->>'id')::uuid
  where e.worker like '%.AshOban.Worker.Execute' and e.state = 'completed'
    and exists (select 1 from sj where sj.run_id = i.run_id)
  group by 1, 2;
create temp table lost as
  select g.*, (select min(s.inserted_at) from sj s
               where s.swept and s.run_id = g.run_id and s.inserted_at > g.last_exec and s.inserted_at < g.last_exec + interval '70 seconds'
                 and not exists (select 1 from mc where mc.run_id = g.run_id and mc.started_at > g.last_exec - interval '1 second'
                                 and mc.started_at < s.inserted_at)) as sweep_at
  from grp g;
SQL
)
case "$CMD" in
  orphans)
    $PSQL -X -q -At -F '|' -f - <<SQL
select id, worker, queue, attempted_at, round(extract(epoch from now() at time zone 'utc' - attempted_at)::numeric) as executing_s
from oban_jobs where state = 'executing' and worker like '%.AshOban.Scheduler.%'
  and attempted_at < (now() at time zone 'utc') - interval '5 minutes' order by id
SQL
    ;;
  runs)
    $PSQL -X -q -At -F '|' -f - <<SQL
$PRELUDE
select r.run_key, r.status, coalesce(r.error_code, ''), r.step_count,
       (select count(*) from sj where sj.run_id = r.id),
       (select count(*) from lost where lost.run_id = r.id and lost.sweep_at is not null),
       coalesce((select round(sum(extract(epoch from lost.sweep_at - lost.last_exec))::numeric) from lost
                 where lost.run_id = r.id and lost.sweep_at is not null), 0),
       (r.status = 'failed' and r.error_code = 'deadline_exceeded'
         and not exists (select 1 from invocations i where i.run_id = r.id and i.status in
              ('requested','awaiting_approval','request_info','ready','executing','dispatched','outcome_unknown')))::int
from runs r where exists (select 1 from sj where sj.run_id = r.id) order by r.run_key
SQL
    ;;
  batches)
    $PSQL -X -q -At -F '|' -f - <<SQL
$PRELUDE
select least(k, 6), count(*), count(sweep_at), round(100.0 * count(sweep_at) / count(*), 2) from lost group by 1 order by 1
SQL
    ;;
  *) sed -n '2,19p' "$0" >&2; exit 2 ;;
esac
