defmodule Fixture.Security.UserRole do
  @moduledoc """
  A role a person holds directly.
  """
  use Fixture.Resource,
    domain: Fixture.Security,
    ownership: :none,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("user_roles")
    repo(Fixture.Repo)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:user_id, :uuid, allow_nil?: false, public?: true)
    attribute(:role_id, :uuid, allow_nil?: false, public?: true)
    attribute(:scoping_business_unit_id, :uuid, public?: true)
    attribute(:valid_until, :utc_datetime_usec, public?: true)
  end

  actions do
    defaults([:read, create: [:user_id, :role_id, :scoping_business_unit_id, :valid_until]])
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)

    action(:create,
      kind: :edit,
      destructive?: false,
      open_world?: false,
      changes_access?: true,
      intent: :execute
    )
  end
end
