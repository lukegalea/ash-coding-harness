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

    # The judging test at the base commit: `:red` (it failed there — it tests
    # the change), `:green` (it passed without the change — it proves nothing)
    # or `:skipped` (the task declared none).
    attribute(:base_gate, :string, allow_nil?: false, public?: true)

    # SHA-256 of the judging test command at land, as the bound digest.
    attribute(:test_digest, :string, public?: true)

    # The fingerprint of the key the owner signed the acceptance with, when the
    # landing is signature-verified (default-branch landings).
    attribute(:signature_fingerprint, :string, public?: true)

    # The base commit the landing rebased onto (a base that moved between
    # review and land), so the receipt records both bases.
    attribute(:rebased_onto, :string, public?: true)

    # Changed files the judging command names as paths, comma-separated: the
    # run editing its own judge is in the reviewed diff, and the receipt says
    # which files those are.
    attribute(:judged_files_changed, :string, public?: true)

    create_timestamp(:landed_at)
  end

  actions do
    # A receipt is written once and never edited: no update action exists.
    defaults([:read])

    create :record do
      primary?(true)

      accept([
        :run_id,
        :accepted_commit,
        :landed_commit,
        :branch,
        :gate,
        :base_gate,
        :test_digest,
        :signature_fingerprint,
        :rebased_onto,
        :judged_files_changed
      ])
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
