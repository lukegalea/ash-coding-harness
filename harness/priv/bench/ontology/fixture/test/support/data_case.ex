defmodule Fixture.DataCase do
  @moduledoc """
  A test with its own sandboxed transaction on the fixture's database, a fresh tenant,
  and sample data landed and projected into it.
  """
  use ExUnit.CaseTemplate

  using do
    quote do
      import Fixture.DataCase
      alias Fixture.ProbeLog
    end
  end

  setup tags do
    pid = Ecto.Adapters.SQL.Sandbox.start_owner!(Fixture.Repo, shared: not tags[:async])
    on_exit(fn -> Ecto.Adapters.SQL.Sandbox.stop_owner(pid) end)

    place = Fixture.Grants.bootstrap_tenant()

    seeded =
      Fixture.Seed.load(place.organization_id,
        tools: Map.get(tags, :tools, 40),
        loans: Map.get(tags, :loans, 400)
      )

    %{place: place, tenant: place.organization_id, seeded: seeded}
  end

  @doc "The grading step's actor, for reading the answers a test checks against."
  def system, do: Fixture.SystemActor.grading()

  @doc "The asker, with its grant provisioned, its toolset and its tool context."
  def asker_in(place) do
    Fixture.Grants.provision_asker(place.organization_id)
    asker = Fixture.Grants.asker(place)

    toolset =
      AshAsker.Toolset.toolset(asker, place.organization_id, Fixture.Types.question_types())

    %{
      asker: asker,
      toolset: toolset,
      context: AshAsker.Toolset.context(asker, place.organization_id)
    }
  end

  @doc """
  Calls the offered tool `name` as the tool loop would: through the callback the
  toolset hands the loop. Returns `{:ok, decoded}` or `{:error, text}`.
  """
  def call(toolset, context, name, arguments) do
    case Enum.find(toolset.extra_tools, fn {tool, _callback} -> tool.name == name end) do
      nil -> {:error, :not_offered}
      {_tool, callback} -> decode(callback.(arguments, context))
    end
  end

  @doc "Decodes a tool's `{:ok, text}` result; an error stays text."
  def decode({:ok, text}), do: {:ok, Jason.decode!(text)}
  def decode({:error, text}), do: {:error, text}
end
