defmodule Harness.Induction.FailureClusters.Proposers.MinePairs do
  @moduledoc """
  Generation one: one single-condition rule per fact pair and each cluster
  the pair is seen with. `rng` passes through; nothing here is random.
  """

  @behaviour AshInduction.Proposer

  @impl true
  def name, do: :mine_pairs

  @impl true
  def propose(_parents, cases, ctx, rng) do
    candidates =
      for pair <- ctx.pairs do
        clusters =
          cases
          |> Enum.filter(fn case ->
            facts = Map.fetch!(ctx.facts, case.id)
            Map.fetch!(facts, elem(pair, 0)) == elem(pair, 1)
          end)
          |> Enum.map(& &1.cluster)
          |> Enum.uniq()

        for cluster <- ctx.clusters, cluster in clusters do
          %{rules: [%{when: [pair], cluster: cluster}]}
        end
      end
      |> List.flatten()

    {candidates, rng}
  end
end
