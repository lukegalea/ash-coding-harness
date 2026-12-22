defmodule Fixture.Security.Role do
  @moduledoc """
  A role: a name that role privileges and role assignments point at.
  """
  use Fixture.Resource,
    domain: Fixture.Security,
    ownership: :none,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("roles")
    repo(Fixture.Repo)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:name, :string, allow_nil?: false, public?: true)
  end

  identities do
    identity(:name, [:name])
  end

  actions do
    defaults([:read, create: [:name]])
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
