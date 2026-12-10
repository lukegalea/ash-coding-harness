defmodule Harness.Repo.Migrations.ToolCalls do
  @moduledoc """
  P3 S2: the tool-call journal (Harness.ToolCall).
  Hand-written (same style as the P3 workspace migration) so it is
  deterministic; one row per tool call of a run.
  """
  use Ecto.Migration

  def up do
    create table(:tool_calls, primary_key: false, prefix: "public") do
      add(:id, :uuid, null: false, default: fragment("gen_random_uuid()"), primary_key: true)

      add(:run_id, :uuid)
      add(:seq, :integer)
      add(:tool, :text, null: false)
      add(:args, :text)
      add(:result, :text)
      add(:exit_code, :integer)
      add(:duration_ms, :integer)
      add(:recorded_at, :utc_datetime, null: false)
    end

    create(
      unique_index(:tool_calls, [:run_id, :seq],
        name: "tool_calls_run_seq_idx",
        prefix: "public"
      )
    )

    create(index(:tool_calls, [:run_id], name: "tool_calls_run_id_idx", prefix: "public"))
  end

  def down do
    drop(index(:tool_calls, name: "tool_calls_run_id_idx", prefix: "public"))
    drop(unique_index(:tool_calls, name: "tool_calls_run_seq_idx", prefix: "public"))
    drop(table(:tool_calls, prefix: "public"))
  end
end
