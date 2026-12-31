-- Finished-record guards for the harness account deployment.
-- Apply after migrations as ash_harness_owner. Idempotent.
--
-- A finished run (completed, failed or cancelled) cannot be deleted or changed,
-- except for the bookkeeping the host itself performs after a run stops:
--   * modified_on;
--   * variables, and only its _harness_formatting key;
--   * the acceptance fields, written together once from NULL, then immutable.
-- Evidence, signed acceptances and landing receipts are append-only.

CREATE OR REPLACE FUNCTION ash_harness_finished_run_guard()
RETURNS trigger
LANGUAGE plpgsql
AS $$
DECLARE
  old_row jsonb := to_jsonb(OLD);
  new_row jsonb := to_jsonb(NEW);
  changed text[];
  allowed text[] := ARRAY[
    'modified_on',
    'variables',
    'accepted_digest',
    'accepted_by',
    'accepted_at',
    'accepted_commit',
    'accepted_tree'
  ];
BEGIN
  IF TG_OP = 'DELETE' THEN
    IF OLD.status IN ('completed', 'failed', 'cancelled') THEN
      RAISE EXCEPTION 'finished run rows cannot be deleted'
        USING ERRCODE = '42501';
    END IF;
    RETURN OLD;
  END IF;

  IF OLD.status IN ('completed', 'failed', 'cancelled') THEN
    SELECT array_agg(k) INTO changed
    FROM jsonb_object_keys(old_row) AS k
    WHERE (old_row -> k) IS DISTINCT FROM (new_row -> k)
      AND NOT (k = ANY(allowed));

    IF changed IS NOT NULL THEN
      RAISE EXCEPTION 'finished run rows cannot be changed (columns: %)',
        array_to_string(changed, ', ')
        USING ERRCODE = '42501';
    END IF;

    IF (coalesce(old_row -> 'variables', '{}'::jsonb) - '_harness_formatting')
       IS DISTINCT FROM
       (coalesce(new_row -> 'variables', '{}'::jsonb) - '_harness_formatting') THEN
      RAISE EXCEPTION 'finished run rows cannot change variables except _harness_formatting'
        USING ERRCODE = '42501';
    END IF;

    -- Acceptance fields are written together once, and never changed after.
    IF (old_row -> 'accepted_digest') IS DISTINCT FROM (new_row -> 'accepted_digest')
       OR (old_row -> 'accepted_by') IS DISTINCT FROM (new_row -> 'accepted_by')
       OR (old_row -> 'accepted_at') IS DISTINCT FROM (new_row -> 'accepted_at')
       OR (old_row -> 'accepted_commit') IS DISTINCT FROM (new_row -> 'accepted_commit')
       OR (old_row -> 'accepted_tree') IS DISTINCT FROM (new_row -> 'accepted_tree') THEN
      IF old_row ->> 'accepted_at' IS NOT NULL
         OR old_row ->> 'accepted_digest' IS NOT NULL
         OR (old_row -> 'accepted_by') IS DISTINCT FROM 'null'::jsonb
         OR old_row ->> 'accepted_commit' IS NOT NULL
         OR old_row ->> 'accepted_tree' IS NOT NULL THEN
        RAISE EXCEPTION 'a recorded acceptance cannot be changed'
          USING ERRCODE = '42501';
      END IF;

      IF new_row ->> 'accepted_at' IS NULL
         OR new_row ->> 'accepted_digest' IS NULL
         OR (new_row -> 'accepted_by') IS NOT DISTINCT FROM 'null'::jsonb THEN
        RAISE EXCEPTION 'acceptance fields must be written together'
          USING ERRCODE = '42501';
      END IF;
    END IF;
  END IF;

  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS ash_harness_finished_run_guard ON runs;
CREATE TRIGGER ash_harness_finished_run_guard
  BEFORE UPDATE OR DELETE ON runs
  FOR EACH ROW EXECUTE FUNCTION ash_harness_finished_run_guard();

CREATE OR REPLACE FUNCTION ash_harness_append_only_guard()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  RAISE EXCEPTION '% rows are append-only; % refused', TG_TABLE_NAME, TG_OP
    USING ERRCODE = '42501';
END;
$$;

DROP TRIGGER IF EXISTS ash_harness_append_only_guard ON evidence;
CREATE TRIGGER ash_harness_append_only_guard
  BEFORE UPDATE OR DELETE ON evidence
  FOR EACH ROW EXECUTE FUNCTION ash_harness_append_only_guard();

DROP TRIGGER IF EXISTS ash_harness_append_only_guard ON drive_acceptances;
CREATE TRIGGER ash_harness_append_only_guard
  BEFORE UPDATE OR DELETE ON drive_acceptances
  FOR EACH ROW EXECUTE FUNCTION ash_harness_append_only_guard();

DROP TRIGGER IF EXISTS ash_harness_append_only_guard ON drive_landings;
CREATE TRIGGER ash_harness_append_only_guard
  BEFORE UPDATE OR DELETE ON drive_landings
  FOR EACH ROW EXECUTE FUNCTION ash_harness_append_only_guard();
