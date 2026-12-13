defmodule Harness.Induction.CoderPromptsTest do
  use ExUnit.Case, async: true

  alias Harness.Induction.CoderPrompts
  alias Harness.Induction.CoderPrompts.{Evidence, Scorer, Space}
  alias Harness.Induction.Record, as: Ind
  alias Harness.Dev.Seeds
  alias Harness.Intent.Record

  @base Seeds.instructions()

  # The failure history the bench corpora recorded, keyed like the
  # journals' run keys.
  @failures [
    %{key: "bench-h2-exit-code-1", error_code: "no_progress_reading"},
    %{key: "bench-h6-guard-1", error_code: "no_progress_reading"},
    %{key: "bench-h3-suite-1", error_code: "criteria_not_met"},
    %{key: "bench-f3-note-age-1", error_code: "rerun_failing"},
    %{key: "bench-f7-note-bulk-1", error_code: "output_uncastable"},
    %{key: "bench-f1-note-priority-1", error_code: "deadline_passed"},
    %{key: "bench-f2-note-archive-1", error_code: "deadline_exceeded"},
    # a completed run and a record without an error code induce nothing
    %{key: "bench-h1-pool-probe-1", error_code: nil}
  ]

  defp induced, do: CoderPrompts.induce(@failures, @base)

  describe "the vocabulary" do
    test "every clause is one sentence, checkable-looking, and carries a signature" do
      for entry <- CoderPrompts.clauses() do
        assert is_binary(entry.text)
        refute String.contains?(entry.text, "\n")
        assert String.ends_with?(entry.text, ".")
        refute String.contains?(String.replace_trailing(entry.text, ".", ""), ".")
        assert entry.induced_by != []
        assert is_binary(entry.id)
      end
    end

    test "the declared order is the rendering order" do
      assert Enum.map(CoderPrompts.clauses(), & &1.id) == [
               "act_on_evidence",
               "check_ticket_wording",
               "vary_the_approach",
               "answer_shape",
               "smallest_fix_then_test"
             ]
    end
  end

  describe "induce/3 (the kernel proposes)" do
    test "pure: the same history and instructions yield the same clauses, in order" do
      assert induced() == induced()

      assert Enum.map(induced(), & &1.id) == [
               "act_on_evidence",
               "check_ticket_wording",
               "vary_the_approach",
               "answer_shape",
               "smallest_fix_then_test"
             ]
    end

    test "every clause carries its provenance: the failures that induced it" do
      by_id = Map.new(induced(), &{&1.id, &1})

      assert by_id["act_on_evidence"].induced_from == ["bench-h2-exit-code-1", "bench-h6-guard-1"]
      assert by_id["check_ticket_wording"].induced_from == ["bench-h3-suite-1"]
      assert by_id["answer_shape"].induced_from == ["bench-f7-note-bulk-1"]

      assert by_id["smallest_fix_then_test"].induced_from == [
               "bench-f1-note-priority-1",
               "bench-f2-note-archive-1"
             ]
    end

    test "the version rides every induced clause" do
      assert Enum.all?(induced(), &(&1.version == 1))
      assert Enum.all?(CoderPrompts.induce(@failures, @base, 7), &(&1.version == 7))
    end

    test "an empty history induces nothing" do
      assert CoderPrompts.induce([], @base) == []
    end

    test "clauses whose text the instructions already carry are deduped out" do
      failures = [%{key: "f1", error_code: "no_progress_reading"}]
      clause = Enum.find(CoderPrompts.clauses(), &(&1.id == "act_on_evidence"))

      assert [%{id: "act_on_evidence"}] = CoderPrompts.induce(failures, @base)

      # verbatim, re-cased and re-spaced: the normalized text is present
      instructions = String.upcase(clause.text) <> "\n\nother text"
      assert CoderPrompts.induce(failures, instructions) == []

      # an unrelated sentence containing the words is not the clause's text
      instructions = "the evidence names the fix; make the edit."
      assert [%{id: "act_on_evidence"}] = CoderPrompts.induce(failures, instructions)
    end

    test "reading nothing but its arguments: the application config does not reach it" do
      Application.put_env(:harness, :coder_clauses, true)
      Application.put_env(:harness, :coder_clauses_set, %{clauses: ["answer_shape"], version: 9})

      on_exit(fn ->
        Application.delete_env(:harness, :coder_clauses)
        Application.delete_env(:harness, :coder_clauses_set)
      end)

      assert induced() == CoderPrompts.induce(@failures, @base)
    end
  end

  describe "the fenced block (the application path)" do
    test "apply appends the block after the edit-guidance paragraph" do
      applied = CoderPrompts.apply_block(@base, induced(), 1)

      # byte-exact placement: the anchor line, one blank line, the block,
      # one blank line, then the instructions' next line
      assert applied ==
               String.replace(
                 @base,
                 "do not re-read the file to confirm an edit.\n",
                 "do not re-read the file to confirm an edit.\n\n<!-- induced:1 -->\n" <>
                   Enum.map_join(induced(), "\n", &("- " <> &1.text)) <>
                   "\n<!-- /induced:1 -->\n\n",
                 global: false
               )

      assert CoderPrompts.block_version(applied) == 1
    end

    test "remove restores the instructions byte-identically (and is idempotent)" do
      applied = CoderPrompts.apply_block(@base, induced(), 3)
      assert CoderPrompts.remove_block(applied) == @base
      assert CoderPrompts.remove_block(@base) == @base
    end

    test "never two blocks, and the anchor is mandatory" do
      applied = CoderPrompts.apply_block(@base, induced(), 1)

      assert_raise ArgumentError, ~r/already carry an induced block/, fn ->
        CoderPrompts.apply_block(applied, induced(), 2)
      end

      assert_raise ArgumentError, ~r/missing edit-guidance anchor/, fn ->
        CoderPrompts.apply_block("no anchor here", induced(), 1)
      end
    end

    test "block_entries parses back the applied clauses and refuses foreign text" do
      applied = CoderPrompts.apply_block(@base, induced(), 1)
      entries = CoderPrompts.block_entries(applied)

      assert Enum.map(entries, & &1.id) == Enum.map(induced(), & &1.id)
      assert Enum.map(entries, & &1.text) == Enum.map(induced(), & &1.text)

      foreign = String.replace(applied, Enum.at(induced(), 0).text, "Be excellent to each other.")

      assert_raise ArgumentError, ~r/not a declared clause/, fn ->
        CoderPrompts.block_entries(foreign)
      end

      assert CoderPrompts.block_entries(@base) == []
    end

    test "a clause set outside the declared vocabulary is refused" do
      assert_raise ArgumentError, ~r/unknown clause/, fn ->
        CoderPrompts.apply_block(@base, [%{id: "be_excellent", text: "x.", induced_by: []}], 1)
      end
    end
  end

  describe "adorn/1 (proposal-only application)" do
    setup do
      previous_flag = Application.get_env(:harness, :coder_clauses, false)
      previous_set = Application.get_env(:harness, :coder_clauses_set)

      on_exit(fn ->
        if previous_set == nil do
          Application.delete_env(:harness, :coder_clauses_set)
        else
          Application.put_env(:harness, :coder_clauses_set, previous_set)
        end

        Application.put_env(:harness, :coder_clauses, previous_flag)
      end)

      :ok
    end

    test "no recorded set: the instructions pass through byte-identically" do
      Application.put_env(:harness, :coder_clauses, true)
      Application.delete_env(:harness, :coder_clauses_set)

      assert CoderPrompts.adorn(@base) == {@base, []}
    end

    test "flag off (the default): a recorded set still does not enter" do
      Application.put_env(:harness, :coder_clauses, false)
      Application.put_env(:harness, :coder_clauses_set, %{clauses: ["answer_shape"], version: 1})

      assert CoderPrompts.adorn(@base) == {@base, []}
    end

    test "flag on with a recorded set: the block rides, entries come back" do
      Application.put_env(:harness, :coder_clauses, true)
      Application.put_env(:harness, :coder_clauses_set, %{clauses: ["answer_shape"], version: 4})

      {adorned, entries} = CoderPrompts.adorn(@base)

      assert CoderPrompts.block_version(adorned) == 4
      assert Enum.map(entries, & &1.id) == ["answer_shape"]
      assert CoderPrompts.remove_block(adorned) == @base
    end

    test "the test env never enables the block: the suite stays hermetic" do
      # runtime.exs gates the flag on config_env() != :test; config/test.exs
      # declares nothing, so the test env's default is off and this path
      # never reads a key file. The assertion is about THIS application's
      # config only — never about the ambient process environment, which a
      # bench run legitimately populates (the cloud key arrives via
      # `docker exec --env-file`; asserting on it here poisons every bench
      # workspace's suite run, as draw 6's first draw showed).
      assert Application.get_env(:harness, :coder_clauses, false) == false
    end
  end

  describe "the intent surface" do
    test "coder_prompt.clause is a decision point, but decides no tool call" do
      assert "coder_prompt.clause" in Record.decision_points()
      refute "coder_prompt.clause" in Record.tool_points()
    end

    test "one effect row per applied clause, subject = the version key" do
      records =
        CoderPrompts.record_application("version-uuid-1", "coder-bench-clauses", induced())

      assert length(records) == length(induced())

      for {record, entry} <- Enum.zip(records, induced()) do
        assert %Record{} = record
        assert record.run_id == "version-uuid-1"
        assert record.decision_point == "coder_prompt.clause"
        assert record.mechanism == entry.id
        assert record.kind == :effect
        assert record.subject == "coder-bench-clauses"
        assert record.outcome == :ok
        assert record.seq >= 1

        assert record.digest ==
                 Ind.digest(%{
                   decision_point: "coder_prompt.clause",
                   mechanism: entry.id,
                   kind: :effect,
                   subject: "coder-bench-clauses"
                 })
      end

      # one distinct digest per clause: the rows are distinguishable facts
      assert records |> Enum.map(& &1.digest) |> Enum.uniq() |> length() == length(records)
    end

    test "no block, no rows" do
      assert CoderPrompts.record_application("version-uuid-2", "coder", []) == []
    end

    test "the rows read back through the surface's one line shape" do
      [record | _] = CoderPrompts.record_application("version-uuid-3", "coder", [hd(induced())])
      parsed = Record.from_line(Record.line(record))

      assert parsed.decision_point == record.decision_point
      assert parsed.mechanism == record.mechanism
      assert parsed.kind == record.kind
      assert parsed.digest == record.digest
    end
  end

  describe "the space" do
    test "candidates are subsets of the induced vocabulary, in order" do
      ctx = %{clauses: induced(), outcomes: %{}}
      ids = Enum.map(induced(), & &1.id)

      assert Space.valid?(%{clauses: []}, ctx)
      assert Space.valid?(%{clauses: ids}, ctx)
      assert Space.valid?(%{clauses: Enum.take(ids, 2)}, ctx)

      # not the induced order
      refute Space.valid?(%{clauses: Enum.reverse(ids)}, ctx)
      # duplicated
      refute Space.valid?(%{clauses: [hd(ids) | ids]}, ctx)
      # not even the vocabulary's shape
      refute Space.valid?("clauses", ctx)
    end

    test "an unrecorded outcome is a miss, never a win" do
      case = %{id: "x", expected: :met}
      assert Scorer.score_case(:unrecorded, case, %{}) == 1
      assert Scorer.score_case(:met, case, %{}) == 0
    end

    test "subsets enumerates every non-empty subset in order" do
      assert CoderPrompts.subsets([]) == []
      assert CoderPrompts.subsets(["a"]) == [["a"]]
      assert CoderPrompts.subsets(["a", "b"]) == [["a"], ["b"], ["a", "b"]]
    end

    test "the described candidate carries the clause ids, not prompt text" do
      assert CoderPrompts.describe(%{clauses: ["act_on_evidence"]}) ==
               %{"clauses" => ["act_on_evidence"]}

      assert Space.canonical_key(%{clauses: ["act_on_evidence"]}) == ["act_on_evidence"]
      assert Space.complexity(%{clauses: ["a", "b"]}, %{}) == 2
    end
  end

  describe "the IR over recorded A/B evidence" do
    test "propose without the failure history is refused" do
      assert CoderPrompts.propose([], seed: 7) == {:error, :missing_failures}
    end

    test "the planted clause set is ranked first and measured honestly" do
      ids = Enum.map(induced(), & &1.id)
      # The dep ranks by errors + complexity: the planted set must cost less
      # total than the root (0 errors + 0 complexity) — plant two clauses
      # (complexity 2) over draws whose root misses every case.
      planted = Enum.take(ids, 2)
      cases = Evidence.cases(draw_rows(planted, "draw-small"), :met)
      table = Evidence.table(draw_rows(planted, "draw-small"))

      run =
        Stream.iterate(1, &(&1 + 1))
        |> Enum.find_value(fn n ->
          case CoderPrompts.propose(cases,
                 failures: @failures,
                 instructions: @base,
                 outcomes: table,
                 seed: 7,
                 split: [salt: "fixture.coder-prompts#{n}", minimum_held_out: 1]
               ) do
            {:ok, %{partition: %{optimise: optimise}} = run} when length(optimise) >= 3 -> run
            _ -> nil
          end
        end)

      assert run
      assert hd(run.candidates).candidate["clauses"] == planted
      assert run.posterior.calibrated? == false
      assert hd(run.claims).calibrated? == false
      assert hd(run.claims).level in [:advisory_ordering, :held_out_measurement]
    end
  end

  describe "expire/2 (the assurance check)" do
    test "a clause with no larger draw stands" do
      ids = Enum.map(induced(), & &1.id)

      result = CoderPrompts.expire(draw_rows(ids, "draw-acc"), induced())
      assert result.expired == []
      assert result.retained == ids
    end

    test "a later larger draw that is strictly worse expires the block's clauses" do
      ids = Enum.map(induced(), & &1.id)

      # a larger draw (7 tickets t17..t23 vs the acceptance draw's 5): the
      # set loses two tickets the baseline resolved and wins one — strictly
      # worse
      big_base = [
        %{clauses: [], case: "t17", resolved: true, draw: "draw-big"},
        %{clauses: [], case: "t18", resolved: true, draw: "draw-big"},
        %{clauses: [], case: "t19", resolved: false, draw: "draw-big"},
        %{clauses: [], case: "t20", resolved: false, draw: "draw-big"},
        %{clauses: [], case: "t21", resolved: false, draw: "draw-big"},
        %{clauses: [], case: "t22", resolved: false, draw: "draw-big"},
        %{clauses: [], case: "t23", resolved: false, draw: "draw-big"}
      ]

      big_set = [
        %{clauses: ids, case: "t17", resolved: false, draw: "draw-big"},
        %{clauses: ids, case: "t18", resolved: false, draw: "draw-big"},
        %{clauses: ids, case: "t19", resolved: true, draw: "draw-big"},
        %{clauses: ids, case: "t20", resolved: false, draw: "draw-big"},
        %{clauses: ids, case: "t21", resolved: false, draw: "draw-big"},
        %{clauses: ids, case: "t22", resolved: false, draw: "draw-big"},
        %{clauses: ids, case: "t23", resolved: false, draw: "draw-big"}
      ]

      rows = draw_rows(ids, "draw-acc", 5) ++ big_base ++ big_set

      result = CoderPrompts.expire(rows, induced())
      assert Enum.map(result.expired, & &1.id) == ids
      assert Enum.all?(result.expired, &String.contains?(&1.reason, "draw-big"))
      assert result.retained == []

      failed = Enum.find(result.draws, & &1.fails?)
      assert failed.draw == "draw-big"
      assert failed.regressions == 2
      assert failed.wins == 1
    end

    test "a larger draw with a per-ticket win that matches does not expire the clauses" do
      ids = Enum.map(induced(), & &1.id)

      # regressions == wins (2 == 2): not strictly worse, the draw does not fail
      big_base = [
        %{clauses: [], case: "t17", resolved: true, draw: "draw-big"},
        %{clauses: [], case: "t18", resolved: true, draw: "draw-big"},
        %{clauses: [], case: "t19", resolved: false, draw: "draw-big"},
        %{clauses: [], case: "t20", resolved: false, draw: "draw-big"},
        %{clauses: [], case: "t21", resolved: false, draw: "draw-big"},
        %{clauses: [], case: "t22", resolved: false, draw: "draw-big"},
        %{clauses: [], case: "t23", resolved: false, draw: "draw-big"}
      ]

      big_set = [
        %{clauses: ids, case: "t17", resolved: false, draw: "draw-big"},
        %{clauses: ids, case: "t18", resolved: false, draw: "draw-big"},
        %{clauses: ids, case: "t19", resolved: true, draw: "draw-big"},
        %{clauses: ids, case: "t20", resolved: true, draw: "draw-big"},
        %{clauses: ids, case: "t21", resolved: false, draw: "draw-big"},
        %{clauses: ids, case: "t22", resolved: false, draw: "draw-big"},
        %{clauses: ids, case: "t23", resolved: false, draw: "draw-big"}
      ]

      rows = draw_rows(ids, "draw-acc", 5) ++ big_base ++ big_set

      result = CoderPrompts.expire(rows, induced())
      assert result.expired == []
      assert result.retained == ids
    end

    test "only strictly larger draws can overturn; draws without a baseline are skipped" do
      ids = Enum.map(induced(), & &1.id)

      # same size (5 tickets), worse result: the acceptance stands
      equal =
        for i <- 1..5 do
          [
            %{clauses: [], case: "t#{i}", resolved: true, draw: "draw-eq"},
            %{clauses: ids, case: "t#{i}", resolved: false, draw: "draw-eq"}
          ]
        end
        |> List.flatten()

      assert CoderPrompts.expire(draw_rows(ids, "draw-acc", 5) ++ equal, induced()).expired == []

      # a larger-name draw whose tickets pair with no baseline rows:
      # nothing pairs, so nothing fails
      rows =
        draw_rows(ids, "draw-acc") ++
          [%{clauses: ids, case: "u1", resolved: false, draw: "draw-x"}]

      assert CoderPrompts.expire(rows, induced()).expired == []
    end

    test "an empty block expires nothing" do
      result = CoderPrompts.expire(draw_rows([], "draw-acc"), [])
      assert result.expired == []
      assert result.retained == []
    end
  end

  describe "the evidence reader" do
    test "read/1 skips malformed lines and keeps rows in file order" do
      path =
        Path.join(System.tmp_dir!(), "coder-prompts-evidence-#{System.unique_integer()}.jsonl")

      on_exit(fn -> File.rm(path) end)

      File.write!(path, """
      {"clauses": ["a"], "case": "t1", "resolved": true, "draw": "draw-acc"}
      not json
      {"clauses": "a", "case": "t2", "resolved": true, "draw": "draw-acc"}
      {"clauses": [], "case": "t1", "resolved": false, "draw": "draw-acc"}
      """)

      rows = Evidence.read(path)

      assert rows == [
               %{clauses: ["a"], case: "t1", resolved: true, draw: "draw-acc"},
               %{clauses: [], case: "t1", resolved: false, draw: "draw-acc"}
             ]

      assert Evidence.cases(rows) == [%{id: "t1", expected: :met}]
      assert Evidence.table(rows) == %{{["a"], "t1"} => :met, {[], "t1"} => :missed}
    end
  end

  # One draw's rows over n tickets (t1..tn): the baseline arm misses every
  # ticket; the clause set resolves everything — a clean acceptance draw
  # that discriminates the root program everywhere.
  defp draw_rows(ids, draw, n \\ 16) do
    for i <- 1..n do
      ticket = "t#{i}"

      [
        %{clauses: [], case: ticket, resolved: false, draw: draw},
        %{clauses: ids, case: ticket, resolved: true, draw: draw}
      ]
    end
    |> List.flatten()
  end
end
