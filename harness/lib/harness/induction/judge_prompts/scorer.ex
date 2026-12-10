defmodule Harness.Induction.JudgePrompts.Scorer do
  @moduledoc "An outcome that is not the expected verdict costs one; nothing else counts."

  @behaviour AshInduction.Scorer

  @impl true
  def score_case(outcome, case, _ctx) when outcome == case.expected, do: 0
  def score_case(_outcome, _case, _ctx), do: 1
end
