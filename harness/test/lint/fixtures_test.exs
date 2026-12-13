defmodule Harness.Lint.PatchScan do
  @moduledoc """
  A structural check of a unified diff, without `git`: each hunk header's counts must equal what its
  body holds, nothing may follow a finished hunk but the next header, and a hunk may not stop short.
  `git apply` finds the same defects (as "corrupt patch"), but only in a tree with a git directory; the
  bench's worktrees have none, and r1's header said 24 lines for a 25-line body.
  """

  @hunk ~r/^@@ -(\d+)(?:,(\d+))? \+(\d+)(?:,(\d+))? @@/

  @doc "`[]` when the patch is sound, else the problems as strings with their line numbers."
  @spec problems(String.t()) :: [String.t()]
  def problems(patch) do
    lines = patch |> String.split("\n") |> drop_final_blank() |> Enum.with_index(1)

    {state, acc} =
      Enum.reduce(lines, {:outside, []}, fn {line, no}, {state, acc} ->
        consume(line, no, state, acc)
      end)

    acc =
      case state do
        {:hunk, o, n, at} when o != 0 or n != 0 ->
          [
            "line #{at}: the hunk header promises #{o} more old and #{n} more new line(s) than the body holds"
            | acc
          ]

        _ ->
          acc
      end

    Enum.reverse(acc)
  end

  @doc "The files a patch edits, `a/` side only (a new file's `/dev/null` is left out)."
  @spec targets(String.t()) :: [String.t()]
  def targets(patch) do
    for line <- String.split(patch, "\n"),
        [_, path] <- [Regex.run(~r{^--- a/(.+)$}, line)],
        do: path
  end

  defp drop_final_blank(lines),
    do: if(List.last(lines) == "", do: Enum.drop(lines, -1), else: lines)

  # state: :outside (file headers) | {:hunk, old_left, new_left, header_line} | :after_hunk
  defp consume(line, no, {:hunk, 0, 0, _at}, acc), do: consume(line, no, :after_hunk, acc)

  defp consume(line, no, {:hunk, o, n, at}, acc) do
    cond do
      String.starts_with?(line, "\\") ->
        {{:hunk, o, n, at}, acc}

      line == "" or String.starts_with?(line, " ") ->
        counted(o - 1, n - 1, at, no, acc)

      String.starts_with?(line, "-") ->
        counted(o - 1, n, at, no, acc)

      String.starts_with?(line, "+") ->
        counted(o, n - 1, at, no, acc)

      true ->
        consume(line, no, :outside, [
          "line #{no}: the hunk from line #{at} ends early (#{o} old / #{n} new line(s) missing)"
          | acc
        ])
    end
  end

  defp consume(line, no, state, acc) when state in [:outside, :after_hunk] do
    case Regex.run(@hunk, line) do
      [_ | parts] ->
        {{:hunk, count(parts, 1), count(parts, 3), no}, acc}

      nil ->
        if state == :after_hunk and body_line?(line) do
          {state,
           [
             "line #{no}: #{inspect(String.slice(line, 0, 40))} follows a complete hunk (a header count is too small)"
             | acc
           ]}
        else
          {state, acc}
        end
    end
  end

  defp counted(o, n, at, no, acc) when o < 0 or n < 0,
    do:
      {:after_hunk,
       ["line #{no}: the hunk from line #{at} has more lines than its header counts" | acc]}

  defp counted(o, n, at, _no, acc), do: {{:hunk, o, n, at}, acc}

  # `@@ -a,b +c,d @@`: an omitted count means 1. `parts` is [old_start, old_len, new_start, new_len]
  # (trailing groups that did not match are absent, middle ones are "").
  defp count(parts, index) do
    case Enum.at(parts, index) do
      nil -> 1
      "" -> 1
      text -> String.to_integer(text)
    end
  end

  # Outside a hunk only headers are legal; `---`/`+++` are a file's header lines.
  defp body_line?(line) do
    cond do
      String.starts_with?(line, "+++") or String.starts_with?(line, "---") -> false
      true -> String.starts_with?(line, ["+", "-", " "])
    end
  end
