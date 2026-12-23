defmodule Fixture.FixtureTest do
  @moduledoc """
  The fixture itself: three question types, one of them a landing type keyed by the
  source's own keys; an effects declaration on every action; every modelled row citing
  the landed row it was projected from.
  """
  use Fixture.DataCase, async: false

  alias Fixture.{Landing, Library, Types}

  test "there are three question types: one landing type and two modelled types" do
    assert length(Types.question_types()) == 3
    assert [landing] = Types.landing_types()
    assert length(Types.asker_types()) == 2
    refute landing in Types.asker_types()

    keys =
      landing
      |> Ash.Resource.Info.identities()
      |> Enum.map(& &1.keys)

    assert [:source, :stream, :external_id, :region] in keys
  end

  # The grading machinery (`AshAsker.Execution`: agent versions, runs, steps, invocations)
  # is never offered to the asker as a tool, so its actions declare nothing. That holds
  # only while no question is about it and the overlay names none of its types, which
  # the next test checks, so the skip below cannot outlive its reason.
  test "the grading machinery is no question's type and the overlay names none of it" do
    refute AshAsker.Execution in Application.fetch_env!(:fixture, :question_domains)

    machinery = MapSet.new(Ash.Domain.Info.resources(AshAsker.Execution), &inspect/1)
    document = AshAsker.Overlay.regenerate()

    named =
      for %{"module" => module} <- document["resources"],
          MapSet.member?(machinery, module),
          do: module

    offered =
      for %{"target" => target} <- AshAsker.Overlay.toolset(document),
          module <- machinery,
          String.starts_with?(target, module <> "."),
          do: target

    assert named == []
    assert offered == []
  end

  test "every action of every resource declares what it does" do
    undeclared =
      for domain <- Application.fetch_env!(:fixture, :ash_domains),
          domain != AshAsker.Execution,
          resource <- Ash.Domain.Info.resources(domain),
          action <- Ash.Resource.Info.actions(resource),
          not AshAgent.Effects.Info.declared?(resource, action.name),
          do: {resource, action.name}

    assert undeclared == []
  end

  test "every modelled row cites a landed row, by the landed row's source key", %{
    tenant: tenant,
    seeded: seeded
  } do
    landed =
      Landing.list_source_records!(actor: system(), tenant: tenant, load: [:source_key])

    assert length(landed) == seeded.landed
    keys = MapSet.new(landed, & &1.source_key)

    for row <-
          Library.list_tools!(actor: system(), tenant: tenant) ++
            Library.list_loans!(actor: system(), tenant: tenant) do
      assert [%{"source_record_id" => key, "projector" => _, "source" => _}] = row.origins
      assert MapSet.member?(keys, key), "#{key} is not a landed row"
    end
  end

  test "the same seed lands the same rows" do
    one = Fixture.Grants.bootstrap_tenant().organization_id
    two = Fixture.Grants.bootstrap_tenant().organization_id
    Fixture.Seed.load(one, tools: 5, loans: 20, seed: 3)
    Fixture.Seed.load(two, tools: 5, loans: 20, seed: 3)

    payloads = fn tenant ->
      [actor: system(), tenant: tenant]
      |> Landing.list_source_records!()
      |> Enum.map(&{&1.stream, &1.external_id, &1.payload})
      |> Enum.sort()
    end

    assert payloads.(one) == payloads.(two)
  end

  test "the code that grants and builds the asker's tools names no type of the model" do
    for file <- ~w(lib/fixture/asker_host.ex lib/fixture/types.ex lib/fixture/grants.ex) do
      source = File.read!(file)
      refute source =~ ~r/Fixture\.(Library|Landing)\b/, "#{file} names a model type"
    end
  end

  test "this VM loads the fixture and no harness module" do
    harness =
      for {module, _file} <- :code.all_loaded(),
          String.starts_with?(Atom.to_string(module), "Elixir.Harness."),
          do: module

    assert harness == []
    assert Code.ensure_loaded?(Fixture.Library.Tool)
  end
end
