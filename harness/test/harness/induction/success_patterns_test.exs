defmodule Harness.Induction.SuccessPatternsTest do
  use ExUnit.Case, async: false

  alias Harness.Induction.SuccessPatterns
  alias Harness.Induction.SuccessPatterns.Facts
  alias Harness.Intent.Record

  # A miniature but real-shaped corpus: the apply_edit-era bench corpora
  # (draw 4/draw 5/draw 7's completed, resolved runs) reduced to their shape.
  # The per-run mechanism counts mirror the live router's shares (draw 5:
  # text 40, symbol 4, rejected 10 of 54 apply_edit calls — text 74%,
  # symbol 7%), so the aggregate sanity check bites.
  defp corpus do
    [
      run("bench-f5-note-pin-1700941103", :script, true, 190_000, 41, 1_100_000, 40, 4, 10),
      run("bench-f6-note-upsert-1700941400", :script, true, 205_000, 30, 950_000, 30, 3, 7),
      run("bench-h1-pool-probe-1700941700", :script, true, 120_000, 22, 700_000, 20, 2, 5),
      run("bench-h2-exit-code-1700942000", :script, true, 140_000, 26, 800_000, 22, 2, 6),
      # a suite-check success cluster
      run("bench-r2-objections-1700942300", :suite, true, 260_000, 35, 1_300_000, 28, 3, 7),
      run("bench-r3-envelope-1700942600", :suite, true, 300_000, 40, 1_500_000, 30, 3, 7)
    ]
  end

  defp run(key, kind, resolved, wall, calls, tokens, text, symbol, rejected \\ 0, files \\ nil) do
    %{
      run_key: key,
      check_kind: kind,
      resolved: resolved,
      wall_ms: wall,
      calls: calls,
      tokens: tokens,
      mechanisms: %{"text" => text, "symbol" => symbol, "rejected" => rejected},
      files: files || ["harness/lib/harness/note.ex"]
    }
  end

  defp mined, do: SuccessPatterns.mine(corpus(), 1)

  # ------------------------------------------------------------------
  # mining
  # ------------------------------------------------------------------

  describe "mine/2 (the kernel proposes)" do
    test "pure: the same corpora yield the same templates" do
      assert mined() == mined()
    end

    test "order-independent: shuffled input, same output" do
      assert SuccessPatterns.mine(Enum.shuffle(corpus()), 1) == mined()
    end

    test "clusters by goal shape: check kind and touched-file profile" do
      assert Enum.map(mined(), & &1.key) == ["script:lib", "suite:lib"]

      for t <- mined() do
        assert t.check in ["script", "suite"]
        assert t.runs in [4, 2]
        assert t.provenance == Enum.sort(t.provenance)
        assert t.version == 1

        assert Enum.all?(t.envelope["wall_ms"], &is_integer/1)
        assert Enum.all?(t.envelope["calls"], &is_integer/1)

        [a, b, c] = t.envelope["wall_ms"]
        assert a <= b and b <= c
      end

      script = Enum.find(mined(), &(&1.key == "script:lib"))

      assert script.provenance == [
               "bench-f5-note-pin-1700941103",
               "bench-f6-note-upsert-1700941400",
               "bench-h1-pool-probe-1700941700",
               "bench-h2-exit-code-1700942000"
             ]
    end

    test "unresolved runs induce nothing; a corpus of failures mines empty" do
      failed = Enum.map(corpus(), &%{&1 | resolved: false})
      assert SuccessPatterns.mine(failed, 1) == []
    end

    test "the touched-file profile drives the cluster key" do
      mixed = [
        run("bench-f1-note-priority-1", :script, true, 100_000, 20, 500_000, 30, 2, 0, [
          "harness/priv/repo/migrations/20261211000000_add_priority.exs",
          "harness/lib/harness/note.ex"
        ]),
        run("bench-f2-note-archive-1", :script, true, 110_000, 24, 600_000, 30, 2, 0, [
          "harness/lib/harness/note.ex"
        ])
      ]

      assert SuccessPatterns.goal_shape(hd(mixed)) == "script:lib+migration"
      assert SuccessPatterns.goal_shape(Enum.at(mixed, 1)) == "script:lib"

      assert Enum.map(SuccessPatterns.mine(mixed, 1), & &1.key) == [
               "script:lib",
               "script:lib+migration"
             ]
    end

    test "file classes: most-specific first" do
      assert SuccessPatterns.file_class("harness/priv/repo/migrations/x.exs") == "migration"
      assert SuccessPatterns.file_class("harness/test/harness/note_test.exs") == "test"
      assert SuccessPatterns.file_class("harness/config/runtime.exs") == "config"

      assert SuccessPatterns.file_class("harness/missions/m1-ash-bench/checks/f1.exs") ==
               "mission"

      assert SuccessPatterns.file_class("harness/lib/harness/note.ex") == "lib"
      assert SuccessPatterns.file_class("README.md") == "other"
    end

    test "clustering stability: a new resolved run updates only its own cluster" do
      extra =
        run("bench-h3-suite-classifier-1700942900", :script, true, 150_000, 24, 900_000, 24, 2)

      templates = SuccessPatterns.mine(corpus() ++ [extra], 1)

      assert Enum.map(templates, & &1.key) == ["script:lib", "suite:lib"]
      assert Enum.find(templates, &(&1.key == "script:lib")).runs == 5
      assert Enum.find(templates, &(&1.key == "suite:lib")).runs == 2
    end

    test "quartiles: linear interpolation on the sorted values" do
      cluster = [
        run("bench-a-1", :script, true, 100_000, 10, 400_000, 30, 2),
        run("bench-a-2", :script, true, 200_000, 20, 800_000, 30, 2),
        run("bench-a-3", :script, true, 300_000, 30, 1_200_000, 30, 2),
        run("bench-a-4", :script, true, 400_000, 40, 1_600_000, 30, 2)
      ]

      t = SuccessPatterns.mine(cluster, 1) |> hd()

      # n=4, linear interpolation at q*(n-1): q25 = 100k + 0.75*(200k-100k)
      assert t.envelope["wall_ms"] == [175_000, 250_000, 325_000]
      assert t.envelope["calls"] == [18, 25, 33]
      assert t.envelope["tokens"] == [700_000, 1_000_000, 1_300_000]
    end

    test "nil walls drop out of the envelope, not the cluster" do
      cluster = [
        run("bench-a-1", :script, true, nil, 10, 400_000, 30, 2),
        run("bench-a-2", :script, true, 200_000, 20, 800_000, 30, 2)
      ]

      t = SuccessPatterns.mine(cluster, 1) |> hd()
      assert t.envelope["wall_ms"] == [200_000, 200_000, 200_000]
      assert t.runs == 2
    end

    test "the mechanism distribution is proportions over every apply_edit call" do
      t = mined() |> Enum.find(&(&1.key == "script:lib"))

      # text 40+30+20+22, symbol 11, rejected 28 over the cluster's 4 runs
      assert t.mechanism_calls == 40 + 30 + 20 + 22 + 11 + 28
      assert_in_delta t.mechanisms["text"], 112 / 151, 0.001
      assert_in_delta t.mechanisms["symbol"], 11 / 151, 0.001
      assert_in_delta t.mechanisms["rejected"], 28 / 151, 0.001
      assert t.mechanisms["text"] + t.mechanisms["symbol"] + t.mechanisms["rejected"] < 1.001
    end

    test "the aggregate distribution matches the corpus: the mis-clustering sanity check" do
      agg = SuccessPatterns.aggregate_mechanisms(mined())
      total_text = 40 + 30 + 20 + 22 + 28 + 30
      total_symbol = 4 + 3 + 2 + 2 + 3 + 3
      total_rejected = 10 + 7 + 5 + 6 + 7 + 7
      total = total_text + total_symbol + total_rejected

      assert_in_delta agg["text"], total_text / total, 0.001
      assert_in_delta agg["symbol"], total_symbol / total, 0.001
      # the live bands (draw 5): text 74-82%, symbol ~7% of ALL calls
      assert agg["text"] > 0.74 and agg["text"] < 0.82
      assert_in_delta agg["symbol"], 0.07, 0.01
    end
  end

  # ------------------------------------------------------------------
  # the seed-time match and the application path
  # ------------------------------------------------------------------

  describe "match/2" do
    test "the largest cluster of the declared check kind; ties break on key" do
      assert %{key: "script:lib", runs: 4} = SuccessPatterns.match(mined(), :script)
      assert %{key: "suite:lib"} = SuccessPatterns.match(mined(), :suite)
    end

    test "no template for the kind -> nil" do
      templates = Enum.reject(mined(), &(&1.check == "suite"))
      assert SuccessPatterns.match(templates, :suite) == nil
    end
  end

  describe "seed_run/2 (the application path)" do
    test "disabled: the default config never writes a row" do
      assert SuccessPatterns.seed_run("run-1", :script) == :disabled
    end

    test "the test config stays hermetic regardless of the ambient environment" do
      # The S3 lesson (draw 6): assert THIS app's config, never the process
      # environment — a bench run legitimately carries cloud keys in its
      # env. runtime.exs ignores the variable in the test env; this
      # assertion holds whatever HARNESS_SUCCESS_PATTERNS says outside.
      refute Application.get_env(:harness, :success_patterns, false)
    end

    test "enabled with a recorded set: the prior rides one observation row" do
      previous_flag = Application.get_env(:harness, :success_patterns)
      previous_set = Application.get_env(:harness, :success_patterns_set)

      on_exit(fn ->
        Application.put_env(:harness, :success_patterns, previous_flag || false)
        Application.put_env(:harness, :success_patterns_set, previous_set)
      end)

      Application.put_env(:harness, :success_patterns, true)
      Application.put_env(:harness, :success_patterns_set, %{version: 1, templates: mined()})

      run_id = "11111111-1111-1111-1111-111111111111"
      {record, template} = SuccessPatterns.seed_run(run_id, :script)

      assert %Record{} = record
      assert record.decision_point == "success_pattern.seed"
      assert record.mechanism == template.key
      assert record.kind == :observation
      assert record.outcome == :ok
      assert record.run_id == run_id

      # the subject is the prior: compact JSON, envelope + mechanisms only
      subject = Jason.decode!(record.subject)
      assert subject["envelope"]["wall_ms"] == template.envelope["wall_ms"]
      assert subject["envelope"]["calls"] == template.envelope["calls"]
      assert subject["envelope"]["tokens"] == template.envelope["tokens"]
      assert subject["mechanisms"] == template.mechanisms

      # round-trip through the one line shape
      line = Record.line(record)
      assert line["decision_point"] == "success_pattern.seed"
      assert line["kind"] == "observation"
      assert Record.from_line(line).subject == record.subject
      assert Record.from_line(line).digest == record.digest

      # no template for the kind: no row
      templates = Enum.reject(mined(), &(&1.check == "script"))
      Application.put_env(:harness, :success_patterns_set, %{version: 1, templates: templates})
      assert SuccessPatterns.seed_run(run_id, :script) == {nil, nil}

      # a malformed set disables the path
      Application.put_env(:harness, :success_patterns_set, %{templates: :not_a_list})
      assert SuccessPatterns.seed_run(run_id, :script) == :disabled
    end

    test "the prior rides the subject, never a meter" do
      t = hd(mined())
      record = SuccessPatterns.record("run-1", t)
      line = Record.line(record)

      refute Map.has_key?(line, "envelope")
      refute Map.has_key?(line, "deadline")
      assert line["subject"] =~ ~r/"envelope"/
      assert "success_pattern.seed" in Record.decision_points()
    end
  end

  # ------------------------------------------------------------------
  # journal facts (the corpora gather's pure half)
  # ------------------------------------------------------------------

  describe "Facts.of/1" do
    test "projects apply_edit routes: mechanisms and touched files" do
      rows = [
        %{
          "tool" => "apply_edit",
          "args" => %{"path" => "harness/lib/harness/note.ex"},
          "result" => %{"ok" => true, "result" => %{"mechanism" => "text"}}
        },
        %{
          "tool" => "apply_edit",
          "args" => %{"path" => "harness/priv/repo/migrations/x.exs"},
          "result" => %{"ok" => true, "result" => %{"mechanism" => "symbol"}}
        },
        # a route rejection fell to the model (discretion fallback)
        %{
          "tool" => "apply_edit",
          "args" => %{"path" => "harness/lib/harness/note.ex"},
          "result" => %{"ok" => false, "error" => "apply_edit_route: no selector matched"}
        },
        # a contract violation came back as a plain tool error
        %{
          "tool" => "apply_edit",
          "args" => %{"path" => "harness/lib/harness/note.ex"},
          "result" => %{"ok" => false, "error" => "stale digest"}
        },
        # other tools are not edit decisions
        %{"tool" => "kit_grep", "args" => %{}, "result" => %{"ok" => true}}
      ]

      facts = Facts.of(rows)

      assert facts.mechanisms == %{"text" => 1, "symbol" => 1, "rejected" => 2}
      assert facts.files == ["harness/lib/harness/note.ex", "harness/priv/repo/migrations/x.exs"]

      assert SuccessPatterns.goal_shape(%{check_kind: :script, files: facts.files}) ==
               "script:lib+migration"
    end

    test "empty journal -> empty facts, goal shape 'none'" do
      assert Facts.of([]) == %{mechanisms: %{}, files: []}
      assert SuccessPatterns.goal_shape(%{check_kind: :suite, files: []}) == "suite:none"
    end
  end

  # ------------------------------------------------------------------
  # expiry
  # ------------------------------------------------------------------

  describe "expire/2" do
    test "the acceptance draw alone cannot expire anything" do
      rows = evidence("draw 8", "script:lib", regressions: 2, wins: 0, slow: true)

      result = SuccessPatterns.expire(rows, mined())

      assert result.expired == []
      assert result.retained == Enum.map(mined(), & &1.key)
      assert [%{draw: "draw 8", tickets: 4, fails?: false}] = result.draws
    end

    test "a larger draw with more regressions than wins expires unwon templates" do
      rows =
        evidence("draw 8", "script:lib", regressions: 0, wins: 0, slow: false) ++
          evidence("draw-7", "script:lib", regressions: 2, wins: 0, slow: false, tickets: 6)

      result = SuccessPatterns.expire(rows, mined())

      assert [%{key: "script:lib", reason: reason}] = result.expired
      assert reason =~ "draw-7"
      assert reason =~ "2 regression(s) > 0 win(s)"
      refute "script:lib" in result.retained
    end

    test "the premise is speed: a materially slower draw fails even at equal accuracy" do
      rows =
        evidence("draw 8", "script:lib", regressions: 0, wins: 0, slow: false) ++
          evidence("draw-7", "script:lib", regressions: 0, wins: 0, slow: true, tickets: 6)

      result = SuccessPatterns.expire(rows, mined())
      assert [%{key: "script:lib", reason: reason}] = result.expired
      assert reason =~ "median wall"
    end

    test "a per-ticket win survives its template even in a failed draw" do
      rows =
        evidence("draw 8", "script:lib", regressions: 0, wins: 0, slow: false) ++
          evidence("draw-7", "script:lib",
            regressions: 2,
            wins: 1,
            slow: true,
            tickets: 6,
            win_last: true
          )

      result = SuccessPatterns.expire(rows, mined())
      assert result.expired == []
      assert result.retained == Enum.map(mined(), & &1.key)
    end

    test "an equal-sized draw cannot overturn the acceptance" do
      rows =
        evidence("draw 8", "script:lib", regressions: 0, wins: 0, slow: false, tickets: 4) ++
          evidence("draw-7", "script:lib", regressions: 3, wins: 0, slow: true, tickets: 4)

      result = SuccessPatterns.expire(rows, mined())
      assert result.expired == []
      assert [%{draw: "draw 8", tickets: 4}] = result.draws
    end

    test "a template absent from the failed draw has no evidence and is retained" do
      rows =
        evidence("draw 8", "script:lib", regressions: 0, wins: 0, slow: false) ++
          evidence("draw-7", "script:lib", regressions: 3, wins: 0, slow: true, tickets: 6)

      result = SuccessPatterns.expire(rows, mined())
      assert [%{key: "script:lib"}] = result.expired
      assert result.retained == ["suite:lib"]
    end
  end

  # evidence/2: one draw of `tickets` seeded rows + the baseline rows. The
  # seeded arm's rows carry the template key; regressions make the first
  # `regressions` tickets seeded-unresolved; slow widens the seeded walls
  # past the band; win_last flips the last ticket to a seeded win.
  defp evidence(draw, template, opts) do
    tickets = opts[:tickets] || 4
    regressions = opts[:regressions] || 0
    slow = opts[:slow] || false
    win_last = opts[:win_last] || false
    wall = if(slow, do: 400_000, else: 200_000)

    seeds =
      for i <- 1..tickets do
        resolved = not (i <= regressions)

        %{
          draw: draw,
          ticket: "t#{i}",
          role: :seeded,
          resolved: if(win_last and i == tickets, do: true, else: resolved),
          wall_ms: if(win_last and i == tickets, do: 100_000, else: wall),
          template: template
        }
      end

    bases =
      for i <- 1..tickets do
        %{
          draw: draw,
          ticket: "t#{i}",
          role: :baseline,
          resolved: not (win_last and i == tickets),
          wall_ms: 200_000,
          template: nil
        }
      end

    seeds ++ bases
  end
end
