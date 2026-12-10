defmodule Harness.Induction.FailureClusters.Proposers.Refine do
  @moduledoc """
  Generation two and on: refine every parent.

  Split the parent's misclassifications into unmatched (predicted nothing)
  and wrong (predicted a cluster). Unmatched cases want a rule appended:
  either the purest pair those cases carry, or — when a pure rule cannot be
  found — a catch-all for their majority cluster. Wrong cases want the
  purest-pair rule prepended, so specificity decides before the over-firing
  rule does. Purity is measured over all the optimise cases carrying the
  pair, so a pair that also matches other clusters loses to a specific one.
  """

  @behaviour AshInduction.Proposer

  alias Harness.Induction.FailureClusters.Facts

  @impl true
  def name, do: :refine

  @impl true
  def propose(parents, cases, ctx, rng) do
    children = Enum.flat_map(parents, &refine(&1, cases, ctx))
    {children, rng}
  end

  defp refine(parent, cases, ctx) do
    rules = Map.get(parent.candidate, :rules)

    {unmatched_pairs, rest_pairs} =
      parent.predictions
      |> Enum.zip(cases)
      |> Enum.split_with(fn {prediction, _case} -> prediction == :unclustered end)

    unmatched_cases = for {_prediction, case} <- unmatched_pairs, do: case

    # a wrong case predicted a cluster that is not the case's own
    wrong_cases =
      for {prediction, case} <- rest_pairs, prediction != case.cluster do
        case
      end

    children =
      if unmatched_cases != [] do
        cluster = majority_cluster(Enum.map(unmatched_cases, & &1.cluster), ctx)

        purest_child =
          with {:ok, rule} <- purest_pair(unmatched_cases, cases, ctx),
               rules = rules ++ [rule],
               true <- Facts.valid_candidate?(%{rules: rules}, ctx) do
            %{rules: rules}
          else
            _ -> nil
          end

        catch_all_child =
          with rules = rules ++ [%{when: [], cluster: cluster}],
               true <- Facts.valid_candidate?(%{rules: rules}, ctx) do
            %{rules: rules}
          else
            _ -> nil
          end

        [purest_child, catch_all_child]
      else
        []
      end

    prepend_children =
      if wrong_cases != [] do
        with {:ok, rule} <- purest_pair(wrong_cases, cases, ctx),
             rules = [rule | rules],
             true <- Facts.valid_candidate?(%{rules: rules}, ctx) do
          [%{rules: rules}]
        else
          _ -> []
        end
      else
        []
      end

    Enum.reject(children ++ prepend_children, &is_nil/1)
  end

  # The purest pair over the cases in question: ranked by purity over all the
  # optimise cases carrying the pair (descending), then support (descending),
  # then field, then value.
  defp purest_pair(cases_in_question, optimise_cases, ctx) do
    pairs =
      cases_in_question
      |> Enum.flat_map(fn case ->
        facts = Map.fetch!(ctx.facts, case.id)
        for field <- Facts.fields(), do: {field, Map.fetch!(facts, field)}
      end)
      |> Enum.uniq()

    pairs_scored =
      for pair <- pairs do
        carriers = Enum.filter(optimise_cases, &carrier?(&1, pair, ctx))
        counts = Enum.frequencies(Enum.map(carriers, & &1.cluster))

        support =
          ctx.clusters
          |> Enum.map(&Map.get(counts, &1, 0))
          |> Enum.max()

        purity = support / length(carriers)
        {pair, support, purity}
      end

    ranked =
      Enum.sort_by(pairs_scored, fn {pair, support, purity} ->
        {-purity, -support, to_string(elem(pair, 0)), to_string(elem(pair, 1))}
      end)

    case ranked do
      [{pair, _support, _purity} | _] ->
        counts =
          optimise_cases
          |> Enum.filter(&carrier?(&1, pair, ctx))
          |> Enum.map(& &1.cluster)
          |> Enum.frequencies()

        cluster =
          ctx.clusters
          |> Enum.map(&{&1, Map.get(counts, &1, 0)})
          |> Enum.filter(fn {_c, n} -> n > 0 end)
          |> Enum.max_by(fn {_c, n} -> n end)
          |> elem(0)

        {:ok, %{when: [pair], cluster: cluster}}

      [] ->
        :none
    end
  end

  defp carrier?(case, {field, value} = _pair, ctx) do
    Map.fetch!(Map.fetch!(ctx.facts, case.id), field) == value
  end

  defp majority_cluster(clusters, ctx) do
    counts = Enum.frequencies(clusters)

    ctx.clusters
    |> Enum.map(fn cluster -> {cluster, Map.get(counts, cluster, 0)} end)
    |> Enum.max_by(fn {_cluster, n} -> n end)
    |> elem(0)
  end
end
