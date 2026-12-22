defmodule Fixture.Security.TeamMembership do
  @moduledoc """
  A person's membership of a team.
  """
  use Fixture.Resource,
    domain: Fixture.Security,
    ownership: :none,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("team_memberships")
    repo(Fixture.Repo)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:user_id, :uuid, allow_nil?: false, public?: true)
    attribute(:team_id, :uuid, allow_nil?: false, public?: true)
  end

  actions do
    defaults([:read, create: [:user_id, :team_id]])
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
