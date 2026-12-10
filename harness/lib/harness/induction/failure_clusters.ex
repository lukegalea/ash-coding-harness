defmodule Harness.Induction.FailureClusters do
  @moduledoc """
  The failure-cluster IR: induce the first decision rules over recorded,
  person-attributed failures.

  A candidate is an ordered decision list — the first rule whose conditions
  all match decides the cluster; the recorded order carries the meaning
  (`suite: :fail` with `failure_class: :timeout` is a timeout, not a test
  failure, and the list says so). Clusters are the bench's nine attribution
  classes; nothing here invents a class or re-attributes a recorded one —
  the cases carry a person's attribution and the learner may only imitate
  it. Nothing adopts: the list is a proposal for a person to read.
  """

  @behaviour Harness.Induction.IR

  alias Harness.Induction.FailureClusters.Facts
  alias Harness.Induction.FailureClusters.{Scorer, Space}
  alias Harness.Induction.FailureClusters.Proposers.{MinePairs, Refine}
  alias Harness.Induction.IR

  @impl true
  def name, do: :failure_clusters

  @impl true
  def space, do: Space

  @impl true
  def proposers, do: [MinePairs, Refine]

  @impl true
  def scorer, do: Scorer

  @impl true
  def search_opts, do: [max_generations: 4, early_stop_rounds: 2, proposer_cap: 200]

  @impl true
  def actual(case), do: [case.cluster]

  @impl true
  def normalise(cluster), do: [cluster]

  @impl true
  def describe(c) do
    %{
      "rules" =>
        Enum.map(c.rules, fn rule ->
          %{
            "when" =>
              Enum.map(rule.when, fn {field, value} ->
                %{"field" => to_string(field), "value" => to_string(value)}
              end),
            "cluster" => to_string(rule.cluster)
          }
        end)
    }
  end

  @impl true
  def context(optimise_cases, _opts) do
    facts = Map.new(optimise_cases, fn case -> {case.id, Facts.of(case.record)} end)

    pairs =
      facts
      |> Map.values()
      |> Enum.flat_map(fn fact ->
        for field <- Facts.fields(), do: {field, Map.fetch!(fact, field)}
      end)
      |> Enum.uniq()
      |> Enum.sort()

    %{facts: facts, pairs: pairs, clusters: Facts.clusters(), max_rules: 3}
  end

  @doc """
  Run the failure-cluster IR over recorded, attributed failures.
  """
  @spec propose([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def propose(cases, opts \\ []), do: IR.propose(__MODULE__, cases, opts)
end
