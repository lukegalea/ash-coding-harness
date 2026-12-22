defmodule Fixture.Security.Privilege do
  @moduledoc """
  One verb on one resource: the unit a role grants. Shared by every tenant.
  """
  use Fixture.Resource,
    domain: Fixture.Security,
    ownership: :none,
    tenant?: false,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("privileges")
    repo(Fixture.Repo)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:resource_name, :string, allow_nil?: false, public?: true)

    attribute(:access_right, AshPlatform.Security.Types.AccessRightType,
      allow_nil?: false,
      public?: true
    )

    attribute(:name, :string, public?: true)
    attribute(:can_be_basic, :boolean, default: true, public?: true)
    attribute(:can_be_local, :boolean, default: true, public?: true)
    attribute(:can_be_deep, :boolean, default: true, public?: true)
    attribute(:can_be_global, :boolean, default: true, public?: true)
  end

  identities do
    identity(:verb_on_resource, [:resource_name, :access_right])
  end

  actions do
    defaults([
      :read,
      create: [
        :resource_name,
        :access_right,
        :name,
        :can_be_basic,
        :can_be_local,
        :can_be_deep,
        :can_be_global
      ]
    ])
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
