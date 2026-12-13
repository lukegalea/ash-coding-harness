Code.require_file("../support/properties.exs", __DIR__)

defmodule Harness.Edit.PathLedgerProperties do
  @moduledoc """
  The per-path lock and the per-run ledger, under generated load: the
  concurrent version of the digest guard's claim (docs/design/test-suite/properties.md).

  The tool calls of one model turn run as concurrent jobs, every one carrying the digest of the one read the
  model had. The property drives a real workspace through the real kit (`Harness.Execution.Executor.InVm`, so
  `Harness.Tools.Kit`, `Harness.Edit.PathLedger`, `Harness.Edit.Rebase`, the mechanisms and the file system),
  one task per call, all released by one message so they overlap as the turn's jobs did, and reads the file
  and the results afterwards:

    * **no lost update** - the file ends equal to the fold of the calls that reported `ok`: nothing an `ok` call
      wrote is missing, and nothing a refused call wrote is there. Before the lock two calls passed the guard
      from one digest, both reported `ok`, one write survived (f6 turn 54: five `ok`, one survivor).
    * **no digest accepted twice** - at most one `ok` call met the turn's digest on its own; every other one
      says whom it followed (`rebased_over`) and the digests they were applied to are all different.
    * **siblings all land** - with no foreign calls, every call of the group is `ok`, and the group followed one
      another link by link (call `k` followed `k` calls, for `k` in `0..n-1`).

  The generated inputs are fixed by the seed; the interleaving is the scheduler's. Every claim holds for every
  interleaving, so a red run is a defect, and "flaky" is not an available reading.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshAgentTools.Kit
  alias Harness.Edit.PathLedger
  alias Harness.Execution.Executor.InVm

  @run "5a1c6f00-0000-4000-8000-0000000000bb"
  @step 21

  defp plan(label, gate_runs), do: Harness.Properties.plan("PathLedger: " <> label, gate_runs)

  # --- generators ---------------------------------------------------------------------------------------

  defp token, do: StreamData.string(:alphanumeric, min_length: 1, max_length: 8)

  # `n` independent segments of one file: its text is `[S<i>:tok]`, the replacement `{N<i>:tok}` (or "", a
  # deletion).
  defp segments(opts) do
    min = Keyword.get(opts, :min, 2)
    new = StreamData.one_of([token(), token(), token(), StreamData.constant(nil)])

    gen all n <- StreamData.integer(min..8),
            toks <- StreamData.list_of(token(), length: n),
            news <- StreamData.list_of(new, length: n),
            fillers <- StreamData.list_of(token(), length: n) do
      for {{tok, new}, i} <- Enum.with_index(Enum.zip(toks, news)) do
        %{
          seg: i,
          old: "[S#{i}:#{tok}]",
          new: if(new, do: "{N#{i}:#{new}}", else: ""),
          filler: "# #{Enum.at(fillers, i)}"
        }
      end
    end
  end

  defp base(segments), do: Enum.map_join(segments, "", &"#{&1.filler}\n#{&1.old}\n")

  # --- driving the kit ------------------------------------------------------------------------------------

  setup do
    %{root: Harness.TestTmp.setup_dir("path-ledger-props")}
  end

  defp new_file(root, text) do
    path = "f#{System.unique_integer([:positive])}.txt"
    File.write!(Path.join(root, path), text)
    path
  end

  defp args(call, path) do
    %{
      "path" => path,
      "old_text" => call.old,
      "new_text" => call.new,
      "__call" => "run:#{@run}:#{call.step}:#{call.id}"
    }
    |> then(fn a -> if call.digest, do: Map.put(a, "digest", call.digest), else: a end)
  end

  # One task per call, parked until all are started, then released together. Every wait has an upper bound.
  defp overlap(root, path, calls) do
    tasks =
      for call <- calls do
        Task.async(fn ->
          receive do
            :go -> InVm.execute(root, "apply_edit", args(call, path))
          after
            30_000 -> :never_released
          end
        end)
      end

    Enum.each(tasks, &send(&1.pid, :go))
    results = Task.await_many(tasks, 30_000)
    Enum.zip(calls, results)
  end

  defp fold(base, ok_calls),
    do: Enum.reduce(ok_calls, base, &String.replace(&2, &1.old, &1.new, global: false))

  # The digest an `ok` result was applied to, when it says: a rebased call reports it, an un-rebased one met
  # the digest it carried.
  defp applied_to({call, {:ok, payload}}) do
    case Map.get(payload, :rebased_over, []) do
      [] -> call.digest
      _over -> payload.digest_before
    end
  end

  # --- the properties ---------------------------------------------------------------------------------------

  property "sibling edits of one file, started together from one digest, all land and follow one another",
           %{
             root: root
           } do
    {seed, runs} = plan("siblings", 60)

    check all segments <- segments([]), initial_seed: seed, max_runs: runs do
      text = base(segments)
      path = new_file(root, text)
      digest = Kit.digest(text)

      calls =
        for s <- segments,
            do: %{id: "c#{s.seg}", step: @step, old: s.old, new: s.new, digest: digest}

      results = overlap(root, path, calls)

      assert Enum.all?(results, &match?({_, {:ok, _}}, &1)), inspect(results, limit: 6)

      assert File.read!(Path.join(root, path)) == fold(text, calls),
             "an edit that reported ok is missing"

      followed =
        for {_call, {:ok, payload}} <- results, do: length(Map.get(payload, :rebased_over, []))

      assert Enum.sort(followed) == Enum.to_list(0..(length(calls) - 1)),
             "one call met the digest, the others followed them link by link: #{inspect(followed)}"

      applied = Enum.map(results, &applied_to/1)
      assert length(Enum.uniq(applied)) == length(applied), "a digest was accepted twice"
    end
  end

  property "with refusals, duplicates, digest-less calls and another turn mixed in, the file is the fold of the ok results",
           %{root: root} do
    {seed, runs} = plan("mixed", 100)

    check all segments <- segments([]),
              kinds <-
                StreamData.list_of(
                  StreamData.member_of([
                    :ok,
                    :ok,
                    :ok,
                    :no_digest,
                    :dup,
                    :bad_digest,
                    :missing,
                    :next_turn
                  ]),
                  min_length: 1,
                  max_length: 6
                ),
              junk <- token(),
              initial_seed: seed,
              max_runs: runs do
      text = base(segments)
      path = new_file(root, text)
      digest = Kit.digest(text)

      # a call per segment (every segment is edited by its own :ok/:no_digest/:next_turn call, or refused),
      # plus extras of the generated kinds aimed at generated segments
      primary =
        for s <- segments,
            do: %{
              id: "c#{s.seg}",
              kind: :ok,
              seg: s.seg,
              step: @step,
              old: s.old,
              new: s.new,
              digest: digest
            }

      extras =
        for {kind, n} <- Enum.with_index(kinds) do
          s = Enum.at(segments, rem(n, length(segments)))

          # a text of its own, so a refused call's text can never be in the file by another call's hand
          call = %{
            id: "x#{n}",
            kind: kind,
            seg: s.seg,
            step: @step,
            old: s.old,
            new: "{X#{n}:#{junk}}",
            digest: digest
          }

          case kind do
            # an :ok extra is a second call for a text another call also edits; so is a :dup
            kind when kind in [:ok, :dup] -> call
            :no_digest -> %{call | digest: nil}
            :bad_digest -> %{call | digest: Kit.digest("not this file " <> junk <> call.id)}
            :missing -> %{call | old: "[S99:#{junk}]"}
            :next_turn -> %{call | step: @step + 1}
          end
        end

      results = overlap(root, path, primary ++ extras)
      file = File.read!(Path.join(root, path))

      oks = for {call, {:ok, _}} <- results, do: call
      refused = for {call, {:error, _}} <- results, do: call
      assert length(oks) + length(refused) == length(results), inspect(results, limit: 6)

      # what was refused never ran: nothing it would have written is there (every new text is unique)
      for call <- refused,
          call.new != "",
          do: refute(String.contains?(file, call.new), "refused #{call.id} wrote")

      # a call with a digest that is no state of the file, and a call whose text is not there, are always refused
      for {call, result} <- results,
          call.kind in [:bad_digest, :missing],
          do: assert(match?({:error, _}, result), "#{call.kind} #{call.id} was accepted")

      # one segment, one replacement: at most one ok per segment's text, and the file is the fold of the oks
      for {_seg, group} <- Enum.group_by(oks, & &1.seg),
          do:
            assert(
              length(group) == 1,
              "two ok edits of one text: #{inspect(Enum.map(group, & &1.id))}"
            )

      assert file == fold(text, oks), "the file is not the fold of the ok results"

      # at most one ok call met the turn's digest by itself; the others followed, over different digests
      accepted = Enum.filter(results, &match?({%{digest: d}, {:ok, _}} when is_binary(d), &1))
      applied = Enum.map(accepted, &applied_to/1)
      assert length(Enum.uniq(applied)) == length(applied), "a digest was accepted twice"
    end
  end

  # The ledger keeps only the newest run and turn: model it as the longest run of the same {run, step} at the
  # end of the sequence of records.
  property "the ledger holds exactly the records of the newest run and turn, oldest first" do
    {seed, runs} = plan("ledger", 300)

    check all stamps <-
                StreamData.list_of(
                  StreamData.tuple(
                    {StreamData.member_of(["r1", "r2"]), StreamData.integer(1..3)}
                  ),
                  min_length: 1,
                  max_length: 14
                ),
              initial_seed: seed,
              max_runs: runs do
      key = {"/ws/props", "/ws/props/f#{System.unique_integer([:positive])}.ex"}

      records =
        for {{run, step}, i} <- Enum.with_index(stamps) do
          %{
            run: run,
            step: step,
            call: "c#{i}",
            before: "b#{i}",
            after: "a#{i}",
            selector: {:text, "o", "n"}
          }
        end

      for r <- records do
        assert :ok = PathLedger.record(key, r)
        # at every point: the records of the turn just recorded, in order
        assert PathLedger.applied(key) == model(Enum.take(records, r_index(r) + 1))
      end
    end
  end

  defp r_index(%{call: "c" <> n}), do: String.to_integer(n)

  defp model(records) do
    %{run: run, step: step} = List.last(records)

    records
    |> Enum.reverse()
    |> Enum.take_while(&(&1.run == run and &1.step == step))
    |> Enum.reverse()
  end
end
