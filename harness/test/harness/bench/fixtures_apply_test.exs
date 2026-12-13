defmodule Harness.Bench.FixturesApplyTest do
  @moduledoc """
  Every bench ticket's `setup:` fixture must apply to the committed tree.

  A fixture is a patch against source files; a later reformat or refactor of those files
  makes it stop applying, and the bench driver then records the ticket `env_blocked`
  ("fixture apply failed") in every arm — silently, draw after draw (h2/h6 after the
  12-11 format sweep). This test is the cheap guard: no model call, no
  database.

  It checks against the index (`git apply --cached --check`), i.e. HEAD's content, so it
  holds in a tree where a fixture is already applied uncommitted (the baseline-suite
  script's unhidden run). A bench worktree has the missions hidden and no git history:
  there it has nothing to check.

  Retired tickets (`tickets-retired/`) are guarded too: a retired fixture must still apply.
  """
  use ExUnit.Case, async: true

  @repo Path.expand("../../../..", __DIR__)
  @mission Path.join(@repo, "harness/missions/m1-ash-bench")

  defp fixtures do
    tickets()
    |> Enum.flat_map(fn ticket ->
      case Regex.run(~r/^setup:\s*(\S+)/m, File.read!(ticket)) do
        [_, rel] -> [{Path.basename(ticket, ".md"), Path.join(@mission, rel)}]
        nil -> []
      end
    end)
  end

  # The v3 replay tickets (h7-h14) are the ones a later refactor would break silently: each must
  # keep a fixture that applies, and a check script that exists. A fixture or `setup:` line that
  # goes missing would otherwise shrink the guard instead of failing it.
  test "every replay ticket (h1-h14) declares an applying fixture and an existing check; no fixture is orphaned" do
    if bench_present?() do
      declared = Map.new(fixtures())
      replay = for n <- 1..14, do: "h#{n}-"

      for prefix <- replay do
        assert Enum.any?(Map.keys(declared), &String.starts_with?(&1, prefix)),
               "no ticket #{prefix}... declares a setup: fixture"
      end

      for {ticket, patch} <- declared do
        assert File.exists?(patch), "#{ticket}: its setup: fixture #{patch} is missing"
      end

      patches =
        Path.join(@mission, "fixtures/*.patch")
        |> Path.wildcard()
        |> Enum.map(&Path.expand/1)
        |> MapSet.new()

      used = declared |> Map.values() |> Enum.map(&Path.expand/1) |> MapSet.new()

      assert MapSet.to_list(MapSet.difference(patches, used)) == [],
             "fixture patches no ticket declares"

      for ticket <- tickets() do
        case Regex.run(~r/^check:\s*(checks\/\S+)/m, File.read!(ticket)) do
          [_, rel] ->
            assert File.exists?(Path.join(@mission, rel)),
                   "#{Path.basename(ticket)}: check #{rel} is missing"

          nil ->
            :ok
        end
      end
    end
  end

  # Live tickets, and retired ones (`tickets-retired/`, kept with their fixture and check so the
  # evidence stays reproducible): all are guarded.
  defp tickets, do: Path.wildcard(Path.join(@mission, "tickets{,-retired}/*.md"))

  defp bench_present?, do: File.dir?(@mission) and File.exists?(Path.join(@repo, ".git"))

  test "every ticket fixture applies to the committed tree" do
    if File.dir?(@mission) and File.exists?(Path.join(@repo, ".git")) do
      list = fixtures()
      assert list != [], "no ticket declares a setup fixture: the ticket format changed"

      failures =
        for {ticket, patch} <- list,
            {out, status} =
              System.cmd("git", ["-C", @repo, "apply", "--cached", "--check", patch],
                stderr_to_stdout: true
              ),
            status != 0 do
          "#{ticket}: #{String.trim(out)}"
        end

      assert failures == [],
             "bench fixtures that no longer apply (regenerate them, keep the ticket's check):\n" <>
               Enum.join(failures, "\n")
    end
  end
end
