\echo === completed rows' output text ===
select id, status, left(coalesce(decode(convert_from(output, 'utf8'), 'utf8')::jsonb ->> 'output_text', 'NULL'), 60) as text
from model_calls where status = 'completed' order by inserted_at desc;

\echo === cleanup: debug-era journal junk ===
delete from model_calls;
delete from agent_steps;
delete from invocations;
delete from notes;
delete from oban_jobs;
delete from runs;

\echo === counts after cleanup ===
select (select count(*) from runs), (select count(*) from model_calls), (select count(*) from oban_jobs);
