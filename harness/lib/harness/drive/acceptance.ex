# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.Acceptance do
  @moduledoc """
  The owner's signed acceptance of one run — the signature, the exact text it
  covers, and the fingerprint it verified against. One row per accepted run
  (`run_id` is unique): a second acceptance of the same run is refused by the
  vendor's `accept` action, and this row is what landing to the default branch
  requires and re-verifies against the tree it is about to carry.

  Written only when an acceptance carries a signature. An acceptance without
  one leaves no row, and landing to the default branch refuses: no signature,
  no landing.
  """

  require Ash.Query

  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("drive_acceptances")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:run_id, :uuid, allow_nil?: false, public?: true)

    # The accepted diff digest — the same digest the vendor's acceptance binds.
    attribute(:digest, :string, allow_nil?: false, public?: true)

    # The exact text the owner signed, and the SSH signature over it.
    attribute(:signed_text, :string, allow_nil?: false, public?: true)
    attribute(:signature, :string, allow_nil?: false, public?: true)

    # The fingerprint the harness verified the signature against, taken from
    # `ssh-keygen -Y verify`'s own answer.
    attribute(:key_fingerprint, :string, allow_nil?: false, public?: true)

    # What the signature binds: the target branch and the reviewed base commit.
    attribute(:target_branch, :string, allow_nil?: false, public?: true)
    attribute(:base_commit, :string, allow_nil?: false, public?: true)

    create_timestamp(:accepted_at)
  end

  actions do
    defaults([:read])

    create :record do
      primary?(true)

      accept([
        :run_id,
        :digest,
        :signed_text,
        :signature,
        :key_fingerprint,
        :target_branch,
        :base_commit
      ])
    end
  end

  identities do
    identity(:unique_run, [:run_id])
  end

  @doc "The signed acceptance of `run_id`, or nil when the acceptance carried no signature."
  @spec for_run(String.t()) :: Ash.Resource.record() | nil
  def for_run(run_id) do
    __MODULE__
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.read_one!(authorize?: false)
  end
end