end

defmodule Harness.Lint.FixturesTest do
  @moduledoc """
  The artefacts derived from the source tree are guarded as a class (docs/design/test-suite/lint.md).

  A format sweep reflowed many files and three bench fixtures stopped applying (h2, h6, r1; r1 also
  had a header that miscounted its body): three cloud draws ran with two of eleven cells `env_blocked`.
  `Harness.Bench.FixturesApplyTest` guards the patches the tickets declare, applied to the committed tree.
  This module guards what is left out of that:

    * every patch under `missions/` (declared or not) is structurally sound, names files that exist, and
      applies to the committed tree;
    * every `setup:` and `check:` a ticket names resolves to a file, and no patch is left unreferenced (a
      patch moved or renamed breaks its ticket silently, in every arm of the next draw);
    * every JSON fixture under `test/fixtures` decodes, has the keys its replay test reads, is read by a
      test, and every fixture a test names exists.

  The patch scanner has a seeded broken patch for each defect it names. The patch checks need the bench
  mission and are excluded where it is hidden (`:needs_bench_dir`, test_helper.exs), like the rest of
  the bench's own tests.
  """
  use ExUnit.Case, async: true

  @moduletag :lint

  alias Harness.Lint.PatchScan

  @harness Path.expand("../..", __DIR__)
  @repo Path.expand("..", @harness)
  @missions Path.join(@harness, "missions")
  @fixtures Path.join(@harness, "test/fixtures")

  @good_patch """
  diff --git a/lib/a.ex b/lib/a.ex
  index 1111111..2222222 100644
  --- a/lib/a.ex
  +++ b/lib/a.ex
  @@ -1,3 +1,3 @@
   one
  -two
  +TWO
   three
  """

  describe "the patch scanner finds each defect it names" do
    test "a sound patch, one with an omitted count, and one with a no-newline marker pass" do
      assert [] == PatchScan.problems(@good_patch)

      assert [] ==
               PatchScan.problems(
                 "--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n\\ No newline at end of file\n"
               )

      assert ["lib/a.ex"] == PatchScan.targets(@good_patch)
    end

    test "a header that promises one line fewer than the body holds (r1)" do
      broken = String.replace(@good_patch, "@@ -1,3 +1,3 @@", "@@ -1,2 +1,2 @@")
      assert [problem] = PatchScan.problems(broken)
      assert problem =~ "follows a complete hunk" or problem =~ "more lines than its header"
    end

    test "a header that promises more than the body holds" do
      broken = String.replace(@good_patch, "@@ -1,3 +1,3 @@", "@@ -1,4 +1,4 @@")
      assert [problem | _] = PatchScan.problems(broken)
      assert problem =~ "promises" or problem =~ "ends early"
    end

    test "a body line left over after the last hunk" do
      assert [_ | _] = PatchScan.problems(@good_patch <> "+extra\n")
    end
  end

  describe "the bench's patches" do
    @describetag :needs_bench_dir

    defp patches, do: Path.wildcard(Path.join(@missions, "**/*.patch")) |> Enum.sort()

    test "there are patches to check (the glob found the fixtures)" do
      # A floor, not a count: it fails when the glob stops finding the shipped fixtures at all.
      assert length(patches()) >= 10, "found #{length(patches())} patches under missions/"
    end

    test "every patch is structurally sound: each hunk header counts its body" do
      problems =
        for path <- patches(),
            problem <- PatchScan.problems(File.read!(path)),
            do: "#{Path.relative_to(path, @repo)}: #{problem}"

      assert problems == []
    end

    test "every file a patch edits exists in the tree" do
      missing =
        for path <- patches(),
            target <- PatchScan.targets(File.read!(path)),
            not File.exists?(Path.join(@repo, target)),
            do: "#{Path.relative_to(path, @repo)} edits #{target}, which is not there"

      assert missing == [],
             "a moved or deleted source file strands its fixture:\n" <> Enum.join(missing, "\n")
    end

    test "every patch applies to the committed tree" do
      if File.exists?(Path.join(@repo, ".git")) do
        failures =
          for path <- patches(),
              {out, status} =
                System.cmd("git", ["-C", @repo, "apply", "--cached", "--check", path],
                  stderr_to_stdout: true
                ),
              status != 0,
              do: "#{Path.relative_to(path, @repo)}: #{String.trim(out)}"

        assert failures == [], "patches that no longer apply:\n" <> Enum.join(failures, "\n")
      end
    end

    test "every setup: and check: a ticket names exists, and every patch is named by a ticket" do
      tickets = Path.wildcard(Path.join(@missions, "*/tickets*/*.md"))
      assert length(tickets) >= 20, "found #{length(tickets)} tickets"

      references =
        for ticket <- tickets,
            [_, key, rel] <- Regex.scan(~r/^(setup|check):\s*(\S+)/m, File.read!(ticket)),
            # `check: suite` means "run the whole suite", not a file.
            rel != "suite",
            do: {ticket, key, Path.join(Path.dirname(Path.dirname(ticket)), rel) |> Path.expand()}

      for {ticket, key, target} <- references do
        assert File.exists?(target),
               "#{Path.basename(ticket)}: #{key}: #{Path.relative_to(target, @harness)} is gone"
      end

      named = for {_ticket, "setup", target} <- references, into: MapSet.new(), do: target

      orphans =
        for path <- patches(),
            not MapSet.member?(named, Path.expand(path)),
            do: Path.relative_to(path, @harness)

      assert orphans == [], "patches no ticket's `setup:` names: #{inspect(orphans)}"
    end
  end

  describe "the JSON fixtures" do
    @keys %{
      "apply_edit_replay.json" => ~w(id args expect),
      "run_refusals.json" => ~w(verb params),
      "stale_sibling_groups.json" => ~w(calls path run step)
    }

    test "each decodes to a non-empty list or map, and the known ones carry the keys their replay reads" do
      files =
        Path.wildcard(Path.join(@fixtures, "*.json")) |> Enum.map(&Path.basename/1) |> Enum.sort()

      assert Map.keys(@keys) -- files == [], "fixtures gone: #{inspect(Map.keys(@keys) -- files)}"

      for file <- files do
        decoded = @fixtures |> Path.join(file) |> File.read!() |> Jason.decode!()
        assert decoded not in [[], %{}], "#{file} is empty"

        # A new fixture needs only to decode; add its keys to @keys to guard its shape too.
        if keys = Map.get(@keys, file) do
          for {entry, index} <- Enum.with_index(decoded) do
            assert is_map(entry), "#{file}[#{index}] is not an object"
            missing = keys -- Map.keys(entry)
            assert missing == [], "#{file}[#{index}] lacks #{inspect(missing)}"
          end
        end
      end
    end

    test "each is read by a test, and every fixture a test names exists" do
      files =
        Path.wildcard(Path.join(@fixtures, "*.json")) |> Enum.map(&Path.basename/1) |> Enum.sort()

      sources =
        Path.wildcard(Path.join(@harness, "test/**/*_test.exs"))
        |> Enum.reject(&String.ends_with?(&1, "fixtures_test.exs"))
        |> Enum.map(&File.read!/1)

      named =
        for source <- sources,
            [_, file] <- Regex.scan(~r/"fixtures",\s*"([\w.-]+\.json)"/, source),
            uniq: true,
            do: file

      assert Enum.sort(named) == files,
             "the tests read #{inspect(Enum.sort(named))}, test/fixtures holds #{inspect(files)}"
    end
  end
end
