defmodule Harness.Induction.Laws.Scorer do
  @moduledoc """
  Cost for the law-detector IR, and its second island.

  `score_case/3` is the size of the symmetric difference between the
  predicted lines and the confirmed ones. `structural_distance/4` counts the
  confirmed lines no prediction hits — a recall island: the kernel keeps the
  two detectors that miss the fewest confirmed lines as parents whatever
  their raw cost, and those are the ones `Refine` needs.
  """

  @behaviour AshInduction.Scorer

  @impl true
  def score_case(lines, case, _ctx) do
    predicted = MapSet.new(lines)
    actual = MapSet.new(case.violations)

    MapSet.size(MapSet.difference(predicted, actual)) +
      MapSet.size(MapSet.difference(actual, predicted))
  end

  @impl true
  def structural_distance(_candidate, predictions, cases, _ctx) do
    predictions
    |> Enum.zip(cases)
    |> Enum.map(fn {prediction, case} ->
      missing = MapSet.difference(MapSet.new(case.violations), MapSet.new(prediction))
      MapSet.size(missing)
    end)
    |> Enum.sum()
  end
end
