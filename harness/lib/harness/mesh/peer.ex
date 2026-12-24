defmodule Harness.Mesh.Peer do
  @moduledoc """
  A peer agent the harness talks to directly, in table `mesh_peers`.

  Static entries only: name, the peer's agent-card URL, the workspace the secret
  belongs to, and an optional lane note. No discovery — a peer is added by hand
  (`harness peers add`) or by a run through the same verbs. `last_seen_at` is
  the time of the peer's last successful round trip (a hello reply or a
  delivered send), which is how the hello round and the status verbs tell a
  live peer from a stale one.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("mesh_peers")
    repo(Harness.Repo)

    custom_indexes do
      index([:name], unique: true)
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:name, :string, allow_nil?: false, public?: true)
    attribute(:card_url, :string, allow_nil?: false, public?: true)
    attribute(:workspace, :string, public?: true)
    attribute(:lane, :string, public?: true)
    attribute(:last_seen_at, :utc_datetime_usec, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  identities do
    identity(:unique_name, [:name])
  end

  actions do
    defaults([:destroy])

    create :register do
      description("Add a peer, or update an existing one by name")
      accept([:name, :card_url, :workspace, :lane])
      upsert?(true)
      upsert_identity(:unique_name)
    end

    update :touch do
      description("Record a successful round trip")
      change(set_attribute(:last_seen_at, DateTime.utc_now()))
    end

    read :default do
      primary?(true)
    end
  end
end
