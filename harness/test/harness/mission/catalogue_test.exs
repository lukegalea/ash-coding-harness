defmodule Harness.Mission.CatalogueTest do
  @moduledoc """
  The coding mission catalogue: every bench ticket is an item whose criteria
  are valid agent-run criteria, and the checks recorder reads a worktree's
  changes the way `AshAcceptance.AgentRun` expects them. No database.
  """
  use ExUnit.Case, async: true

  alias AshAcceptance.AgentRun
  alias AshAcceptance.AgentRun.Criterion
  alias AshAgent.Mission.Verdict
  alias Harness.Mission.{Catalogue, Checks, DoneCondition}

  describe "the check of a ticket (one rule for the mission and the evaluator)" do
    setup do
      %{tmp_dir: Harness.TestTmp.setup_dir("harness-catalogue")}
    end

    test "a check: line wins, the checks/<prefix>.exs file is the fallback, check: suite means none",
         %{tmp_dir: dir} do
      File.mkdir_p!(Path.join(dir, "checks"))
      File.write!(Path.join(dir, "checks/f1.exs"), "")
      File.write!(Path.join(dir, "checks/other.exs"), "")

      assert Catalogue.check_path(dir, "f1-x", %{check: nil}) == Path.join(dir, "checks/f1.exs")

      assert Catalogue.check_path(dir, "f1-x", %{check: "checks/other.exs"}) ==
               Path.join(dir, "checks/other.exs")

      assert Catalogue.check_path(dir, "f1-x", %{check: "suite"}) == nil
      assert Catalogue.check_path(dir, "r2-y", %{check: nil}) == nil
    end

    test "a code ticket with no script and no check: suite is undeclared; nothing else is", %{
      tmp_dir: dir
    } do
      File.mkdir_p!(Path.join(dir, "checks"))
      File.write!(Path.join(dir, "checks/f1.exs"), "")

      refute Catalogue.undeclared_check?(dir, "f1-x", %{check: nil})
      assert Catalogue.undeclared_check?(dir, "f9-x", %{check: nil})
      assert Catalogue.undeclared_check?(dir, "r2-y", %{check: nil})
      refute Catalogue.undeclared_check?(dir, "r2-y", %{check: "suite"})
      # a locator ticket has no suite to rely on and is not a code ticket
      refute Catalogue.undeclared_check?(dir, "l1-z", %{check: nil})
    end

    @tag :needs_bench_dir
    test "every bench ticket has a script or says check: suite, so none is scored by a green suite alone" do
      dir = Path.join(Catalogue.root(), "m1-ash-bench")

      for file <- Path.wildcard(Path.join(dir, "tickets/*.md")) do
        id = Path.basename(file, ".md")
        parsed = file |> File.read!() |> Catalogue.parse_ticket()
        refute Catalogue.undeclared_check?(dir, id, parsed), "#{id} has no check"
      end

      for id <- ~w(f1-note-priority f2-note-archive f3-note-age f4-note-by-tag r1-note-policy) do
        parsed = Path.join(dir, "tickets/#{id}.md") |> File.read!() |> Catalogue.parse_ticket()
        assert Catalogue.check_path(dir, id, parsed), "#{id} has no check script"
      end
    end
  end

  @tag :needs_bench_dir
  test "every bench ticket is an item with valid criteria and a stable lock" do
    keys = Catalogue.keys()
    assert "m1-ash-bench/f1-note-priority" in keys
    assert "m0-locator/t1-daemon-port-range" in keys

    for key <- keys do
      assert {:ok, item} = Catalogue.item(key)
      assert item.criteria != [], key

      for c <- item.criteria, do: assert(Criterion.problems(c) == [], "#{key}: #{inspect(c)}")

      assert item.criteria_lock == Catalogue.criteria_lock(item.criteria)
      assert String.length(item.criteria_lock) == 64
    end
  end

  test "every criterion is decided by its facts: none needs a judge or a journey" do
    # The bench and CI run without a judge: every catalogue criterion is an
    # agent-run criterion whose observations are deterministic code kinds (what
    # ash_acceptance's `deterministic true` promises for a DSL criterion). No text
    # observation combines `includes_all` with `excludes` (ash_acceptance#17).
    for key <- Catalogue.keys(), {:ok, item} = Catalogue.item(key), c <- item.criteria do
      observe = Criterion.normalize(c)["observe"]
      assert is_list(observe) and observe != [], "#{key}: #{c["id"]} has no observation"
      refute AshJourneys.Criterion.journey?(c), "#{key}: #{c["id"]} names a journey"

      for o <- observe do
        assert o["type"] in ~w(compile test probe locator footprint), "#{key}: #{inspect(o)}"
        refute Map.has_key?(o, "includes_all") and Map.has_key?(o, "excludes")
      end
    end
  end

  @tag :needs_bench_dir
  test "a code ticket is checked by its script, the suite and its footprint" do
    {:ok, item} = Catalogue.item("m1-ash-bench/f1-note-priority")

    assert Enum.map(item.criteria, & &1["id"]) == [
             "m1-ash-bench/f1-note-priority/AC-check",
             "m1-ash-bench/f1-note-priority/AC-suite",
             "m1-ash-bench/f1-note-priority/AC-scope"
           ]

    assert item.prompt =~ "priority"

    assert [%{"id" => "ticket-check", "script" => script, "hidden" => true}, %{"id" => "suite"}] =
             item.checks

    assert [
             %{
               "observe" => [
                 %{
                   "type" => "probe",
                   "check" => "ticket-check",
                   "withhold_output" => true
                 }
               ]
             }
           ] = Enum.filter(item.criteria, &(&1["id"] == "m1-ash-bench/f1-note-priority/AC-check"))

    assert String.ends_with?(script, "m1-ash-bench/checks/f1.exs")
    assert Catalogue.checks_for(item.checks, item.criteria) == item.checks
  end

  test "the catalogue ticket-check probe withholds its output at the package level" do
    {:ok, item} = Catalogue.item("m1-ash-bench/f1-note-priority")
    criterion = Enum.find(item.criteria, &(&1["id"] == "m1-ash-bench/f1-note-priority/AC-check"))

    run =
      AshAcceptance.AgentRun.new!(%{
        "id" => "r",
        "agent" => "a",
        "status" => "completed",
        "checks" => [
          %{"id" => "ticket-check", "kind" => "probe", "exit" => 1, "output" => "SECRET-TEXT"}
        ]
      })

    result = AshAcceptance.AgentRun.Criterion.verdict(criterion, [run])
    assert result["verdict"] == "not_met"
    refute Enum.join(result["reasons"], " ") =~ "SECRET-TEXT"
  end

  @tag :needs_bench_dir
  test "no agent-readable ticket prompt names an expected answer the ticket prompt does not hold" do
    with_expect =
      for key <- Catalogue.keys(),
          {:ok, item} = Catalogue.item(key),
          key_split = String.split(key, "/", parts: 2),
          [set, ticket] = key_split,
          parsed =
            Path.join([Catalogue.root(), set, "tickets", ticket <> ".md"])
            |> File.read!()
            |> Catalogue.parse_ticket(),
          parsed.expect != [],
          do: {key, item, parsed}

    assert length(with_expect) == 9

    for {key, item, parsed} <- with_expect,
        clauses <- [[:check_each], Catalogue.self_check_clauses()] do
      self_check = Catalogue.self_check_prompt(item.criteria, clauses)

      answer =
        Enum.find(item.criteria, fn c ->
          String.ends_with?(c["id"], "/AC-answer")
        end)

      assert answer["wording"] == "The answer responds completely to the ticket's question."
      assert answer["version"] == 2
      answer_ids = for c <- item.criteria, Catalogue.locator_criterion?(c), do: c["id"]

      entry = %{
        "id" => answer["id"],
        "version" => answer["version"],
        "verdict" => "not_met",
        "reasons" => [
          "the answer includes #{inspect(parsed.expect)} (missing #{inspect(parsed.expect)})"
        ]
      }

      neutral =
        DoneCondition.neutral_answer_reasons(
          %{"verdict" => "not_met", "criteria" => [entry]},
          answer_ids
        )

      [sanitized] = neutral["criteria"]
      repair = Verdict.repair_prompt(neutral)

      for expected <- parsed.expect, not String.contains?(item.prompt, expected) do
        refute String.contains?(self_check, expected),
               "#{key}: expected answer #{inspect(expected)} appears in the self-check prompt"

        refute String.contains?(repair, expected),
               "#{key}: expected answer #{inspect(expected)} appears in the repair prompt"
      end

      assert sanitized["detail"] == entry["reasons"]
    end
  end

  @tag :needs_bench_dir
  test "an old stored answer wording is still rendered neutral and a person keeps the detail" do
    old = %{
      "id" => "m0-locator/t1-daemon-port-range/AC-answer",
      "version" => 1,
      "wording" => "The answer names: Harness.Daemons.Pool, 4100.",
      "observe" => [%{"type" => "locator", "expected" => ["Harness.Daemons.Pool", "4100"]}]
    }

    assert Catalogue.locator_criterion?(old)
    prompt = Catalogue.self_check_prompt([old])
    assert prompt =~ "The answer responds completely to the ticket's question."
    refute prompt =~ "Harness.Daemons.Pool"
    refute prompt =~ "4100"

    verdict =
      DoneCondition.neutral_answer_reasons(
        %{
          "verdict" => "not_met",
          "criteria" => [
            %{
              "id" => old["id"],
              "version" => 1,
              "verdict" => "not_met",
              "reasons" => [
                "the answer includes [\"Harness.Daemons.Pool\", \"4100\"] (missing [\"4100\"])"
              ]
            }
          ]
        },
        [old["id"]]
      )

    [entry] = verdict["criteria"]
    refute Enum.join(entry["reasons"], " ") =~ "4100"
    assert Enum.join(entry["detail"], " ") =~ "missing [\"4100\"]"
    refute Verdict.repair_prompt(verdict) =~ "4100"
  end

  test "recognition is by observation type or expected/matches keys, not the id suffix" do
    weird = %{
      "id" => "CUSTOM-1/not-an-answer-id",
      "version" => 2,
      "wording" => "The answer names: SECRET-ONE and SECRET-TWO.",
      "observe" => [%{"type" => "output_matches", "expected" => ["SECRET-ONE"]}]
    }

    assert Catalogue.locator_criterion?(weird)
    prompt = Catalogue.self_check_prompt([weird])
    assert prompt =~ "The answer responds completely to the ticket's question."
    refute prompt =~ "SECRET-ONE"

    verdict =
      DoneCondition.neutral_answer_reasons(
        %{
          "verdict" => "not_met",
          "criteria" => [
            %{
              "id" => weird["id"],
              "version" => 2,
              "verdict" => "not_met",
              "reasons" => ["output_matches (0) is out in run r: the answer holds SECRET-ONE"]
            }
          ]
        },
        %{weird["id"] => Catalogue.sensitive_observations(weird)}
      )

    [entry] = verdict["criteria"]
    refute Enum.join(entry["reasons"], " ") =~ "SECRET-ONE"
    assert Enum.join(entry["detail"], " ") =~ "SECRET-ONE"
  end

  test "expected or matches makes the self-check neutral whatever the observation type says" do
    facts = %{
      "id" => "M0/t2/AC-answer",
      "version" => 2,
      "wording" => "The answer names: base_url and mcp_base.",
      "observe" => [%{"type" => "facts", "expected" => ["base_url", "mcp_base"]}]
    }

    assert Catalogue.locator_criterion?(facts)
    prompt = Catalogue.self_check_prompt([facts])
    assert prompt =~ "The answer responds completely to the ticket's question."
    refute prompt =~ "base_url"
    refute prompt =~ "mcp_base"
  end

  test "a right answer in a mixed criterion is not called incomplete when only another observation fails" do
    mixed = %{
      "id" => "MIX-2/AC-mixed",
      "version" => 1,
      "wording" => "The answer responds completely to the ticket's question.",
      "observe" => [
        %{"type" => "locator", "expected" => ["SECRET-ANSWER"]},
        %{"type" => "footprint", "max_files" => 0}
      ]
    }

    verdict =
      DoneCondition.neutral_answer_reasons(
        %{
          "verdict" => "not_met",
          "criteria" => [
            %{
              "id" => mixed["id"],
              "version" => 1,
              "verdict" => "not_met",
              "reasons" => ["footprint (1) is out in run r: 1 file changed, expected 0"]
            }
          ]
        },
        %{mixed["id"] => Catalogue.sensitive_observations(mixed)}
      )

    [entry] = verdict["criteria"]
    reasons = Enum.join(entry["reasons"], " ")
    assert reasons =~ "footprint (1) is out"
    refute reasons =~ "respond"
    refute reasons =~ "incomplete"
  end

  test "a mixed criterion keeps another observation's reason in the repair turn" do
    mixed = %{
      "id" => "MIX-1/AC-mixed",
      "version" => 1,
      "wording" => "The answer responds completely to the ticket's question.",
      "observe" => [
        %{"type" => "locator", "expected" => ["SECRET-ANSWER"]},
        %{"type" => "footprint", "max_files" => 0}
      ]
    }

    verdict =
      DoneCondition.neutral_answer_reasons(
        %{
          "verdict" => "not_met",
          "criteria" => [
            %{
              "id" => mixed["id"],
              "version" => 1,
              "verdict" => "not_met",
              "reasons" => [
                "locator (0) is out in run r: the answer includes [\"SECRET-ANSWER\"] (missing [\"SECRET-ANSWER\"])",
                "footprint (1) is out in run r: 1 file changed, expected 0"
              ]
            }
          ]
        },
        %{mixed["id"] => Catalogue.sensitive_observations(mixed)}
      )

    [entry] = verdict["criteria"]
    reasons = Enum.join(entry["reasons"], " ")
    refute reasons =~ "SECRET-ANSWER"
    assert reasons =~ "footprint (1) is out"
    assert reasons =~ "expected 0"
    assert Enum.join(entry["detail"], " ") =~ "SECRET-ANSWER"
  end

  @tag :needs_bench_dir
  test "a question ticket is checked by its answer and changes nothing" do
    {:ok, item} = Catalogue.item("m1-ash-bench/l1-daemon-port-range")

    assert [
             %{
               "observe" => [
                 %{"type" => "locator", "expected" => ["Harness.Daemons.Pool", "4100"]}
               ]
             },
             %{"observe" => [%{"type" => "footprint", "max_files" => 0}]}
           ] = item.criteria

    assert item.checks == []
    assert Catalogue.self_check_prompt(item.criteria) =~ "AC-answer"
  end

  test "an unknown item is refused" do
    assert {:error, _} = Catalogue.item("m9-none/x")
    assert {:error, _} = Catalogue.item("nonsense")
  end

  test "the changes and the tree of a worktree, as an agent run records them" do
    dir = Harness.TestTmp.dir("checks")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), "a\n")
    File.write!(Path.join(dir, "lib/b.ex"), "b\n")
    on_exit(fn -> File.rm_rf!(dir) end)

    git = "git -c user.email=t@example.invalid -c user.name=t"

    {_, 0} =
      System.cmd("/bin/sh", [
        "-c",
        "cd '#{dir}' && git init -q && #{git} add -A && #{git} commit -qm init"
      ])

    File.write!(Path.join(dir, "lib/a.ex"), "a2\n")
    File.rm!(Path.join(dir, "lib/b.ex"))
    File.write!(Path.join(dir, "lib/c.ex"), "c\n")

    assert Checks.changes(dir) == [
             %{"path" => "lib/a.ex", "op" => "modify"},
             %{"path" => "lib/b.ex", "op" => "delete"},
             %{"path" => "lib/c.ex", "op" => "add"}
           ]

    assert %{"commit" => commit, "id" => tree} = Checks.tree(dir)
    assert String.length(commit) == 40 and String.length(tree) == 40

    assert {:ok, _run} =
             AgentRun.new(%{
               "id" => "r",
               "agent" => "a",
               "status" => "completed",
               "changes" => Checks.changes(dir),
               "tree" => Checks.tree(dir)
             })

    assert Checks.changes(Path.join(dir, "missing")) == nil
  end
end
