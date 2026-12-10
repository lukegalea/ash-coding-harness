defmodule Harness.Induction.FailureClusters.Space do
  @moduledoc """
  The kernel's view of the failure-cluster IR. Both unguarded callbacks are
  total; a candidate outside the budget is refused, never crashed.
  """

  @behaviour AshInduction.Space

  alias Harness.Induction.FailureClusters.Facts

  @impl true
  def root(_ctx), do: %{rules: []}

  @impl true
  def canonical_key(c),
    do: Enum.map(Map.get(c, :rules, []), &{Enum.sort(Map.get(&1, :when)), Map.get(&1, :cluster)})

  @impl true
  # Rules only, not conditions: the kernel prunes on complexity against the
  # per-case island, and the root pins that island at its own pair score, so
  # a conditioned rule would be complexity 2 and prunable before any single
  # is ever evaluated. The rule count is the budget (max_rules) that matters.
  def complexity(c, _ctx), do: length(Map.get(c, :rules, []))

  @impl true
  def valid?(c, ctx), do: Facts.valid_candidate?(c, ctx)

  @impl true
  def evaluate(c, case, _ctx),
    do: {:ok, Facts.assign(Map.get(c, :rules, []), Facts.of(case.record))}
end
