defmodule Harness.Induction.JudgePrompts.Proposers.EnumerateVariants do
  @moduledoc """
  Every non-empty clause subset, in vocabulary order. Three clauses give
  seven variants; the space is enumerable, so nothing here is random.
  """

  @behaviour AshInduction.Proposer

  alias Harness.Induction.JudgePrompts

  @impl true
  def name, do: :enumerate_variants

  @impl true
  def propose(_parents, _cases, _ctx, rng) do
    {Enum.map(Harness.Induction.JudgePrompts.clauses_subsets(), &%{clauses: &1}), rng}
  end
end
