defmodule Harness.Induction.JudgePrompts do
  @moduledoc """
  The judge-prompt IR: induce which self-check clauses to send.

  The model judge's own wording is vendored and versioned; the only
  harness-owned prompt on the judging path is the self-check turn, whose
  three instruction sentences (`Harness.Mission.Catalogue.self_check_prompt/2`)
  can be sent in any subset. A candidate is exactly that: a subset of clause
  names. Cases are recorded judge outcomes — per variant, per case, the
  verdict the judge gave — with a person's expected verdict beside them.

  The cascade's thresholds (`recall_k`, `decide_k`, `shortlist_k`,
  `drop_at`) are configuration, not prompt variants; they are not tuned
  here. An unrecorded outcome is a miss, never a win: the evidence must name
  the variant and the case.
  """

  @behaviour Harness.Induction.IR

  alias Harness.Induction.IR
  alias Harness.Induction.JudgePrompts.{Scorer, Space}
  alias Harness.Induction.JudgePrompts.Proposers.EnumerateVariants

  @clauses [:check_each, :keep_working_or_finish, :judged_by_hidden_checks]

  @impl true
  def name, do: :judge_prompts

  @impl true
  def space, do: Space

  @impl true
  def proposers, do: [EnumerateVariants]

  @impl true
  def scorer, do: Scorer

  @impl true
  def search_opts,
    do: [max_generations: 1, early_stop_rounds: 0, per_case_elitism?: false, top_k_total: 7]

  @impl true
  def actual(case), do: [case.expected]

  @impl true
  def normalise(outcome), do: [outcome]

  @impl true
  def describe(c), do: %{"clauses" => Enum.map(c.clauses, &Atom.to_string/1)}

  @impl true
  def context(_optimise_cases, opts), do: %{outcomes: Keyword.fetch!(opts, :outcomes)}

  @doc """
  The clause vocabulary, in the order the renderer sends them.
  """
  @spec clauses() :: [atom()]
  def clauses, do: @clauses

  @doc "Every non-empty clause subset, in vocabulary order."
  @spec clauses_subsets() :: [[atom()]]
  def clauses_subsets do
    for bits <- 1..(2 ** length(@clauses) - 1) do
      Enum.filter(@clauses, fn clause ->
        index = Enum.find_index(@clauses, &(&1 == clause))
        Bitwise.band(bits, Bitwise.bsl(1, index)) != 0
      end)
    end
  end

  @doc """
  Run the judge-prompt IR over recorded judge outcomes. `opts[:outcomes]` is
  the evidence: `%{{clauses, case_id} => outcome}`.
  """
  @spec propose([map()], keyword()) :: {:ok, map()} | {:error, term()}
  def propose(cases, opts \\ [])

  def propose(cases, opts) when is_list(opts) do
    if Keyword.has_key?(opts, :outcomes) do
      IR.propose(__MODULE__, cases, opts)
    else
      {:error, :missing_outcomes}
    end
  end
end
