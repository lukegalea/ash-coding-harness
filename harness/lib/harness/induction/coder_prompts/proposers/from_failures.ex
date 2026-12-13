defmodule Harness.Induction.CoderPrompts.Proposers.FromFailures do
  @moduledoc """
  Every non-empty subset of the induced clause vocabulary, in vocabulary
  order. The vocabulary comes from the context (`induce/2` over the
  recorded failure history), so what is proposable is decided by the
  evidence, and the enumeration over it is exhaustive and deterministic —
  nothing here is random and nothing reads anything but its arguments.
  """

  @behaviour AshInduction.Proposer

  @impl true
  def name, do: :from_failures

  @impl true
  def propose(_parents, _cases, ctx, rng) do
    ids = Enum.map(Map.get(ctx, :clauses, []), & &1.id)
    {Enum.map(Harness.Induction.CoderPrompts.subsets(ids), &%{clauses: &1}), rng}
  end
end
