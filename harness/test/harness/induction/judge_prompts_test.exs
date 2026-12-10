defmodule Harness.Induction.JudgePromptsTest do
  use ExUnit.Case, async: true

  alias Harness.Induction.JudgePrompts
  alias Harness.Induction.JudgePrompts.{Scorer, Space}
  alias Harness.Mission.Catalogue

  @criteria [
    %{"id" => "a", "version" => 1, "wording" => "A"},
    %{"id" => "b", "version" => 1, "wording" => "B"}
  ]

  @all_clauses [:check_each, :keep_working_or_finish, :judged_by_hidden_checks]

  describe "the renderer" do
    test "the default is the prompt as written, byte for byte" do
      assert Catalogue.self_check_prompt(@criteria) ==
               Catalogue.self_check_prompt(@criteria, @all_clauses)

      assert Catalogue.self_check_prompt(@criteria) ==
               "Before you finish, check your work against each acceptance criterion below. If one " <>
                 "is not met yet, keep working on it; if they all are, give your final answer again, " <>
                 "unchanged or corrected. Your answer is judged against these criteria by checks you " <>
                 "cannot run or see.\n\n- a: A\n- b: B\n"
    end

    test "no clauses renders the criteria alone" do
      assert Catalogue.self_check_prompt(@criteria, []) == "- a: A\n- b: B\n"
    end

    test "a subset keeps the declared order" do
      prompt = Catalogue.self_check_prompt(@criteria, [:check_each, :judged_by_hidden_checks])

      assert prompt ==
               "Before you finish, check your work against each acceptance criterion below. " <>
                 "Your answer is judged against these criteria by checks you cannot run or see." <>
                 "\n\n- a: A\n- b: B\n"
    end

    test "an unknown clause raises" do
      assert_raise ArgumentError, ~r/unknown self-check clause/, fn ->
        Catalogue.self_check_prompt(@criteria, [:nope])
      end
    end

    test "no criteria renders nothing" do
      assert Catalogue.self_check_prompt([], [:check_each]) == nil
    end
  end

  describe "the space" do
    test "clauses must be the vocabulary, in order, without duplicates" do
      ctx = %{outcomes: %{}}

      assert Space.valid?(%{clauses: [:check_each]}, ctx)
      assert Space.valid?(%{clauses: [:check_each, :judged_by_hidden_checks]}, ctx)
      assert Space.valid?(%{clauses: []}, ctx)

      refute Space.valid?(%{clauses: [:judged_by_hidden_checks, :check_each]}, ctx)
      refute Space.valid?(%{clauses: [:check_each, :check_each]}, ctx)
      refute Space.valid?(%{clauses: [:keep_working_or_finish, :bogus]}, ctx)
      refute Space.valid?("not a candidate", ctx)
    end
  end

  defp case_at(n) do
    %{id: "case#{n}", expected: :met}
  end

  defp cases, do: for(n <- 1..6, do: case_at(n))

  defp outcomes_table do
    planted = [:check_each, :judged_by_hidden_checks]
    other_variants = Enum.reject(JudgePrompts.clauses_subsets(), &(&1 == planted))

    planted_outcomes =
      Map.new(for case <- cases(), do: {{planted, case.id}, :met})

    other_outcomes =
      Map.new(
        for {variant, index} <- Enum.with_index(other_variants) do
          case = Enum.at(cases(), index)
          {{variant, case.id}, :not_met}
        end
      )

    Map.merge(planted_outcomes, other_outcomes)
  end

  test "the planted variant is ranked first and measured honestly" do
    planted_clauses = ["check_each", "judged_by_hidden_checks"]

    run =
      Stream.iterate(1, &(&1 + 1))
      |> Enum.find_value(fn n ->
        case JudgePrompts.propose(cases(),
               outcomes: outcomes_table(),
               seed: 7,
               split: [salt: "fixture.judge#{n}", minimum_held_out: 1]
             ) do
          {:ok, %{partition: %{optimise: optimise}} = run} when length(optimise) >= 3 -> run
          _ -> nil
        end
      end)

    assert hd(run.candidates).candidate["clauses"] == planted_clauses
    assert hd(run.evaluations).optimise["accuracy"] == "1"
    assert run.posterior.calibrated? == false
    assert hd(run.claims).level == :held_out_measurement
    assert hd(run.claims).calibrated? == false
  end

  test "no exact variant leaves the whole posterior to the out-of-model program" do
    cases = cases()

    outcomes =
      Map.new(
        for(
          variant <- JudgePrompts.clauses_subsets(),
          case <- cases,
          do: {{variant, case.id}, :not_met}
        )
      )

    assert {:ok, run} =
             JudgePrompts.propose(cases,
               outcomes: outcomes,
               seed: 7,
               split: [salt: "fixture.judge-none-v2", minimum_held_out: 1]
             )

    assert Harness.Induction.Record.decimal(run.posterior.unknown_share) == "1.0"
  end

  test "propose without outcomes is refused" do
    assert JudgePrompts.propose(cases(), seed: 7) == {:error, :missing_outcomes}
  end

  test "an unrecorded outcome is a miss, never a win" do
    case = %{id: "x", expected: :met}
    assert Scorer.score_case(:unrecorded, case, %{}) == 1
    assert Scorer.score_case(:met, case, %{}) == 0
  end

  test "the described candidate carries the declaration, not prompt text" do
    assert JudgePrompts.describe(%{clauses: [:check_each]}) == %{"clauses" => ["check_each"]}
    assert Space.canonical_key(%{clauses: [:check_each]}) == [:check_each]
    assert Space.complexity(%{clauses: [:check_each, :keep_working_or_finish]}, %{}) == 2
  end
end
