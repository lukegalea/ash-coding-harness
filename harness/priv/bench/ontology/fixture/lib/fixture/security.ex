defmodule Fixture.Security do
  @moduledoc "The grant model: business units, roles, privileges and who holds them."
  use Ash.Domain

  resources do
    resource Fixture.Security.BusinessUnit do
      define(:create_business_unit, action: :create)
    end

    resource Fixture.Security.Privilege do
      define(:create_privilege, action: :create)

      define(:find_privilege,
        action: :read,
        get_by: [:resource_name, :access_right],
        not_found_error?: false
      )
    end

    resource Fixture.Security.Role do
      define(:create_role, action: :create, args: [:name])
      define(:find_role, action: :read, get_by: [:name], not_found_error?: false)
    end

    resource Fixture.Security.RolePrivilege do
      define(:grant_privilege, action: :grant)
      define(:list_role_privileges, action: :read)
    end

    resource Fixture.Security.UserRole do
      define(:assign_role, action: :create)
    end

    resource(Fixture.Security.TeamRole)
    resource(Fixture.Security.TeamMembership)
    resource(Fixture.Security.AccessGrant)
  end
end
