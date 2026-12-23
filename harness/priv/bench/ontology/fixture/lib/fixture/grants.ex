defmodule Fixture.Grants do
  @moduledoc """
  The grading step's grants, as rows of the grant model.

  `provision_asker/1` gives the asker role a `:read` privilege at `:global` depth on every
  type that is not a landing type (`Fixture.Types.asker_types/0`), and nothing on a
  landing type. The builder of a model writes no grant for the asker: the grant is the
  grading step's, written as its system actor.

  Nothing here forbids: a type the asker holds no grant on is unreachable because no
  grant reaches it.
  """

  alias Fixture.Security

  require Ash.Query

  @asker_role "asker"

  @doc "The name of the role the asker holds."
  @spec asker_role() :: String.t()
  def asker_role, do: @asker_role

  @doc """
  A new tenant: an organization id and its root business unit. Returns
  `%{organization_id: id, business_unit_id: id}`.
  """
  @spec bootstrap_tenant() :: %{organization_id: Ash.UUID.t(), business_unit_id: Ash.UUID.t()}
  def bootstrap_tenant do
    organization_id = Ash.UUID.generate()

    unit =
      Security.create_business_unit!(
        %{name: "root", path: "root.", organization_id: organization_id},
        actor: system()
      )

    %{organization_id: organization_id, business_unit_id: unit.id}
  end

  @doc """
  Gives the asker role, in `tenant`, a read at `:global` depth on every asker type.
  Returns the role and the types it was granted. Running it twice adds no second row.
  """
  @spec provision_asker(Ash.UUID.t()) :: %{role: struct(), granted: [module()]}
  def provision_asker(tenant) do
    role = role(tenant)
    types = Fixture.Types.asker_types()

    for type <- types do
      Security.grant_privilege!(
        %{role_id: role.id, privilege_id: privilege(type, :read).id, depth: :global},
        actor: system(),
        tenant: tenant
      )
    end

    %{role: role, granted: types}
  end

  @doc """
  A person in `tenant` holding the asker role, with their actor context attached: the
  context is read once, here, from the grant rows, and every policy check after this
  reads it without a query.
  """
  @spec asker(%{organization_id: Ash.UUID.t(), business_unit_id: Ash.UUID.t()}) ::
          Fixture.Person.t()
  def asker(%{organization_id: tenant} = place) do
    person = person(place)

    Security.assign_role!(%{user_id: person.id, role_id: role(tenant).id},
      actor: system(),
      tenant: tenant
    )

    attach(person, tenant)
  end

  @doc "The root business unit of `tenant` (path `root.`), or nil."
  @spec root_unit(Ash.UUID.t()) :: struct() | nil
  def root_unit(tenant) do
    Fixture.Security.BusinessUnit
    |> Ash.Query.filter(organization_id == ^tenant and path == "root.")
    |> Ash.read_one!(actor: system())
  end

  @doc "A person in `tenant` with no role at all, with their (empty) context attached."
  @spec stranger(%{organization_id: Ash.UUID.t(), business_unit_id: Ash.UUID.t()}) ::
          Fixture.Person.t()
  def stranger(%{organization_id: tenant} = place), do: place |> person() |> attach(tenant)

  @doc "`person` with a freshly built actor context attached."
  @spec attach(Fixture.Person.t(), Ash.UUID.t()) :: Fixture.Person.t()
  def attach(person, tenant) do
    context = Fixture.Security.ActorContext.build(person, tenant: tenant)
    Fixture.Security.ActorContext.attach(person, context)
  end

  defp person(%{organization_id: tenant, business_unit_id: unit}) do
    %Fixture.Person{
      id: Ash.UUID.generate(),
      owning_business_unit_id: unit,
      organization_id: tenant
    }
  end

  defp system, do: Fixture.SystemActor.grading()

  defp role(tenant) do
    case Security.find_role!(@asker_role, actor: system(), tenant: tenant) do
      nil -> Security.create_role!(@asker_role, actor: system(), tenant: tenant)
      role -> role
    end
  end

  defp privilege(type, verb) do
    name = inspect(type)

    case Security.find_privilege!(name, verb, actor: system()) do
      nil ->
        Security.create_privilege!(
          %{resource_name: name, access_right: verb, name: "prv#{verb}#{name}"},
          actor: system()
        )

      privilege ->
        privilege
    end
  end
end
