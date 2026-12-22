defmodule Fixture.Security.ActorContext do
  @moduledoc """
  What a person may do, read once from the grant rows and attached to the actor
  (`AshPlatform.Security.ActorContext`). Policy checks read it and never query.
  """
  use AshPlatform.Security.ActorContext,
    business_unit: Fixture.Security.BusinessUnit,
    team_membership: Fixture.Security.TeamMembership,
    user_role: Fixture.Security.UserRole,
    team_role: Fixture.Security.TeamRole,
    role_privilege: Fixture.Security.RolePrivilege,
    access_grant: Fixture.Security.AccessGrant
end
