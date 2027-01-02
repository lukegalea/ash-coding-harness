defmodule Harness.Mission.SelfCheckTest do
  use ExUnit.Case, async: false

  alias Harness.Induction.JudgePrompts
  alias Harness.Induction.JudgePrompts.Evidence
  alias Harness.Mission.Catalogue
  alias Harness.Mission.SelfCheck

  setup do
    Application.delete_env(:harness, :self_check_clauses)
    Application.delete_env(:harness, :self_check_evidence_path)
    System.delete_env("HARNESS_SELF_CHECK_CLAUSES")
    System.delete_env("HARNESS_SELF_CHECK_EVIDENCE")

    on_exit(fn ->
      Application.delete_env(:harness, :self_check_clauses)
      Application.delete_env(:harness, :self_check_evidence_path)
      System.delete_env("HARNESS_SELF_CHECK_CLAUSES")
      System.delete_env("HARNESS_SELF_CHECK_EVIDENCE")
    end)

    :ok
  end

  describe "clauses/0" do
    test "the default is check_each alone" do
      assert SelfCheck.clauses() == [:check_each]

      assert Catalogue.self_check_clauses() ==
               [:check_each, :keep_working_or_finish, :judged_by_hidden_checks]
    end

    test "naming all three restores the full prompt, in declared order" do
      System.put_env(
        "HARNESS_SELF_CHECK_CLAUSES",
        "judged_by_hidden_checks,keep_working_or_finish,check_each"
      )

      assert SelfCheck.clauses() ==
               [:check_each, :keep_working_or_finish, :judged_by_hidden_checks]
    end

    test "the environment names a subset, sent in declared order" do
      System.put_env("HARNESS_SELF_CHECK_CLAUSES", "judged_by_hidden_checks,check_each")

      assert SelfCheck.clauses() == [:check_each, :judged_by_hidden_checks]
    end

    test "the application env wins over the environment" do
      System.put_env("HARNESS_SELF_CHECK_CLAUSES", "check_each")
      Application.put_env(:harness, :self_check_clauses, [:keep_working_or_finish])

      assert SelfCheck.clauses() == [:keep_working_or_finish]
    end

    test "an unknown clause raises" do
      System.put_env("HARNESS_SELF_CHECK_CLAUSES", "check_each,quietly")

      assert_raise ArgumentError, ~r/unknown self-check clause/, fn -> SelfCheck.clauses() end
    end
  end

  describe "record/3" do
    test "recording is off unless a path is set — even when the ambient env carries one" do
      assert SelfCheck.evidence_path() == nil

      # the leak that contaminated the 2026-12-11 clause A/B: the bench exports
      # HARNESS_SELF_CHECK_EVIDENCE, a mission's agent runs this suite as a
      # tool call, and the ambient env silently turned recording on. Recording
      # reads Application env only, so the ambient variable must be inert.
      canary = Harness.TestTmp.dir("self-check-canary") <> ".jsonl"
      System.put_env("HARNESS_SELF_CHECK_EVIDENCE", canary)
      on_exit(fn -> System.delete_env("HARNESS_SELF_CHECK_EVIDENCE") end)

      assert SelfCheck.evidence_path() == nil
      assert SelfCheck.record("m/x", :met) == :ok
      refute File.exists?(canary)
      System.delete_env("HARNESS_SELF_CHECK_EVIDENCE")
    end

    test "a set path records one JSON line per judged criterion" do
      path = Harness.TestTmp.dir("self-check-evidence") <> ".jsonl"
      Application.put_env(:harness, :self_check_evidence_path, path)
      System.put_env("HARNESS_SELF_CHECK_CLAUSES", "check_each,judged_by_hidden_checks")

      assert SelfCheck.record("m1-ticket/X-AC-1", :met) == :ok
      assert SelfCheck.record("m1-ticket/X-AC-2", :not_met) == :ok

      table = Evidence.read(path)
      assert table[{[:check_each, :judged_by_hidden_checks], "m1-ticket/X-AC-1"}] == :met
      assert table[{[:check_each, :judged_by_hidden_checks], "m1-ticket/X-AC-2"}] == :not_met

      File.rm(path)
    end
  end

  test "evidence outside the vocabulary is no evidence, and makes no atom" do
    path = Harness.TestTmp.dir("self-check-evidence") <> ".jsonl"
    name = "synthetic_clause_#{System.unique_integer([:positive])}"
    row = &Jason.encode!(%{"clauses" => [&1], "case" => &2, "outcome" => &3})

    lines = [
      row.("check_each", "T/1", "met"),
      row.(name, "T/2", "met"),
      row.("check_each", "T/3", name),
      "not json"
    ]

    File.write!(path, Enum.join(lines, "\n"))
    assert Evidence.read(path) == %{{[:check_each], "T/1"} => :met}
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end

    System.put_env("HARNESS_SELF_CHECK_CLAUSES", name)
    assert_raise ArgumentError, ~r/unknown self-check clause/, fn -> SelfCheck.clauses() end
    assert_raise ArgumentError, fn -> String.to_existing_atom(name) end
    File.rm(path)
  end

  test "the done condition sends the selected variant" do
    System.put_env("HARNESS_SELF_CHECK_CLAUSES", "check_each")

    criteria = [%{"id" => "a", "version" => 1, "wording" => "A"}]

    prompt = Harness.Mission.DoneCondition.self_check_prompt(%{}, %{criteria: criteria})
    assert prompt =~ "check your work against each acceptance criterion"
    refute prompt =~ "keep working on it"
  end

  test "the staged verdict wrapper records every criterion entry when a path is set" do
    path = Harness.TestTmp.dir("self-check-evidence") <> ".jsonl"
    Application.put_env(:harness, :self_check_evidence_path, path)

    verdict = %{
      "verdict" => "not_met",
      "criteria" => [
        %{"id" => "T/AC-1", "version" => 1, "verdict" => "met", "stage" => "observed"},
        %{"id" => "T/AC-2", "version" => 2, "verdict" => "not_met", "stage" => "observed"},
        %{"id" => "T/AC-3", "version" => 1, "verdict" => "insufficient", "stage" => "judged"},
        %{
          "id" => "T/AC-4",
          "version" => 2,
          "verdict" => "met",
          "kind" => "judged",
          "cited" => ["atom-1"],
          "judged" => [%{"citation_error" => nil, "cited" => ["atom-1"]}]
        },
        %{
          "id" => "T/AC-5",
          "version" => 1,
          "verdict" => "insufficient",
          "kind" => "judged",
          "judged" => [%{"citation_error" => "cited [:atom-9], outside the shortlist"}]
        }
      ]
    }

    assert SelfCheck.record_verdicts(verdict, path, 2) == :ok

    table = Evidence.read(path)
    # Rows are keyed by the variant the run sent — the adopted default unless
    # a bench arm names a subset.
    clauses = SelfCheck.clauses()
    assert clauses == [:check_each]

    assert table[{clauses, "T/AC-1"}] == :met
    assert table[{clauses, "T/AC-2"}] == :not_met
    assert table[{clauses, "T/AC-3"}] == :insufficient
    assert table[{clauses, "T/AC-4"}] == :met
    assert table[{clauses, "T/AC-5"}] == :insufficient

    rows =
      path
      |> File.read!()
      |> String.split("\n", trim: true)
      |> Enum.map(&Jason.decode!/1)

    by_id = Map.new(rows, &{&1["case"], &1})

    assert by_id["T/AC-1"]["stage"] == "observed"
    assert by_id["T/AC-1"]["citation"] == nil
    assert by_id["T/AC-4"]["stage"] == "judged"
    assert by_id["T/AC-4"]["citation"] == "ok"
    assert by_id["T/AC-5"]["citation"] == "error"
    assert Map.has_key?(by_id["T/AC-1"], "stamp")
    assert by_id["T/AC-1"]["repairs"] == 2
    assert by_id["T/AC-3"]["repairs"] == 2
    assert by_id["T/AC-1"]["criterion_version"] == 1
    assert by_id["T/AC-2"]["criterion_version"] == 2

    File.rm(path)
  end

  test "newer criterion versions supersede older rows for the same case" do
    path = Harness.TestTmp.dir("self-check-versioned") <> ".jsonl"

    rows = [
      %{
        "clauses" => ["check_each"],
        "case" => "T/AC-1",
        "outcome" => "not_met",
        "criterion_version" => 1
      },
      %{
        "clauses" => ["check_each"],
        "case" => "T/AC-1",
        "outcome" => "met",
        "criterion_version" => 2
      },
      %{
        "clauses" => ["check_each"],
        "case" => "T/AC-1",
        "outcome" => "insufficient",
        "criterion_version" => 1
      }
    ]

    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")
    assert Evidence.read(path) == %{{[:check_each], "T/AC-1"} => :met}
    File.rm(path)
  end

  test "newest criterion version is chosen across clause sets and a missing version is 1" do
    path = Harness.TestTmp.dir("self-check-versioned-clauses") <> ".jsonl"

    rows = [
      %{
        "clauses" => ["check_each"],
        "case" => "T/AC-1",
        "outcome" => "met",
        "criterion_version" => 2
      },
      %{
        "clauses" => ["check_each", "judged_by_hidden_checks"],
        "case" => "T/AC-1",
        "outcome" => "not_met",
        "criterion_version" => 1
      },
      %{
        "clauses" => ["check_each"],
        "case" => "T/AC-2",
        "outcome" => "not_met"
      },
      %{
        "clauses" => ["check_each"],
        "case" => "T/AC-2",
        "outcome" => "met",
        "criterion_version" => 2
      }
    ]

    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")

    assert Evidence.read(path) == %{
             {[:check_each], "T/AC-1"} => :met,
             {[:check_each], "T/AC-2"} => :met
           }

    assert Evidence.criterion_version(%{"case" => "x"}) == 1
    File.rm(path)
  end

  test "two rows of the same version keep the last line per clause set and case" do
    path = Harness.TestTmp.dir("self-check-same-version") <> ".jsonl"

    rows = [
      %{"clauses" => ["check_each"], "case" => "T/AC-1", "outcome" => "not_met"},
      %{"clauses" => ["check_each"], "case" => "T/AC-1", "outcome" => "met"}
    ]

    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")
    assert Evidence.read(path) == %{{[:check_each], "T/AC-1"} => :met}
    File.rm(path)
  end

  test "newest_rows keeps the newest version for each case and its input order" do
    rows = [
      %{"case" => "A", "criterion_version" => 1, "outcome" => "not_met"},
      %{"case" => "B", "outcome" => "met"},
      %{"case" => "A", "criterion_version" => 2, "outcome" => "met"},
      %{"case" => "B", "criterion_version" => 2, "outcome" => "not_met"}
    ]

    assert Evidence.newest_rows(rows) == [Enum.at(rows, 2), Enum.at(rows, 3)]
  end

  test "an unreadable newest row does not fall back to an older version" do
    path = Harness.TestTmp.dir("self-check-unreadable-newest") <> ".jsonl"

    rows = [
      %{
        "clauses" => ["check_each"],
        "case" => "T/AC-1",
        "outcome" => "met",
        "criterion_version" => 1
      },
      %{
        "clauses" => ["check_each"],
        "case" => "T/AC-1",
        "outcome" => "bogus",
        "criterion_version" => 2
      }
    ]

    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")
    assert Evidence.read(path) == %{}
    assert length(Evidence.newest_rows(Enum.map(rows, & &1))) == 1
    File.rm(path)
  end

  test "unpaired cases are left out of the score for every clause set" do
    path = Harness.TestTmp.dir("self-check-unpaired") <> ".jsonl"
    subsets = JudgePrompts.clauses_subsets()
    paired_cases = for n <- 1..8, do: "paired/#{n}"

    rows =
      for clauses <- [[] | subsets], case_id <- paired_cases do
        %{"clauses" => clauses, "case" => case_id, "outcome" => "met"}
      end

    unpaired = %{
      "clauses" => [:check_each],
      "case" => "unpaired/1",
      "outcome" => "not_met"
    }

    File.write!(path, Enum.map_join(rows ++ [unpaired], "\n", &Jason.encode!/1) <> "\n")
    table = Evidence.read(path)
    assert Map.has_key?(table, {[:check_each], "unpaired/1"})
    refute Map.has_key?(Evidence.paired_table(table), {[:check_each], "unpaired/1"})

    assert Enum.all?(Map.keys(Evidence.paired_table(table)), fn {_clauses, case_id} ->
             case_id in paired_cases
           end)

    run =
      Stream.iterate(1, &(&1 + 1))
      |> Enum.find_value(fn n ->
        case Evidence.propose(path, seed: 7, split: [salt: "unpaired-v#{n}", minimum_held_out: 1]) do
          {:ok, %{partition: %{optimise: optimise}} = run} when length(optimise) >= 3 -> run
          _ -> nil
        end
      end)

    assert run != nil

    partition_ids =
      for part <- [:optimise, :calibration, :test, :audit],
          case_id <- Map.fetch!(run.partition, part),
          do: case_id

    assert "unpaired/1" not in partition_ids
    assert Enum.all?(run.evaluations, &(&1.optimise["accuracy"] == "1"))
    File.rm(path)
  end

  test "a clause set whose rows are all older versions leaves no paired cases" do
    path = Harness.TestTmp.dir("self-check-version-drops-set") <> ".jsonl"

    rows = [
      %{
        "clauses" => [:check_each],
        "case" => "a/1",
        "outcome" => "met",
        "criterion_version" => 1
      },
      %{
        "clauses" => [:check_each],
        "case" => "b/1",
        "outcome" => "met",
        "criterion_version" => 1
      },
      %{
        "clauses" => [:judged_by_hidden_checks],
        "case" => "a/1",
        "outcome" => "met",
        "criterion_version" => 2
      },
      %{
        "clauses" => [:judged_by_hidden_checks],
        "case" => "b/1",
        "outcome" => "met",
        "criterion_version" => 2
      }
    ]

    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")
    assert {:error, :no_paired_cases} = Evidence.propose(path, seed: 7)
    File.rm(path)
  end

  test "a file with no paired cases stops proposal with a reason" do
    path = Harness.TestTmp.dir("self-check-no-pairs") <> ".jsonl"

    rows = [
      %{"clauses" => [:check_each], "case" => "a/1", "outcome" => "met"},
      %{"clauses" => [:judged_by_hidden_checks], "case" => "b/1", "outcome" => "met"}
    ]

    File.write!(path, Enum.map_join(rows, "\n", &Jason.encode!/1) <> "\n")
    assert {:error, :no_paired_cases} = Evidence.propose(path, seed: 7)
    File.rm(path)
  end

  test "a recorded evidence file proposes and claims honestly" do
    path = Harness.TestTmp.dir("self-check-evidence") <> ".jsonl"

    planted = [:check_each, :judged_by_hidden_checks]
    others = Enum.reject(JudgePrompts.clauses_subsets(), &(&1 == planted))

    lines =
      for n <- 1..8 do
        [%{"clauses" => planted, "case" => "ticket/#{n}", "outcome" => "met"}] ++
          for variant <- others do
            %{"clauses" => variant, "case" => "ticket/#{n}", "outcome" => "not_met"}
          end
      end
      |> List.flatten()
      |> Enum.map(&Jason.encode!/1)
      |> Enum.join("\n")

    File.write!(path, lines <> "\n")

    run =
      Stream.iterate(1, &(&1 + 1))
      |> Enum.find_value(fn n ->
        case Evidence.propose(path,
               seed: 7,
               split: [salt: "evidence-v#{n}", minimum_held_out: 1]
             ) do
          {:ok, %{partition: %{optimise: optimise}} = run} when length(optimise) >= 3 -> run
          _other -> nil
        end
      end)

    assert run != nil

    assert hd(run.candidates).candidate["clauses"] == Enum.map(planted, &Atom.to_string/1)
    assert hd(run.evaluations).optimise["accuracy"] == "1"
    assert run.posterior.calibrated? == false
    assert hd(run.claims).level == :held_out_measurement
    assert hd(run.claims).calibrated? == false

    File.rm(path)
  end
end
