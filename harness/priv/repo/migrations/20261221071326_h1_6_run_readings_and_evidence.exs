defmodule Harness.Repo.Migrations.H16RunReadingsAndEvidence do
  @moduledoc """
  Updates resources based on their most recent snapshots, then moves the data.

  Generated with `mix ash_postgres.generate_migrations`; the `execute` after the `evidence` table
  is the data move (docs/design/2026-12-21-run-readings-and-evidence.md): each `mission.evidence`
  span becomes an evidence row, with the time it was written and the run's mission. A span whose
  `run_id` is not the id of a run is left out. The spans are not touched.
  """

  use Ecto.Migration

  def up do
    alter table(:agent_steps) do
      add(:created_on, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:modified_on, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create table(:evidence, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:run_id, :uuid, null: false)
      add(:mission_id, :uuid)
      add(:checks, {:array, :map}, null: false, default: [])
      add(:tree, :map)

      add(:recorded_at, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    create(index(:evidence, [:run_id]))

    create(index(:evidence, [:mission_id]))

    execute(&backfill_evidence/0, &no_op/0)

    alter table(:invocations) do
      add(:created_on, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:modified_on, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end

    alter table(:runs) do
      add(:created_on, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )

      add(:modified_on, :utc_datetime_usec,
        null: false,
        default: fragment("(now() AT TIME ZONE 'utc')")
      )
    end
  end

  def down do
    alter table(:runs) do
      remove(:modified_on)
      remove(:created_on)
    end

    alter table(:invocations) do
      remove(:modified_on)
      remove(:created_on)
    end

    drop_if_exists(index(:evidence, [:mission_id]))

    drop_if_exists(index(:evidence, [:run_id]))

    drop(table(:evidence))

    alter table(:agent_steps) do
      remove(:modified_on)
      remove(:created_on)
    end
  end

  defp backfill_evidence do
    %{rows: [[moved]]} =
      repo().query!("""
      WITH moved AS (
        INSERT INTO evidence (run_id, mission_id, checks, tree, recorded_at)
        SELECT r.id,
               r.mission_id,
               ARRAY(SELECT jsonb_array_elements(COALESCE(NULLIF(s.attributes -> 'checks', 'null'::jsonb), '[]'::jsonb))),
               NULLIF(s.attributes -> 'tree', 'null'::jsonb),
               to_timestamp(s.end_us / 1000000.0) AT TIME ZONE 'utc'
        FROM telemetry_spans s
        JOIN runs r ON r.id::text = s.attributes ->> 'run_id'
        WHERE s.name = 'mission.evidence'
        RETURNING 1
      )
      SELECT count(*) FROM moved
      """)

    %{rows: [[total]]} =
      repo().query!("SELECT count(*) FROM telemetry_spans WHERE name = 'mission.evidence'")

    IO.puts("evidence: #{moved} of #{total} mission.evidence spans became rows")
  end

  defp no_op, do: :ok
end
