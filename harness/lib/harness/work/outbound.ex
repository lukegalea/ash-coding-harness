defmodule Harness.Work.Outbound do
  @moduledoc """
  One write the harness made to a source system, recorded so the source's
  own notification of it can be recognised and not applied again.

  An adapter records a row when it writes (state, an assignment, a comment)
  and names the delivery. When the source's webhook arrives for that same
  thing, `Harness.Work.Land` compares the version it carries with the one
  recorded here: equal means the harness is hearing its own write back.

  A delivery key is unique, so an adapter that retries a write records one
  row, not two.
  """

  require Ash.Query

  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("work_outbound")
    repo(Harness.Repo)

    custom_indexes do
      index([:system, :project, :external_id])
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:item_id, :uuid, allow_nil?: false, public?: true)

    attribute(:system, :string, allow_nil?: false, public?: true, constraints: [max_length: 64])
    attribute(:project, :string, allow_nil?: false, public?: true, constraints: [max_length: 256])
    attribute(:external_id, :string, allow_nil?: false, public?: true)

    # What was written, in the adapter's own vocabulary: "state", "assign",
    # "comment".
    attribute(:operation, :string, allow_nil?: false, public?: true)

    attribute(:delivery_key, :string, allow_nil?: false, public?: true)

    # The source's version after the write, once read back. Until the
    # adapter reconciles, this is nil and an echo can only be recognised by
    # the adapter itself.
    attribute(:source_version, :string, public?: true)

    create_timestamp(:inserted_at, public?: true)
  end

  identities do
    identity(:one_delivery, [:delivery_key])
  end

  actions do
    defaults([:read])

    create :record do
      accept([:item_id, :system, :project, :external_id, :operation, :delivery_key])

      upsert?(true)
      upsert_identity(:one_delivery)
      upsert_fields([])
    end

    # The read-back after a write: the version the source now reports.
    update :reconcile do
      accept([:source_version])
    end
  end

  @doc """
  The most recent delivery to one thing in one system, or nil.
  """
  @spec latest(String.t(), String.t(), String.t()) :: t() | nil
  def latest(system, project, external_id) do
    __MODULE__
    |> Ash.Query.filter(system == ^system and project == ^project and external_id == ^external_id)
    |> Ash.Query.sort(inserted_at: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read!(authorize?: false)
    |> List.first()
  end
end
