defmodule Harness.Repo.Migrations.LoopCompactions do
  @moduledoc """
  The host record behind context compaction: append-only summaries, each
  bound to the covered block by its digest. The vendor journal keeps the
  covered text; this table is what a projection reads back.
  """

  use Ecto.Migration

  def change do
    create table(:harness_loop_compactions, primary_key: false) do
      add(:id, :uuid, primary_key: true, default: fragment("gen_random_uuid()"))
      add(:run_id, :uuid, null: false)
      add(:boundary, :integer, null: false)
      add(:covered, :integer, null: false)
      add(:watermark, :float, null: false)
      add(:span_digest, :text, null: false)
      add(:summary, :text, null: false)

      timestamps(type: :utc_datetime_usec)
    end

    create(index(:harness_loop_compactions, [:run_id, :boundary]))
  end
end
