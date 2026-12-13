defmodule Harness.Bench.CallLevel.RefusalsTest do
  @moduledoc """
  The refusal census over `run` journal rows: each class by its own text, and the replay of a
  refusal through the alias layer.
  """

  use ExUnit.Case, async: true

  alias Harness.Bench.CallLevel.Refusals

  defp row(verb, params, error) do
    %{
      args: Jason.encode!(%{"verb" => verb, "params" => params}),
      result: Jason.encode!(%{"ok" => false, "error" => error})
    }
  end

  defp executed(verb) do
    %{
      args: Jason.encode!(%{"verb" => verb, "params" => %{}}),
      result: Jason.encode!(%{"ok" => true, "result" => %{"verb" => verb, "exit_status" => 0}})
    }
  end

  test "each refusal lands in the class its text names" do
    rows = [
      row(
        "fs.grep",
        %{"path" => "lib", "pattern" => "x"},
        ~s(run_contract: fs.grep takes no "path" — its args: ...)
      ),
      row("fs.rm", %{"path" => "a.exs"}, ~s(run_contract: fs.rm takes no "path" — its args: ...)),
      row(
        "mix.eval",
        %{"code" => "1", "env" => "test"},
        ~s(run_contract: mix.eval takes no "env" — its args: ...)
      ),
      row(
        "git.log",
        %{"limit" => 15},
        ~s(run_contract: git.log takes no "limit" — its args: ...)
      ),
      row("mix.codegen", %{}, ~s(run_contract: mix.codegen needs "name" — the migration name.)),
      row(
        "mix.compile",
        %{},
        ~s(run_contract: unknown verb "mix.compile" — the catalog declares: ...)
      ),
      row(
        "fs.grep",
        %{"pattern" => "x", "paths" => ["a"], "after_context" => 120},
        "run_contract: fs.grep's \"after_context\" must be an integer between 1 and 50 (got 120)"
      ),
      row(
        "mix.format",
        %{"paths" => ["lib/x.ex"]},
        "run_contract: mix.format's \"paths\": \"lib/x.ex\": mix verbs run in the workspace's harness/ app — declare the path workspace-root-relative (under harness/)."
      ),
      row(
        "git.push",
        %{"refspec" => "main"},
        "run_contract: git.push is on the reserved lane — the catalog auto-approves no push."
      ),
      row("mix.eval", %{"code" => "x"}, "not_allowed: mix run -e is not on the allow-list"),
      executed("fs.ls")
    ]

    c = Refusals.census(rows)

    assert c.calls == 11
    assert c.refused == 10
    assert c.contract_refused == 9

    assert c.by_class == %{
             near_miss_name: 3,
             foreign_param: 1,
             missing_required: 1,
             unknown_verb: 1,
             wrong_type: 1,
             path_rule: 1,
             policy: 1,
             fence: 1
           }
  end

  test "near-miss means a real argument's singular or plural, or a declared alias; an effect verb's near-miss is still refused" do
    c =
      Refusals.census([
        row(
          "fs.grep",
          %{"path" => "lib", "pattern" => "x"},
          ~s(run_contract: fs.grep takes no "path" — ...)
        ),
        row("fs.rm", %{"path" => "a.exs"}, ~s(run_contract: fs.rm takes no "path" — ...)),
        row("mix.eval", %{"expr" => "1"}, ~s(run_contract: mix.eval takes no "expr" — ...))
      ])

    assert c.by_param == %{
             {"fs.grep", "path", :near_miss_name, true} => 1,
             {"fs.rm", "path", :near_miss_name, false} => 1,
             {"mix.eval", "expr", :foreign_param, false} => 1
           }

    assert c.now_ok == 1
  end

  test "a fence refusal is never counted as one the aliases fix" do
    c =
      Refusals.census([
        row("fs.ls", %{"path" => "."}, "shell_syntax: one plain command per call")
      ])

    assert c.by_class == %{fence: 1}
    assert c.now_ok == 0
  end

  test "the census text reports the first-try figure" do
    text =
      Refusals.census([
        row("fs.ls", %{"paths" => ["a"]}, ~s(run_contract: fs.ls takes no "paths" — ...))
      ])
      |> Refusals.format()

    assert text =~
             "1 refused of 1 run calls (1 run_contract); 1 would pass the contract first try now"

    assert text =~ ~s(fs.ls)
    assert text =~ "passes now"
  end
end
