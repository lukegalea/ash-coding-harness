defmodule Harness.Mesh.Memory do
  @moduledoc """
  Shared memory for the mesh, in table `mesh_memory`.

  A flat key-value store with the author recorded: one workspace's agents keep
  their standing context here (who is on what, who owes whom). Last write
  wins; the row keeps who wrote it and when, so a reader can tell a fresh
  claim from a stale one. Peers read and write it over the RPC surface
  (`MemoryGet` / `MemorySet`); the local verbs are the same actions.
  """
  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("mesh_memory")
    repo(Harness.Repo)

    custom_indexes do
      index([:key], unique: true)
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:key, :string, allow_nil?: false, public?: true)
    attribute(:value, :string, allow_nil?: false, public?: true)
    attribute(:author, :string, public?: true)

    create_timestamp(:inserted_at)
    update_timestamp(:updated_at)
  end

  identities do
    identity(:unique_key, [:key])
  end

  actions do
    create :put do
      description("Set a key, or overwrite it (last write wins)")
      accept([:key, :value, :author])
      upsert?(true)
      upsert_identity(:unique_key)
    end

    read :get do
      description("Read one key by exact match")

      argument(:key, :string, allow_nil?: false)

      filter(expr(key == ^arg(:key)))
    end

    read :default do
      primary?(true)
    end
  end
end
