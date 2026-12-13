defmodule Harness.Engine.ConcurrentEditsTest do
  @moduledoc """
  Engine layer, the lost update, on the real `execute` queue.

  The sibling `apply_edit` calls of one model turn are separate invocations, each its own `execute` job (16
  workers), fetched in one batch and started together. Each reads the file, checks the digest and writes it;
  with no lock between the check and the write two of them pass the guard with the same digest, both report
  `ok`, and one write wins (journal: five `ok` results from one digest, one survivor, in a single turn).
  `Harness.Edit.PathLedger` serialises them and `Harness.Edit.Rebase` lets each later sibling follow those
  already applied.

  The oracle is the lost update itself, not a symptom: for every turn of K edits of K distinct lines, all
  carrying the digest of the one read, (1) the file ends with ALL K edits, (2) the K journaled results are all
  `ok`, (3) they say who they followed: `rebased_over` lengths are exactly 0, 1, ... K-1, so no two results
  claim the same input digest, and (4) the run's rows hold every invariant. The file is large (about 0.8 MB)
  so a read-check-write is milliseconds, not microseconds, and the overlap is not left to luck.
  """
  use Harness.EngineCase, async: false

  @moduletag :engine
  @turns [{6, 5}, {3, 3}]
  @filler_lines 40_000

  defp text(k) do
    lines = for i <- 1..k, do: "line_#{i} = 1\n"

    filler =
      for i <- 1..@filler_lines,
          do: "# filler #{String.pad_leading("#{i}", 6, "0")} of the file\n"

    IO.iodata_to_binary(lines ++ filler)
  end

  defp edit(id, digest, i),
    do:
      {id, "apply_edit",
       %{
         "input" => %{
           "path" => "n.txt",
           "digest" => digest,
           "old_text" => "line_#{i} = 1",
           "new_text" => "line_#{i} = 2"
         }
       }}

  for {k, repeat} <- @turns do
    test "#{k} sibling edits of one file, #{repeat} runs: every ok edit survives and names its siblings" do
      k = unquote(k)
      original = text(k)
      digest = AshAgentTools.Kit.digest(original)
      fx = fixture!(%{"n.txt" => original}, ["Harness.ToolCall.kit_apply_edit"])

      for round <- 1..unquote(repeat) do
        File.write!(Path.join(fx.root, "n.txt"), original)
        edits = for i <- 1..k, do: edit("call_#{i}", digest, i)

        run =
          start_run!(
            fx,
            [{:tools, edits}, {:text, "SYNTHETIC: done"}],
            "SYNTHETIC: edit #{round}"
          )

        run = await_terminal!(run)
        assert run.status == :completed

        expected = String.replace(original, ~r/^line_(\d+) = 1$/m, "line_\\1 = 2")
        landed = for i <- 1..k, File.read!(Path.join(fx.root, "n.txt")) =~ "line_#{i} = 2", do: i

        assert File.read!(Path.join(fx.root, "n.txt")) == expected,
               "round #{round}: only edits #{inspect(landed)} of 1..#{k} are in the file (a lost update)\n" <>
                 report(run.id)

        results = journaled_results(run)
        assert length(results) == k
        assert Enum.all?(results, & &1["ok"]), inspect(results, limit: 3)

        followed = results |> Enum.map(&length(&1["result"]["rebased_over"] || [])) |> Enum.sort()

        assert followed == Enum.to_list(0..(k - 1)),
               "round #{round}: #{inspect(followed)}: results that followed no sibling are edits that were " <>
                 "accepted from the same digest at once"

        assert_invariants!(run)
      end
    end
  end

  defp journaled_results(run) do
    %{rows: rows} =
      Harness.Repo.query!(
        "SELECT result FROM tool_calls WHERE run_id = $1 AND tool = 'apply_edit'",
        [Ecto.UUID.dump!(run.id)]
      )

    for [text] <- rows, do: Jason.decode!(text)
  end
end
