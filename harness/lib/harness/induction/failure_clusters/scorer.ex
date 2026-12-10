defmodule Harness.Induction.FailureClusters.Scorer do
  @moduledoc """
  Cost for the failure-cluster IR, and its second island.

  `score_case/3` costs a wrong or unmatched cluster one. `structural_distance/4`
  counts only wrong assignments (an unmatched case does not count) — a
  precision island: the kernel keeps over-firing rules out of the parents
  and specific ones in, and a specific rule is what `Refine` needs.
  """

  @behaviour AshInduction.Scorer

  @impl true
  def score_case(cluster, case, _ctx) when cluster == case.cluster, do: 0
  def score_case(_cluster, _case, _ctx), do: 1

  @impl true
  def structural_distance(_candidate, predictions, cases, _ctx) do
    predictions
    |> Enum.zip(cases)
    |> Enum.count(fn {prediction, case} ->
      prediction != :unclustered and prediction != case.cluster
    end)
  end
end
