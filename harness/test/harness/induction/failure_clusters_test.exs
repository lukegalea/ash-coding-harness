defmodule Harness.Induction.FailureClustersTest do
  use ExUnit.Case, async: true

  alias Harness.Induction.FailureClusters
  alias Harness.Induction.FailureClusters.{Facts, Scorer, Space}

  @fail "  1) test foo (DemoTest)\n     test/demo_test.exs:12\n     Assertion with == failed\n\n3 tests, 1 failure\n"
  @compile_out "** (CompileError) lib/x.ex:3: undefined function foo/0\n"

  describe "Facts.of/1" do
    test "a failing suite reads through the pure readers" do
      facts =
        Facts.of(%{status: "failed", failure_class: :none, suite_output: @fail})

      assert facts.suite == :fail
      assert facts.compile_error == false
      assert facts.tests_failed == :some
    end

    test "a compile error reads suite :na" do
      facts = Facts.of(%{status: "failed", failure_class: :none, suite_output: @compile_out})

      assert facts.suite == :na
      assert facts.compile_error == true
      assert facts.tests_failed == :none
    end

    test "no suite output reads :na with nothing failed" do
      facts = Facts.of(%{status: "timeout", failure_class: nil})

      assert facts.suite == :na
      assert facts.compile_error == false
      assert facts.tests_failed == :none
      assert facts.failure_class == :none
    end

    test "an unknown status is refused, never guessed" do
      assert_raise ArgumentError, ~r/known :status/, fn ->
        Facts.of(%{status: "detonated", failure_class: :none})
      end
    end
  end

  test "order decides" do
    facts = %{
      status: "failed",
      failure_class: :timeout,
      suite: :fail,
      compile_error: false,
      tests_failed: :some
    }

    rules = [
      %{when: [{:failure_class, :timeout}], cluster: :timeout},
      %{when: [{:suite, :fail}], cluster: :test_fail}
    ]

    assert Facts.assign(rules, facts) == :timeout
    assert Facts.assign(Enum.reverse(rules), facts) == :test_fail
    assert Facts.assign([%{when: [{:status, "crashed"}], cluster: :env}], facts) == :unclustered
  end

  test "a rule value outside its domain is refused" do
    assert Facts.domain(:status) == ~w(completed failed timeout crashed refused env_blocked)
    assert Facts.domain(:tests_failed) == [:none, :some]
    assert Facts.domain(:bogus) == nil
  end

  # -- fixtures ---------------------------------------------------------------

  defp cluster_case(id, record, cluster) do
    %{id: id, record: record, cluster: cluster}
  end

  defp planted_cases do
    test_fail =
      for i <- 1..10 do
        failure_class = if i == 3, do: :transient, else: :none

        cluster_case(
          "tf#{i}",
          %{status: "failed", failure_class: failure_class, suite_output: @fail},
          :test_fail
        )
      end

    timeouts =
      for i <- 1..6 do
        status = if i == 2, do: "failed", else: "timeout"

        cluster_case(
          "to#{i}",
          %{status: status, failure_class: :timeout, suite_output: @fail},
          :timeout
        )
      end

    test_fail ++ timeouts
  end

  @planted %{
    rules: [
      %{when: [{:failure_class, :timeout}], cluster: :timeout},
      %{when: [], cluster: :test_fail}
    ]
  }

  test "the planted decision list is the unique exact answer" do
    cases = planted_cases()

    opts =
      Keyword.merge(FailureClusters.search_opts(),
        context: FailureClusters.context(cases, []),
        seed: 7,
        concurrency: 1
      )

    assert {:ok, search} =
             AshInduction.search(Space, FailureClusters.proposers(), Scorer, cases, opts)

    top = hd(search.candidates)
    assert top.error_score == 0

    zero_error = Enum.filter(search.candidates, &(&1.error_score == 0))
    assert Space.canonical_key(@planted) in Enum.map(zero_error, & &1.key)

    # every zero-error candidate decides the same clusters on every case
    for entry <- zero_error do
      for case <- cases do
        {:ok, prediction} = Space.evaluate(entry.candidate, case, %{})
        assert prediction == case.cluster
      end
    end
  end

  test "the space budget refuses out-of-vocabulary candidates" do
    ctx = %{facts: %{}, pairs: [], clusters: Facts.clusters(), max_rules: 3}

    # a rule on an undeclared field
    refute Space.valid?(
             %{rules: [%{when: [{:mood, :sullen}], cluster: :env}]},
             ctx
           )

    # a value outside its domain
    refute Space.valid?(
             %{rules: [%{when: [{:status, "detonated"}], cluster: :env}]},
             ctx
           )

    # a catch-all that is not last
    refute Space.valid?(
             %{
               rules: [
                 %{when: [], cluster: :test_fail},
                 %{when: [{:failure_class, :timeout}], cluster: :timeout}
               ]
             },
             ctx
           )

    # a fourth rule
    refute Space.valid?(
             %{
               rules: [
                 %{when: [{:failure_class, :timeout}], cluster: :timeout},
                 %{when: [{:failure_class, :transient}], cluster: :env},
                 %{when: [{:failure_class, :none}], cluster: :test_fail},
                 %{when: [{:suite, :fail}], cluster: :check_fail}
               ]
             },
             ctx
           )

    assert Space.valid?(@planted, ctx)
  end

  test "end to end the planted list is exact and every claim stays uncalibrated" do
    cases = planted_cases()

    assert {:ok, run_measured} =
             FailureClusters.propose(cases,
               seed: 7,
               split: [salt: "fixture.clusters.v2", minimum_held_out: 1]
             )

    assert hd(run_measured.claims).calibrated? == false
    assert Enum.any?(run_measured.evaluations, &(&1.optimise["accuracy"] == "1"))
    assert hd(run_measured.evaluations).calibration["evidence"] == "sufficient"

    assert {:ok, run} =
             FailureClusters.propose(cases, seed: 7, split: [salt: "fixture.clusters.v2"])

    assert Enum.all?(run.claims, &(&1.calibrated? == false))
    assert Enum.all?(run.claims, &(&1.level == :advisory_ordering))
  end

  test "re-execution is idempotent by digest" do
    cases = planted_cases()

    assert {:ok, one} =
             FailureClusters.propose(cases,
               seed: 7,
               split: [salt: "clusters-replay-v1", minimum_held_out: 1]
             )

    assert {:ok, two} =
             FailureClusters.propose(cases,
               seed: 7,
               split: [salt: "clusters-replay-v1", minimum_held_out: 1]
             )

    assert Enum.map(one.candidates, & &1.candidate_digest) ==
             Enum.map(two.candidates, & &1.candidate_digest)
  end

  test "the described candidate names its rules" do
    assert FailureClusters.describe(@planted) == %{
             "rules" => [
               %{
                 "when" => [%{"field" => "failure_class", "value" => "timeout"}],
                 "cluster" => "timeout"
               },
               %{"when" => [], "cluster" => "test_fail"}
             ]
           }
  end

  test "an unmatched case reads :unclustered and costs one" do
    case = %{id: "x", record: %{status: "crashed", failure_class: nil}, cluster: :env}
    assert {:ok, :unclustered} = Space.evaluate(Space.root([]), case, %{})
    assert Scorer.score_case(:unclustered, case, %{}) == 1
    assert Scorer.score_case(:env, case, %{}) == 0
  end
end
