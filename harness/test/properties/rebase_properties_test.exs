Code.require_file("../support/properties.exs", __DIR__)

defmodule Harness.Edit.RebaseProperties do
  @moduledoc """
  `Harness.Edit.Rebase` over generated sibling groups
  (docs/design/test-suite/properties.md). `rebase_test.exs` pins the table the design names;
  these properties say the same thing for every group of N edits of one file, in every order, holding any
  digest of the chain, and for every one-step departure from a group that rebases.

  The world is built the way the kit builds it: texts are real files' texts, digests are
  `AshAgentTools.Kit.digest/1`, and the records are what `Harness.Edit.PathLedger` holds (the digests either
  side of each applied edit, under the digest the call was applied to, which for a rebased call is the file's
  current one). Pure: no process, no file.

    * **convergence** - N non-overlapping edits applied one after the other, in any permutation, each call
      holding the digest of any state it could have seen: every call after the first is rebased over exactly
      the edits applied since its digest, in order, and the file ends with every replacement whatever the order.
    * **every refusal is a refusal for every near miss** - an unknown digest, an earlier turn or another run, a
      broken chain (an external change, a missing, re-keyed or tampered record), a selector that is gone,
      ambiguous, empty or `replace_all`, a selector that overlaps a sibling's text either way round, structured
      selectors of another kind or with an overlapping name, a missing call identity, a missing digest.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias AshAgentTools.Kit
  alias Harness.Edit.Rebase

  @run "run-p"
  @step 11

  defp d(text), do: Kit.digest(text)

  defp plan(label, gate_runs), do: Harness.Properties.plan("Rebase: " <> label, gate_runs)

  # --- generators ------------------------------------------------------------------------------------

  defp token(min \\ 1), do: StreamData.string(:alphanumeric, min_length: min, max_length: 8)

  # N distinct, non-overlapping edits of one file. A segment's text is `[S<i>:tok]`, its replacement
  # `{N<i>:tok}` (or "" for a deletion, when `deletions?`): no text contains another, so the edits are
  # independent whatever the order.
  defp edits(opts \\ []) do
    min = Keyword.get(opts, :min, 2)
    deletions? = Keyword.get(opts, :deletions?, true)
    new = if deletions?, do: StreamData.one_of([nil_(), nil_(), token()]), else: token()

    gen all n <- StreamData.integer(min..8),
            olds <- StreamData.list_of(token(), length: n),
            news <- StreamData.list_of(new, length: n),
            fillers <- StreamData.list_of(token(), length: n) do
      for {{old, new}, i} <- Enum.with_index(Enum.zip(olds, news)) do
        %{
          id: "c#{i}",
          old: "[S#{i}:#{old}]",
          new: if(new, do: "{N#{i}:#{new}}", else: ""),
          filler: "# #{Enum.at(fillers, i)}"
        }
      end
    end
  end

  defp nil_, do: StreamData.constant(nil)

  defp base(edits), do: Enum.map_join(edits, "", &"#{&1.filler}\n#{&1.old}\n")

  # An ordering of the group and, for the target (the call at position k of 1..n-1), which of the digests it
  # holds: of the file after j of the k edits applied before it.
  defp scenario(opts \\ []) do
    gen all edits <- edits(opts),
            order <- StreamData.shuffle(edits),
            k <- StreamData.integer(1..(length(edits) - 1)),
            j <- StreamData.integer(0..(k - 1)) do
      %{edits: edits, order: order, k: k, j: j}
    end
  end

  # --- the world ---------------------------------------------------------------------------------------

  defp replace(text, e), do: String.replace(text, e.old, e.new, global: false)

  defp args(e, digest), do: %{"digest" => digest, "old_text" => e.old, "new_text" => e.new}
  defp call(e, step \\ @step, run \\ @run), do: %{run: run, step: step, id: e.id}

  # The file after the first `k` edits of `order` were applied to `base` one after the other: its text, the
  # ledger's records and the digest of every state 0..k.
  defp world(base, order, k) do
    {text, records, digests} =
      order
      |> Enum.take(k)
      |> Enum.reduce({base, [], [d(base)]}, fn e, {text, records, digests} ->
        next = replace(text, e)

        record = %{
          run: @run,
          step: @step,
          call: e.id,
          before: d(text),
          after: d(next),
          selector: Rebase.selector(:text, args(e, ""))
        }

        {next, records ++ [record], digests ++ [d(next)]}
      end)

    %{text: text, records: records, digests: digests}
  end

  defp canonical(base, edits), do: Enum.reduce(edits, base, &replace(&2, &1))

  # --- convergence -------------------------------------------------------------------------------------

  property "siblings applied in any order, holding any digest of the chain, all land and converge" do
    {seed, runs} = plan("convergence", 300)

    check all edits <- edits(),
              order <- StreamData.shuffle(edits),
              holds <- StreamData.list_of(StreamData.integer(0..1000), length: length(edits)),
              initial_seed: seed,
              max_runs: runs do
      base = base(edits)

      {text, _records, _digests, _ids} =
        for {e, h} <- Enum.zip(order, holds), reduce: {base, [], [d(base)], []} do
          {text, records, digests, ids} ->
            k = length(ids)
            j = rem(h, k + 1)
            held = Enum.at(digests, j)

            if j == k do
              # The digest is the file's own: the mechanism's guard passes, nothing to decide.
              assert held == d(text)
            else
              assert {:rebase, %{digest: fresh, over: over}} =
                       Rebase.decide(:text, args(e, held), call(e), text, records)

              assert fresh == d(text),
                     "a rebased call is applied against the file's current digest"

              assert over == Enum.slice(ids, j, k - j),
                     "over names the edits applied since its digest"
            end

            next = replace(text, e)

            record = %{
              run: @run,
              step: @step,
              call: e.id,
              before: d(text),
              after: d(next),
              selector: Rebase.selector(:text, args(e, held))
            }

            {next, records ++ [record], digests ++ [d(next)], ids ++ [e.id]}
        end

      assert text == canonical(base, edits), "every permutation converges to one file"

      for e <- edits do
        assert String.contains?(text, e.new)
        refute String.contains?(text, e.old)
      end
    end
  end

  property "records of other runs and turns around the chain are ignored" do
    {seed, runs} = plan("noise records", 250)

    check all s <- scenario(), noise <- token(), initial_seed: seed, max_runs: runs do
      w = world(base(s.edits), s.order, s.k)
      target = Enum.at(s.order, s.k)

      other = fn run, step ->
        %{
          run: run,
          step: step,
          call: "noise",
          before: d("n1" <> noise),
          after: d("n2" <> noise),
          selector: {:text, "a", "b"}
        }
      end

      records = [other.("run-other", @step), other.(@run, @step - 1)] ++ w.records

      assert {:rebase, %{over: over}} =
               Rebase.decide(
                 :text,
                 args(target, Enum.at(w.digests, s.j)),
                 call(target),
                 w.text,
                 records
               )

      assert over == for(e <- Enum.slice(s.order, s.j, s.k - s.j), do: e.id)
    end
  end

  # --- one-step departures: every refusal stays a refusal ---------------------------------------------------

  defp decide(s, w, overrides \\ %{}) do
    target = Enum.at(s.order, s.k)
    args = Map.merge(args(target, Enum.at(w.digests, s.j)), overrides[:args] || %{})

    Rebase.decide(
      :text,
      args,
      Map.get(overrides, :call, call(target)),
      Map.get(overrides, :text, w.text),
      Map.get(overrides, :records, w.records)
    )
  end

  property "the control: the undamaged group rebases" do
    {seed, runs} = plan("control", 250)

    check all s <- scenario(), initial_seed: seed, max_runs: runs do
      w = world(base(s.edits), s.order, s.k)
      assert {:rebase, _} = decide(s, w)
    end
  end

  property "a digest no applied edit of this turn started from is unexplained" do
    {seed, runs} = plan("unknown digest", 250)

    check all s <- scenario(), junk <- token(), initial_seed: seed, max_runs: runs do
      w = world(base(s.edits), s.order, s.k)
      args = %{"digest" => d("unrelated " <> junk)}
      assert {:refuse, :unexplained} = decide(s, w, %{args: args})
    end
  end

  property "a call of another turn or another run is not a sibling" do
    {seed, runs} = plan("other turn", 250)

    check all s <- scenario(),
              step <- StreamData.integer(-3..30),
              run <- token(),
              initial_seed: seed,
              max_runs: runs do
      w = world(base(s.edits), s.order, s.k)
      target = Enum.at(s.order, s.k)

      if step != @step,
        do: assert({:refuse, :unexplained} = decide(s, w, %{call: call(target, step)}))

      assert {:refuse, :unexplained} = decide(s, w, %{call: call(target, @step, "run-x" <> run)})
    end
  end

  property "an external change after the last sibling breaks the chain" do
    {seed, runs} = plan("external change", 250)

    check all s <- scenario(), tail <- token(), initial_seed: seed, max_runs: runs do
      w = world(base(s.edits), s.order, s.k)
      moved = w.text <> "# changed outside the run " <> tail <> "\n"
      assert {:refuse, :chain_broken} = decide(s, w, %{text: moved})
    end
  end

  property "a record of the chain that is missing, re-keyed or tampered with breaks it" do
    {seed, runs} = plan("damaged chain", 300)

    check all s <- scenario(),
              idx <- StreamData.integer(0..1000),
              damage <- StreamData.member_of([:drop, :other_step, :other_run, :before, :after]),
              junk <- token(),
              initial_seed: seed,
              max_runs: runs do
      w = world(base(s.edits), s.order, s.k)
      # a record of the chain: the call's digest is the `before` of the record at `s.j`
      i = s.j + rem(idx, s.k - s.j)

      damaged =
        List.update_at(w.records, i, fn r ->
          case damage do
            :drop -> :drop
            :other_step -> %{r | step: r.step + 1}
            :other_run -> %{r | run: r.run <> "-x"}
            :before -> %{r | before: d("moved " <> junk)}
            :after -> %{r | after: d("moved " <> junk)}
          end
        end)
        |> Enum.reject(&(&1 == :drop))

      # Damage to the first link takes away the call's starting point (nothing explains its digest) except a
      # tampered `after`, which leaves the start and breaks the next link; damage anywhere later breaks the chain.
      expected =
        if i == s.j and damage in [:drop, :other_step, :other_run, :before],
          do: :unexplained,
          else: :chain_broken

      assert {:refuse, ^expected} = decide(s, w, %{records: damaged})
    end
  end

  property "a selector that is gone, empty, ambiguous or asked for everywhere is refused" do
    {seed, runs} = plan("selector", 250)

    check all s <- scenario(), junk <- token(), initial_seed: seed, max_runs: runs do
      w = world(base(s.edits), s.order, s.k)
      target = Enum.at(s.order, s.k)

      assert {:refuse, :selector_not_found} =
               decide(s, w, %{args: %{"old_text" => "[S99:" <> junk <> "]"}})

      assert {:refuse, :selector_not_found} = decide(s, w, %{args: %{"old_text" => ""}})
      assert {:refuse, :selector_not_found} = decide(s, w, %{args: %{"old_text" => nil}})
      assert {:refuse, :replace_all} = decide(s, w, %{args: %{"replace_all" => true}})

      # the target's text twice in the file
      doubled = world(base(s.edits) <> target.old <> "\n", s.order, s.k)
      assert {:refuse, :selector_ambiguous} = decide(s, doubled)
    end
  end

  property "a replace that touches text a sibling wrote, or that contains it, is refused" do
    {seed, runs} = plan("overlap", 300)

    check all s <- scenario(deletions?: false),
              pick <- StreamData.integer(0..1000),
              style <- StreamData.member_of([:prefix, :whole, :with_newline]),
              cut <- StreamData.integer(0..1000),
              initial_seed: seed,
              max_runs: runs do
      w = world(base(s.edits), s.order, s.k)
      chain = Enum.slice(s.order, s.j, s.k - s.j)
      sibling = Enum.at(chain, rem(pick, length(chain)))
      head = String.length("{N#{String.replace_prefix(sibling.id, "c", "")}:")

      old =
        case style do
          # inside the sibling's text, still unique in the file
          :prefix ->
            String.slice(sibling.new, 0, head + rem(cut, String.length(sibling.new) - head + 1))

          :whole ->
            sibling.new

          # containing the sibling's text
          :with_newline ->
            sibling.new <> "\n"
        end

      assert occurrences(w.text, old) == 1
      assert {:refuse, :overlap} = decide(s, w, %{args: %{"old_text" => old}})
    end
  end

  defp occurrences(text, part), do: length(:binary.matches(text, part))

  property "a call without identity or without a digest is refused" do
    {seed, runs} = plan("no identity", 250)

    check all s <- scenario(), initial_seed: seed, max_runs: runs do
      w = world(base(s.edits), s.order, s.k)
      target = Enum.at(s.order, s.k)

      for bad <- [nil, %{}, %{run: @run, step: @step}, %{run: @run, step: "11", id: target.id}] do
        assert {:refuse, :no_call} = decide(s, w, %{call: bad})
      end

      for bad <- [nil, ""],
          do: assert({:refuse, :no_digest} = decide(s, w, %{args: %{"digest" => bad}}))
    end
  end

  # --- structured selectors -----------------------------------------------------------------------------------

  defp kind, do: StreamData.member_of([:symbol, :heading, :pointer])

  # a small alphabet, so equal names and names that prefix each other are common
  defp name, do: StreamData.string([?a, ?b, ?.], min_length: 1, max_length: 3)

  defp structured_args(:symbol, n, digest), do: {:symbol, %{"digest" => digest, "symbol" => n}}
  defp structured_args(:heading, n, digest), do: {:section, %{"digest" => digest, "heading" => n}}

  defp structured_args(:pointer, n, digest),
    do: {:json, %{"digest" => digest, "operations" => [%{"pointer" => n}]}}

  property "a symbol, heading or pointer is rebased only over edits of other names of its own kind" do
    {seed, runs} = plan("structured selectors", 500)

    check all siblings <-
                StreamData.list_of(StreamData.tuple({kind(), name()}),
                  min_length: 1,
                  max_length: 5
                ),
              {call_kind, call_name} <- StreamData.tuple({kind(), name()}),
              initial_seed: seed,
              max_runs: runs do
      states = for i <- 0..length(siblings), do: "v#{i}"

      records =
        siblings
        |> Enum.with_index()
        |> Enum.map(fn {{k, n}, i} ->
          %{
            run: @run,
            step: @step,
            call: "s#{i}",
            before: d(Enum.at(states, i)),
            after: d(Enum.at(states, i + 1)),
            selector: {k, n}
          }
        end)

      {mechanism, args} = structured_args(call_kind, call_name, d(hd(states)))
      current = List.last(states)

      # the first sibling, in chain order, that is of another kind (mixed) or overlaps by name
      expected =
        Enum.find_value(siblings, {:rebase, nil}, fn {k, n} ->
          cond do
            k != call_kind ->
              {:refuse, :mixed_selectors}

            String.starts_with?(call_name, n) or String.starts_with?(n, call_name) ->
              {:refuse, :overlap}

            true ->
              nil
          end
        end)

      result =
        Rebase.decide(mechanism, args, %{run: @run, step: @step, id: "me"}, current, records)

      case expected do
        {:rebase, _} ->
          assert {:rebase, %{over: over, digest: digest}} = result
          assert over == for(i <- 0..(length(siblings) - 1), do: "s#{i}")
          assert digest == d(current)

        refusal ->
          assert result == refusal
      end
    end
  end
end
