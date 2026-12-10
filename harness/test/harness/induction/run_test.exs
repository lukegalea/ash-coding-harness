defmodule Harness.Induction.RunTest do
  use ExUnit.Case, async: true

  alias Harness.Induction.{Run, Signals}

  @all_ids Enum.map(1..12, &"c#{String.pad_leading(Integer.to_string(&1), 2, "0")}")

  defmodule Space do
    @behaviour AshInduction.Space

    @impl true
    def root(_ctx), do: []

    @impl true
    def canonical_key(ids) when is_list(ids), do: ids

    @impl true
    def complexity(_candidate, _ctx), do: 1

    @impl true
    def valid?(_candidate, _ctx), do: true

    @impl true
    def evaluate(ids, _case, _ctx), do: {:ok, ids}
  end

  defmodule Scorer do
    @behaviour AshInduction.Scorer

    @impl true
    def score_case(ids, _case, ctx) when ids == ctx.seen, do: 0
    def score_case(_ids, _case, _ctx), do: 1
  end

  defmodule Proposer do
    @behaviour AshInduction.Proposer

    @impl true
    def name, do: :propose_ids

    @impl true
    def propose(_parents, cases, _ctx, rng), do: {[Enum.map(cases, & &1.id) |> Enum.sort()], rng}
  end

  defmodule WrongProposer do
    @behaviour AshInduction.Proposer

    @impl true
    def name, do: :propose_wrong_ids

    @impl true
    def propose(_parents, cases, _ctx, rng),
      do: {[Enum.map(cases, & &1.id) |> Enum.sort() |> Enum.concat(["zzz"])], rng}
  end

  defmodule IR do
    @behaviour Harness.Induction.IR

    @impl true
    def name, do: :laws

    @impl true
    def space, do: Space

    @impl true
    def proposers, do: [Proposer]

    @impl true
    def scorer, do: Scorer

    @impl true
    def context(optimise_cases, _opts), do: %{seen: Enum.map(optimise_cases, & &1.id)}

    @impl true
    def actual(case), do: [case.expected_ids]

    @impl true
    def normalise(prediction) when is_list(prediction), do: prediction

    @impl true
    def describe(candidate), do: %{"ids" => candidate}

    @impl true
    def search_opts, do: [max_generations: 1]
  end

  defmodule WrongIR do
    @behaviour Harness.Induction.IR

    @impl true
    def name, do: :laws

    @impl true
    def space, do: Space

    @impl true
    def proposers, do: [WrongProposer]

    @impl true
    def scorer, do: Scorer

    @impl true
    def context(optimise_cases, _opts), do: %{seen: Enum.map(optimise_cases, & &1.id)}

    @impl true
    def actual(case), do: [case.expected_ids]

    @impl true
    def normalise(prediction) when is_list(prediction), do: prediction

    @impl true
    def describe(candidate), do: %{"ids" => candidate}

    @impl true
    def search_opts, do: [max_generations: 1]
  end

  def cases do
    Enum.map(@all_ids, fn id -> %{id: id, expected_ids: @all_ids} end)
  end

  test "the learner sees only the optimise side" do
    assert {:ok, run} = Run.run(IR, cases(), seed: 7)
    assert run.posterior.calibrated? == false

    top = hd(run.candidates)
    assert top.candidate["ids"] == run.partition.optimise

    for side <- [:calibration, :test, :audit] do
      for id <- Map.fetch!(run.partition, side) do
        refute id in top.candidate["ids"]
      end
    end

    assert Enum.all?(
             run.evaluations,
             &(&1.calibration["measured"] == length(run.partition.calibration))
           )
  end

  test "under the default minimum every claim stays advisory; with a low minimum it measures" do
    assert {:ok, run} = Run.run(IR, cases(), seed: 7)

    for claim <- run.claims do
      assert claim.level == :advisory_ordering
      assert claim.calibrated? == false
      assert claim.level not in [:certified_calibration, :gated_release]
    end

    assert {:ok, run} =
             Run.run(IR, cases(), seed: 7, split: [salt: "run-test-v3", minimum_held_out: 1])

    for claim <- run.claims do
      assert claim.level == :held_out_measurement
      assert claim.calibrated? == false
    end
  end

  test "a learner with no exact candidate leaves the whole posterior to the out-of-model program" do
    assert {:ok, run} = Run.run(WrongIR, cases(), seed: 7)
    assert run.posterior.calibrated? == false
    assert is_float(run.posterior.unknown_share)
    assert Harness.Induction.Record.decimal(run.posterior.unknown_share) == "1.0"
  end

  test "duplicate ids are refused" do
    assert Run.run(IR, [%{id: "a", expected_ids: []}, %{id: "a", expected_ids: []}]) ==
             {:error, {:duplicate_ids, ["a"]}}
  end

  test "re-execution is idempotent by digest, not by signal id" do
    assert {:ok, one} =
             Run.run(IR, cases(), seed: 7, split: [salt: "replay-v2", minimum_held_out: 1])

    assert {:ok, two} =
             Run.run(IR, cases(), seed: 7, split: [salt: "replay-v2", minimum_held_out: 1])

    assert Enum.map(one.candidates, & &1.candidate_digest) ==
             Enum.map(two.candidates, & &1.candidate_digest)

    assert Enum.map(one.evaluations, & &1.corpus_digest) ==
             Enum.map(two.evaluations, & &1.corpus_digest)

    assert Enum.map(one.evaluations, & &1.signal_id) != Enum.map(two.evaluations, & &1.signal_id)
  end

  test "the split manifest rides on every evaluation" do
    assert {:ok, run} =
             Run.run(IR, cases(), seed: 7, split: [salt: "manifest-v1", minimum_held_out: 1])

    for evaluation <- run.evaluations do
      assert evaluation.split == run.partition.manifest
    end

    assert run.partition.manifest["minimum_held_out"] == 1
  end

  test "records are the four typed signals" do
    assert {:ok, run} = Run.run(IR, cases(), seed: 7)

    assert [%Signals.CandidateProposed{} | _] = run.candidates
    assert [%Signals.CandidateEvaluated{} | _] = run.evaluations
    assert [%Signals.AssuranceClaimed{} | _] = run.claims
  end
end
