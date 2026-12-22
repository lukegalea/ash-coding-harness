defmodule Fixture.Security.BusinessUnit do
  @moduledoc """
  A business unit. Not tenant-scoped: the actor context reads a unit to find its tenant.
  """
  use Fixture.Resource,
    domain: Fixture.Security,
    ownership: :none,
    tenant?: false,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("business_units")
    repo(Fixture.Repo)
  end

  attributes do
    uuid_primary_key(:id, writable?: true)
    attribute(:name, :string, public?: true)
    attribute(:path, :string, allow_nil?: false, public?: true)
    attribute(:organization_id, :uuid, allow_nil?: false, public?: true)
  end

  actions do
    defaults([:read, create: [:id, :name, :path, :organization_id]])
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)

    action(:create,
      kind: :edit,
      destructive?: false,
      open_world?: false,
      intent: :execute
    )
  end
end
