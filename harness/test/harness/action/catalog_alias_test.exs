defmodule Harness.Action.CatalogAliasTest do
  @moduledoc """
  The catalog's argument-alias layer, from the refusals the journals recorded.

  The local-model draw was refused 9 times in 64 `run` calls for a near-miss argument name, and
  every retry was correct. The census over every journaled `run` call (610, two journals) found the
  class: 88 `run_contract` refusals, 24 of them a single-valued rename the declaration can list
  without guessing (`fs.grep` `path` for `paths`, `fs.ls` `paths` for `path`, `git.log` `path` for
  `paths` and `limit` for `count`). Everything else stays refused with the teaching error.

  `test/fixtures/run_refusals.json` is a masked recording of the 86 distinct argument shapes of
  those refusals: identifiers and paths are replaced by neutral tokens, while the verbs, the error
  messages and the shapes are kept (the `count` field is how often each was recorded; long `code`
  strings are cut). Per shape it also says whether the shape passes the contract once the aliases
  are read; that label is worked out by hand from the declarations, not by running the layer.
  """

  use ExUnit.Case, async: true

  alias Harness.Action.Catalog
  alias Harness.Bench.CallLevel.Refusals

  @fixture Path.join([__DIR__, "..", "..", "fixtures", "run_refusals.json"])
  @external_resource @fixture
  @shapes @fixture |> File.read!() |> Jason.decode!()

  defp decl!(verb) do
    {:ok, decl} = Catalog.fetch(verb)
    decl
  end

  defp read(verb, params) do
    decl = decl!(verb)
    {params, applied} = Catalog.normalize(decl, params)
    {params, applied, Catalog.validate(decl, params)}
  end

  # -- the aliases the data justifies -------------------------------------------------

  test "fs.grep reads path as paths: a scalar becomes a one-element list, a list stays" do
    assert {%{"paths" => ["harness/lib"], "pattern" => "x"},
            [%{"from" => "path", "to" => "paths"}], {:ok, _}} =
             read("fs.grep", %{"path" => "harness/lib", "pattern" => "x"})

    assert {%{"paths" => ["a", "b"]}, [_], {:ok, _}} =
             read("fs.grep", %{"path" => ["a", "b"], "pattern" => "x"})
  end

  test "fs.ls reads paths as path only when it holds exactly one value" do
    assert {%{"path" => "harness/config"}, [%{"from" => "paths", "to" => "path"}],
            {:ok, %{"path" => "harness/config"}}} =
             read("fs.ls", %{"paths" => ["harness/config"]})

    # two directories are two calls; guessing which one was meant is not this layer's job
    assert {%{"paths" => ["a", "b"]}, [], {:error, message}} =
             read("fs.ls", %{"paths" => ["a", "b"]})

    assert message =~ ~s(fs.ls takes no "paths")
    assert message =~ ~s("paths" is read as "path" only when)
  end

  test "git.log reads path as paths and limit as count" do
    assert {%{"count" => 15}, [%{"from" => "limit", "to" => "count"}], {:ok, %{"count" => 15}}} =
             read("git.log", %{"limit" => 15})

    assert {%{"paths" => ["harness/lib/x.ex"], "count" => 8},
            [%{"from" => "path", "to" => "paths"}], {:ok, _}} =
             read("git.log", %{"count" => 8, "path" => "harness/lib/x.ex"})
  end

  test "an alias is not applied beside its canonical argument: two spellings are a contradiction" do
    assert {_, [], {:error, message}} =
             read("fs.grep", %{"path" => "a", "paths" => ["a"], "pattern" => "x"})

    assert message =~ ~s(takes no "path")

    assert {_, [], {:error, _}} = read("git.log", %{"limit" => 5, "count" => 5})
  end

  test "the renamed value meets every rule the canonical name does" do
    assert {_, [_], {:error, message}} = read("fs.ls", %{"paths" => ["../outside"]})
    assert message =~ ~s("..")

    assert {_, [_], {:error, message}} = read("git.log", %{"limit" => 500})
    assert message =~ "between 1 and 100"

    assert {_, [_], {:error, message}} =
             read("fs.grep", %{"path" => "src/*.ex", "pattern" => "x"})

    assert message =~ "no globs"
  end

  test "a value that does not convert without guessing is left alone and refused" do
    assert {%{"paths" => 5}, [], {:error, _}} = read("fs.ls", %{"paths" => 5})
    assert {%{"limit" => "15"}, [], {:error, _}} = read("git.log", %{"limit" => "15"})
    assert {%{"paths" => []}, [], {:error, _}} = read("fs.ls", %{"paths" => []})
  end

  # -- never across policy or effect arguments --------------------------------------------

  test "no effect-class verb declares an alias" do
    for {name, decl} <- Catalog.declarations(), decl.kind == :effect do
      assert decl.aliases == %{}, "#{name} is an effect verb and must declare no aliases"
    end
  end

  test "the recorded near-misses on effect verbs stay refused" do
    # fs.rm path (scope-gated), mix.test path/paths (scope-gated targets), mix.eval expr/file/env
    # (the effect argument itself), mix.migrate paths, mix.codegen paths: all refused as before
    for {verb, params} <- [
          {"fs.rm", %{"path" => "harness/probe.exs"}},
          {"mix.test", %{"path" => "test/harness/x_test.exs"}},
          {"mix.test", %{"paths" => ["harness/test/x_test.exs"]}},
          {"mix.eval", %{"expr" => "1 + 1"}},
          {"mix.eval", %{"code" => "1", "env" => "test"}},
          {"mix.migrate", %{"env" => "test", "paths" => ["harness"]}},
          {"mix.codegen", %{"paths" => ["harness/lib/x.ex"]}}
        ] do
      assert {^params, [], {:error, message}} = read(verb, params)
      assert message =~ "takes no"
    end
  end

  test "an alias never reaches a different verb's argument" do
    # git.status has no paths argument and no alias for it: the recorded `paths` stays refused
    assert {_, [], {:error, message}} = read("git.status", %{"paths" => ["harness"]})
    assert message =~ ~s(takes no "paths")
  end

  test "verbs without aliases are untouched by normalize" do
    params = %{"mode" => "short", "extra" => 1}
    assert Catalog.normalize(decl!("git.status"), params) == {params, []}
    assert Catalog.normalize(decl!("git.status"), "not a map") == {"not a map", []}
  end

  # -- the recorded refusals -------------------------------------------------------------------

  test "the fixture holds the 88 recorded contract refusals" do
    assert Enum.sum(Enum.map(@shapes, & &1["count"])) == 88
  end

  for {%{"verb" => verb, "params" => params, "pass" => pass} = shape, i} <-
        Enum.with_index(@shapes) do
    @shape_verb verb
    @shape_params params
    @shape_pass pass

    test "recorded refusal ##{i} #{verb} #{Jason.encode!(params) |> String.slice(0, 80)} #{if pass, do: "passes now", else: "stays refused"} (#{shape["count"]}x)" do
      assert Refusals.now_ok?(@shape_verb, @shape_params) == @shape_pass
    end
  end

  test "24 of the 88 recorded refusals would now pass the contract on the first try" do
    passing = for %{"pass" => true, "count" => n} <- @shapes, do: n
    assert Enum.sum(passing) == 24
  end
end
