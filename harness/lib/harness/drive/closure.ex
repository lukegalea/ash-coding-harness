# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Drive.Closure do
  @moduledoc """
  A person's refusal of one run: why it was closed, who closed it and when.
  One row per run; a refused run keeps the vendor `cancelled` status and is
  distinguished from a plain cancel by this row (`outcome: "refused"`). The
  run stays in the record; the person can release its checkout afterwards.
  """

  require Ash.Query

  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("drive_closures")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:run_id, :uuid, allow_nil?: false, public?: true)
    attribute(:reason, :string, allow_nil?: false, public?: true)
    attribute(:actor_id, :string, allow_nil?: false, public?: true)
    attribute(:actor_type, :string, allow_nil?: false, public?: true)
    attribute(:outcome, :string, allow_nil?: false, default: "refused", public?: true)

    create_timestamp(:closed_at)
  end

  actions do
    defaults([:read])

    create :record do
      primary?(true)

      accept([:run_id, :reason, :actor_id, :actor_type, :outcome])
    end
  end

  identities do
    identity(:unique_run, [:run_id])
  end

  @doc "The closure row of `run_id`, or nil when the run was not closed."
  @spec for_run(String.t()) :: Ash.Resource.record() | nil
  def for_run(run_id) do
    __MODULE__
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.read_one!(authorize?: false)
  end
end
