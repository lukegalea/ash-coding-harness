defmodule Harness.Drive.Landing do
  @moduledoc """
  One receipt of a landed change: what was accepted, what the landing branch
  now carries, and how the gate went.

  The design asks for a receipt per landing because the acceptance decision
  and the landing are two moments: what a person accepted is a commit in the
  run's checkout, what landed is a commit on the landing branch, and the gate
  ran between the two. One append-only row per landing attempt that moved the
  branch.
  """

  require Ash.Query

  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("drive_landings")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:run_id, :uuid, allow_nil?: false, public?: true)
    attribute(:accepted_commit, :string, allow_nil?: false, public?: true)
    attribute(:landed_commit, :string, allow_nil?: false, public?: true)
    attribute(:branch, :string, allow_nil?: false, public?: true)

    # Whether the task's own check ran (`:ran`) or the task declared none
    # (`:skipped`).
    attribute(:gate, :string, allow_nil?: false, public?: true)

    create_timestamp(:landed_at)
  end

  actions do
    defaults([:read])

    create :record do
      primary?(true)
      accept([:run_id, :accepted_commit, :landed_commit, :branch, :gate])
    end
  end

  @doc "The receipts of one run, newest first."
  @spec for_run(String.t()) :: [Ash.Resource.record()]
  def for_run(run_id) do
    __MODULE__
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(landed_at: :desc)
    |> Ash.read!(authorize?: false)
  end
end
