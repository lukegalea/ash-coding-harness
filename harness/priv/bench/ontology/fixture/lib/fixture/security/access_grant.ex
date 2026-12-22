defmodule Fixture.Security.AccessGrant do
  @moduledoc """
  One record shared with one principal.
  """
  use Fixture.Resource,
    domain: Fixture.Security,
    ownership: :none,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("access_grants")
    repo(Fixture.Repo)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:principal_id, :uuid, allow_nil?: false, public?: true)
    attribute(:resource_name, :string, allow_nil?: false, public?: true)
    attribute(:record_id, :uuid, allow_nil?: false, public?: true)
    attribute(:rights_mask, :integer, default: 0, public?: true)
    attribute(:inherited_rights_mask, :integer, default: 0, public?: true)
  end

  actions do
    defaults([:read, create: [:principal_id, :resource_name, :record_id, :rights_mask]])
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
