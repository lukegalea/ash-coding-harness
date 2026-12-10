defmodule Harness.Induction.Laws.Proposers.Refine do
  @moduledoc """
  Generation two and on: refine the kernel's parents.

  From each parent's own predictions, read what it missed (confirmed lines
  with no hit) and where it over-fired (hits on unconfirmed lines). A missed
  line wants a token added to `all`; an over-fired line wants a suppressor
  token added to `none` — read from the positions this kind's suppression
  actually looks at (the next line for `:line`, the window for `:window`,
  the whole case for `:mount` and `:file`). Ranked by occurrence, capped, so
  the batch stays bounded.
  """

  @behaviour AshInduction.Proposer

  alias Harness.Induction.Laws.Space

  @impl true
  def name, do: :refine

  @impl true
  def propose(parents, cases, ctx, rng) do
    children =
      parents
      |> Enum.take(ctx.refine_parents)
      |> Enum.flat_map(&refine(&1, cases, ctx))
      |> Enum.uniq_by(&Space.canonical_key/1)

    {children, rng}
  end

  defp refine(parent, cases, ctx) do
    candidate = parent.candidate
    used = length(candidate.all) + length(candidate.none)

    {false_negatives, false_positives} =
      parent.predictions
      |> Enum.zip(cases)
      |> Enum.map(fn {prediction, case} ->
        predicted = MapSet.new(prediction)
        actual = MapSet.new(case.violations)

        {MapSet.difference(actual, predicted) |> MapSet.to_list(),
         MapSet.difference(predicted, actual) |> MapSet.to_list()}
      end)
      |> Enum.unzip()

    fn_lines =
      cases
      |> Enum.zip(false_negatives)
      |> Enum.flat_map(fn {case, lines} -> Enum.map(lines, &{case.id, &1}) end)

    fp_positions =
      cases
      |> Enum.zip(false_positives)
      |> Enum.flat_map(fn {case, false_positives} ->
        positions =
          case candidate.kind do
            :line -> Enum.map(false_positives, &(&1 + 1))
            :window -> for fp <- false_positives, offset <- 0..candidate.window, do: fp + offset
            _kind -> Enum.to_list(1..line_count(case))
          end

        Enum.map(positions, &{case.id, &1})
      end)

    add_tokens = ranked_tokens(fn_lines, ctx.token_lines, ctx.refine_cap)
    suppress_tokens = ranked_tokens(fp_positions, ctx.token_lines, ctx.refine_cap)

    add_children =
      for token <- add_tokens,
          used < ctx.max_atoms and token not in candidate.all do
        %{candidate | all: candidate.all ++ [token]}
      end

    suppress_children =
      for token <- suppress_tokens,
          used < ctx.max_atoms and token not in candidate.none do
        %{candidate | none: candidate.none ++ [token]}
      end

    add_children ++ suppress_children
  end

  defp line_count(case), do: case.source |> String.split(["\r\n", "\n"]) |> length()

  # Tokens present at any of the positions, ranked by how many positions they
  # occupy (descending), then lexically. Positions outside the recorded lines
  # (a last line's `next`) match nothing.
  defp ranked_tokens(positions, token_lines, cap) do
    counted =
      positions
      |> Enum.flat_map(fn position ->
        for {token, set} <- token_lines, MapSet.member?(set, position), do: token
      end)

    counted
    |> Enum.frequencies()
    |> Enum.sort_by(fn {token, n} -> {-n, token} end)
    |> Enum.take(cap)
    |> Enum.map(&elem(&1, 0))
  end
end
