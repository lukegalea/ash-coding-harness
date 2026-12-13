defmodule Harness.Tools.StaleSiblingReplayTest do
  @moduledoc """
  Masked recordings of same-turn sibling edits replayed through the kit.

  `test/fixtures/stale_sibling_groups.json` holds every group of `apply_edit`
  calls that one model turn sent for one file with ONE digest and in which at
  least one call was refused as stale: 15 groups, 45 calls, 26 stale refusals
  (16 of them are the ones the apply_edit failure census counted; `scripts/edit_census.py
  siblings` regenerates it). Each call is the arguments as the router saw them
  after the Ash cast. The recordings are masked: identifiers and text are
  replaced by neutral tokens, while the grouping, the outcomes and the order
  are kept. The journal keeps no file contents, so each group's file
  is rebuilt from the calls themselves: every distinct `old_text` once, in
  filler. The calls then go out at once, as the turn's jobs did, each with its
  own invocation key and the group's one digest.

  Before the change one of the 13 calls of the largest group landed per
  digest and the others were refused (or, racing, were reported `ok` and lost).
  Now every call of every group lands: the file ends with every replacement
  applied, one call met its digest and the rest report whom they followed.
  """

  use ExUnit.Case, async: true

  alias AshAgentTools.Kit
  alias Harness.Execution.Executor.InVm

  @fixture Path.join([__DIR__, "..", "..", "fixtures", "stale_sibling_groups.json"])
  @external_resource @fixture
  @groups @fixture |> File.read!() |> Jason.decode!()
  @run "5a1c6f00-0000-4000-8000-0000000000aa"

  test "the fixture is the 26 stale sibling refusals of the journals, 16 of them the census's" do
    calls = Enum.flat_map(@groups, & &1["calls"])

    assert length(@groups) == 15
    assert length(calls) == 45
    assert Enum.count(calls, &(&1["outcome"] == "stale")) == 26
    assert Enum.count(calls, & &1["census"]) == 16
  end

  # The file as the model read it: each target once, in filler.
  defp base(calls) do
    calls
    |> Enum.map(& &1["old_text"])
    |> Enum.uniq()
    |> Enum.sort_by(&String.length/1, :desc)
    |> Enum.reduce("", fn old, acc ->
      if String.contains?(acc, old), do: acc, else: acc <> "\n# ---\n" <> old <> "\n"
    end)
  end

  for {%{"run" => run, "step" => step, "path" => path, "calls" => calls}, i} <-
        Enum.with_index(@groups) do
    @group %{run: run, step: step, path: path, calls: calls}

    test "group #{i}: #{String.slice(run, -26, 26)} turn #{step}, #{length(calls)} calls on #{Path.basename(path)}" do
      %{path: path, calls: calls, step: step} = @group
      root = Harness.TestTmp.dir("stale_sibling")
      File.mkdir_p!(Path.dirname(Path.join(root, path)))
      on_exit(fn -> File.rm_rf!(root) end)

      text = base(calls)
      File.write!(Path.join(root, path), text)
      digest = Kit.digest(text)

      results =
        calls
        |> Enum.with_index()
        |> Task.async_stream(
          fn {c, n} ->
            InVm.execute(root, "apply_edit", %{
              "path" => path,
              "digest" => digest,
              "old_text" => c["old_text"],
              "new_text" => c["new_text"] || "",
              "__call" => "run:#{@run}:#{step}:call-#{n}"
            })
          end,
          max_concurrency: length(calls),
          ordered: false,
          timeout: 60_000
        )
        |> Enum.map(fn {:ok, r} -> r end)

      assert Enum.all?(results, &match?({:ok, _}, &1)), inspect(results, limit: 3)

      expected =
        Enum.reduce(calls, text, fn c, acc ->
          String.replace(acc, c["old_text"], c["new_text"] || "", global: false)
        end)

      assert File.read!(Path.join(root, path)) == expected

      followed = for {:ok, p} <- results, do: length(Map.get(p, :rebased_over, []))
      assert Enum.sort(followed) == Enum.to_list(0..(length(calls) - 1))
    end
  end
end
