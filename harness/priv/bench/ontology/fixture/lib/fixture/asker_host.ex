defmodule Fixture.AskerHost do
  @moduledoc """
  The fixture as the first host of the shared asker (`AshAsker.Host`): its ontology source,
  its grant model, and the person the asker reads as. Everything the asker does itself
  (the run machinery, the toolset, the evidence re-run, the address form) is the package's.
  """
  @behaviour AshAsker.Host

  alias Fixture.{Grants, OntologySource, Person}

  @impl true
  def otp_app, do: :fixture

  @impl true
  def ontology_source, do: OntologySource

  @impl true
  def landing_kind, do: OntologySource.landing_kind()

  @impl true
  def place(tenant) do
    case Grants.root_unit(tenant) do
      nil -> {:error, "tenant #{tenant} has no root business unit"}
      unit -> {:ok, %{organization_id: tenant, business_unit_id: unit.id}}
    end
  end

  @impl true
  def provision_asker(tenant), do: Grants.provision_asker(tenant)

  @impl true
  def asker(place), do: Grants.asker(place)

  @impl true
  def actor_for(id, tenant) when is_binary(id),
    do: {:ok, Grants.attach(%Person{id: id, organization_id: tenant}, tenant)}

  @impl true
  def principal_of(%Person{id: id}) when is_binary(id), do: {:ok, id}
  def principal_of(_actor), do: :error

  @doc """
  A new tenant holding the sample data of `seed`, and the slice its addresses are under: what
  `mix fixture.ask` asks in when no `--tenant` is given (`AshAsker.Command.run/2`'s
  `:bootstrap`).
  """
  @spec bootstrap(pos_integer()) :: {:ok, %{tenant: String.t(), slice: String.t()}}
  def bootstrap(seed \\ 1) do
    place = Grants.bootstrap_tenant()
    Fixture.Seed.load(place.organization_id, seed: seed)
    {:ok, %{tenant: place.organization_id, slice: AshAsker.Address.seed_slice(seed)}}
  end
end
