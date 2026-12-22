defmodule Fixture.Security.RolePrivilege do
  @moduledoc """
  A privilege a role grants, at a depth. A role reaches a row when any of its role
  privileges does: grants only add.
  """
  use Fixture.Resource,
    domain: Fixture.Security,
    ownership: :none,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("role_privileges")
    repo(Fixture.Repo)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:role_id, :uuid, allow_nil?: false, public?: true)
    attribute(:depth, AshPlatform.Security.Types.PrivilegeDepth, allow_nil?: false, public?: true)
  end

  relationships do
    belongs_to(:privilege, Fixture.Security.Privilege, allow_nil?: false, public?: true)
  end

  identities do
    identity(:once_per_role, [:role_id, :privilege_id])
  end

  actions do
    defaults([:read])

    create :grant do
      primary?(true)
      accept([:role_id, :depth, :privilege_id])
      upsert?(true)
      upsert_identity(:once_per_role)
      upsert_fields([:depth])
      validate(AshPlatform.Security.Validations.DepthLegalForPrivilege)
    end
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)

    action(:grant,
      kind: :edit,
      destructive?: false,
      open_world?: false,
      changes_access?: true,
      intent: :execute
    )
  end
end
