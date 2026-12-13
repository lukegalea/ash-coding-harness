#!/usr/bin/env bash
# stall-limit.sh — derive each model's whole-attempt stall limit from the journal. READ-ONLY.
#
#   scripts/stall-limit.sh                       # on the dev host: the dev postgres container; in the app container: psql
#   bash scripts/dev-host.sh sh scripts/stall-limit.sh
#
# The rule (config/models.exs documents it beside the values), per model with a journal:
#   stall_limit_ms = max(60 s, ceil10s(X)),  X = p99.9 of the model's completed call durations (EVERY attempt, error rows out),
#   or, when the model's calls were being cut (stalled attempts > 0.1% of its first attempts), X = the longest completed call:
#   a cut model's p99.9 is censored (attempts a limit cut are not in the sample), and the calls that ran on the last
#   attempt are the only uncut sample of its tail. A model with fewer than 1,000 completed calls has no stable p99.9
#   (one or two observations): it keeps the 60 s default. `limit_2x_s` (2 x X) is the stricter reading, printed to cost it.
# `model` is the journal label (`<id> (<provider>)`); registry key <-> `model:` id in config/models.exs.
set -euo pipefail
if command -v docker >/dev/null 2>&1; then
  PSQL="${PSQL:-docker exec -i ash-harness-postgres-1 psql -U postgres harness_dev}"
else
  PSQL="${PSQL:-psql -U postgres harness_dev}"
fi
$PSQL -X <<'SQL'
with done as (
  select model, duration_us / 1e6 as s
  from model_calls
  where duration_us is not null and finish_reason is not null and finish_reason <> 'error' and model not like 'local-coder%'
), cut as (
  select model, count(*) filter (where stalled) as cut_attempts, count(*) filter (where attempt = 1) as first_attempts
  from model_calls group by 1
), stats as (
  select d.model, count(*) as completed,
         percentile_cont(0.5) within group (order by s) as p50, percentile_cont(0.99) within group (order by s) as p99,
         percentile_cont(0.999) within group (order by s) as p999, max(s) as max_s,
         count(*) filter (where s > 60) as over_60s, count(*) filter (where s > 90) as over_90s,
         count(*) filter (where s > 140) as over_140s
  from done d group by d.model
)
select split_part(t.model, ' (', 1) as model, t.completed,
       round(t.p50::numeric, 1) as p50, round(t.p99::numeric, 1) as p99, round(t.p999::numeric, 1) as p999,
       round(t.max_s::numeric, 1) as max_s, c.cut_attempts, round((100.0 * c.cut_attempts / c.first_attempts)::numeric, 2) as cut_pct,
       case when t.completed < 1000 then 60
            else greatest(60, ceil((case when c.cut_attempts > 0.001 * c.first_attempts then t.max_s else t.p999 end) / 10) * 10)::int end as limit_s,
       case when t.completed < 1000 then 60
            else greatest(60, ceil(2 * (case when c.cut_attempts > 0.001 * c.first_attempts then t.max_s else t.p999 end) / 10) * 10)::int end as limit_2x_s,
       t.over_60s, t.over_90s, t.over_140s
from stats t join cut c on c.model = t.model order by t.completed desc;
SQL
