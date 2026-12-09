select status, count(*) from model_calls group by status;
select left(coalesce(output->>'output_text', 'NULL'), 40) as text, status, inserted_at
from model_calls order by inserted_at desc limit 6;
