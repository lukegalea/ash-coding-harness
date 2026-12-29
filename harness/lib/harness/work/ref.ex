defmodule Harness.Work.Ref do
  @moduledoc """
  One Item's identity in one source system.

  `(system, project, external_id)` names exactly one thing in one system:
  a Plane issue in a Plane project, a Linear issue in a Linear team. The
  same pair is unique the other way too — an Item is at most one thing per
  project per system — so two refs of one system pointing at one Item is a
  duplicate in that system, which is a steward's matter and not something
  the sync creates.

  `link` is a plain create on purpose. An upsert on the system's identity
  would silently move a ref from one Item to another; that is a
  re-identification, and `Harness.Work.Land` reports it as a conflict
  instead.
  """

  require Ash.Query

  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("work_refs")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:item_id, :uuid, allow_nil?: false, public?: true)

    attribute(:system, :string, allow_nil?: false, public?: true, constraints: [max_length: 64])

    # The source's own scope for the external id: a project key, a team, a
    # repository. An external id is unique only inside it.
    attribute(:project, :string, allow_nil?: false, public?: true, constraints: [max_length: 256])

    attribute(:external_id, :string, allow_nil?: false, public?: true)

    # The key people type: the Plane sequence id, the Jira key, the Linear
    # identifier.
    attribute(:external_key, :string, public?: true)
    attribute(:url, :string, public?: true)

    # The source's version last seen or written. This is what an echo is
    # recognised against.
    attribute(:last_version, :string, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  identities do
    identity(:one_ref_per_system_thing, [:system, :project, :external_id])
    identity(:one_thing_per_item_in_system, [:item_id, :system, :project])
  end

  actions do
    defaults([:read])

    create :link do
      accept([:item_id, :system, :project, :external_id, :external_key, :url])
    end

    update :touch do
      accept([:external_key, :url, :last_version])
    end
  end

  @doc """
  The Ref naming one thing in one system, or nil.

  A helper for callers that hold the three identity fields rather than an id.
  """
  @spec locate(system :: String.t(), project :: String.t(), external_id :: String.t()) ::
          t() | nil
  def locate(system, project, external_id) do
    __MODULE__
    |> Ash.Query.filter(system == ^system and project == ^project and external_id == ^external_id)
    |> Ash.read!(authorize?: false)
    |> List.first()
  end
end
