defmodule Harness.Induction.Laws do
  @moduledoc """
  The law-detector IR: induce a detector over recorded hit/miss histories.

  The IR exists already — the vendored `AshAgentTools.Laws` judge, its four
  data-only detector kinds (`:line`, `:mount`, `:window`, `:file`) and its
  validator. What is missing is where a detector *comes from*. This IR
  proposes detector candidates as data, checks each through the judge's own
  validator (`project_laws/1` — the IR's own checker is the sandbox), and
  scores each against a person-confirmed hit/miss history. A candidate is a
  conjunction of tokens that must occur (`all`) and one that suppresses
  (`none`); the tier is always `:review`, because an induced detector is a
  proposal for a person to confirm, never a verdict.

  Red lines: the laws judge never reads authorization surfaces, nothing here
  writes to the registry, and nothing adopts — a person decides.
  """

  @behaviour Harness.Induction.IR

  alias Harness.Induction.IR
  alias Harness.Induction.Laws.{Pattern, Scorer, Space}
  alias Harness.Induction.Laws.Proposers.{MineTokens, Refine}

  @impl true
  def name, do: :laws

  @impl true
  def space, do: Space

  @impl true
  def proposers, do: [MineTokens, Refine]

  @impl true
  def scorer, do: Scorer

  @impl true
  def search_opts,
    do: [max_generations: 4, early_stop_rounds: 2, proposer_cap: 400, top_k_total: 3]

  @impl true
  def actual(case), do: case.violations |> Enum.sort() |> Enum.uniq()

  @impl true
  def normalise(lines), do: lines |> Enum.sort() |> Enum.uniq()

  @impl true
  def describe(candidate) do
    %{
      "kind" => to_string(candidate.kind),
      "all" => candidate.all,
      "none" => candidate.none,
      "window" => candidate.window,
      "law" => law_as_json(candidate)
    }
  end

  @impl true
  def context(optimise_cases, _opts) do
    token_lines =
      optimise_cases
      |> Enum.flat_map(fn case ->
        case.source
        |> String.split(["\r\n", "\n"])
        |> Enum.with_index(1)
        |> Enum.flat_map(fn {line, no} -> Enum.map(Pattern.tokens(line), &{&1, case.id, no}) end)
      end)
      |> Enum.group_by(&elem(&1, 0), fn {_t, case_id, no} -> {case_id, no} end)
      |> Map.new(fn {token, positions} -> {token, MapSet.new(positions)} end)

    %{
      tokens: Pattern.vocabulary(optimise_cases, max_tokens: 48),
      token_lines: token_lines,
      kinds: [:line, :mount, :window, :file],
      windows: [3, 5, 10],
      max_atoms: 3,
      refine_parents: 6,
      refine_cap: 8
    }
  end

  @doc """
  Run the law-detector IR over recorded hit/miss histories.
  """
  @spec propose([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def propose(cases, opts \\ []), do: IR.propose(__MODULE__, cases, opts)

  @review_tier :review
  @hint "induced detector: a person decides"

  @doc """
  The registry-shaped law a candidate projects to: one detector, tier
  `:review`, so a person confirms before anything trusts it.
  """
  @spec law(map()) :: map()
  def law(candidate) do
    %{
      id: "induced",
      name: "induced-detector",
      category: :induced,
      title: "Induced detector",
      summary: "Proposed by symbolic induction; a person decides.",
      detectors: [detector(candidate)]
    }
  end

  defp detector(%{kind: kind, all: all, none: none, window: window}) do
    base = %{kind: kind, tier: @review_tier, hint: @hint}

    case kind do
      k when k in [:line, :mount] ->
        base
        |> Map.put(:pattern, pattern_for(all))
        |> Map.merge(none_key(kind, none))

      :window ->
        base
        |> Map.put(:pattern, pattern_for(all))
        |> Map.put(:none, Enum.map(none, &Pattern.regex([&1], false)))
        |> Map.put(:window, window)

      :file ->
        base
        |> Map.put(:all, Enum.map(all, &Pattern.regex([&1], true)))
        |> Map.put(:none, Enum.map(none, &Pattern.regex([&1], true)))
    end
  end

  defp pattern_for([]), do: Pattern.never_matching()
  defp pattern_for(all), do: Pattern.regex(all, false)

  defp none_key(:line, []), do: %{}
  defp none_key(:line, none), do: %{unless_next: Pattern.regex(none, false)}
  defp none_key(:mount, []), do: %{}
  defp none_key(:mount, none), do: %{guarded_by: Pattern.regex(none, false)}

  @doc "The law a candidate projects to, with every regex rendered as data."
  @spec law_as_json(map()) :: map()
  def law_as_json(candidate) do
    law = law(candidate)

    Map.update!(law, :detectors, fn detectors ->
      Enum.map(detectors, &render_regexes/1)
    end)
  end

  defp render_regexes(detector) do
    Map.new(detector, fn
      {key, %Regex{} = r} -> {key, %{"source" => r.source, "opts" => r.opts}}
      {key, value} when is_list(value) -> {key, Enum.map(value, &render_one/1)}
      {key, value} -> {key, value}
    end)
  end

  defp render_one(%Regex{} = r), do: %{"source" => r.source, "opts" => r.opts}
  defp render_one(other), do: other
end
