defmodule Harness.Repo.Migrations.MemoryRecords do
  @moduledoc """
  P4 memory: the `memory_records` table for `Harness.Memory.Record`
  (generated with `mix ash_postgres.generate_migrations`).

  The generator also emitted sections for `daemon_registries`, `tool_calls`,
  the `workspaces` worktree fields and the `missions.plan` type: those are P3
  snapshot drift (P3 hand-wrote its migrations and never stored the
  snapshots, so the generator re-created tables the P3 migrations already
  build). They were removed from this file; the corresponding snapshots were
  refreshed in the same run so future generations stay quiet.
  """

  use Ecto.Migration

  def up do
    create table(:memory_records, primary_key: false) do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)
      add(:scope, :text, null: false, default: "project")
      add(:record_type, :text, null: false)
      add(:claim, :text, null: false)
      add(:source_path, :text)
      add(:source_run_id, :uuid)
      add(:source_step_id, :uuid)
      add(:verification_status, :text, null: false, default: "proposed")
      add(:model_identity, :text)
      add(:embedding, :vector, size: 1024)
      add(:cited_digest, :text)
      add(:superseded_by, :uuid)
      add(:verified_at, :utc_datetime)
    end
  end

  def down do
    drop(table(:memory_records))
  end
end
