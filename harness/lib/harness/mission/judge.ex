defmodule Harness.Mission.Judge do
  @moduledoc """
  The judged stage of the harness's done-condition: a criterion with no
  deterministic observation is judged over the run's evidence by
  `AshAcceptance.AgentRun.Judged`, with the acceptance judge this module loads.

  The judge is off unless configured (`config :harness, Harness.Mission.Judge,
  judge: [...]`, an `AshAcceptance.Judge` configuration); off, a judged criterion
  waits on a person, as before. `config/runtime.exs` turns it on with
  `HARNESS_MISSION_JUDGE=1`, on the local serves only:

    * stage 1 recall: `Harness.Mission.Judge.Embeddings`, the local's
      OpenAI-compatible embeddings endpoint;
    * stage 2 rerank: `Harness.Mission.Judge.LexicalReranker`, deterministic word
      overlap (the local serve serves no reranker);
    * stages 3 and 4: `AshJudgments.Acceptance` over the `:harness_judge`
      profile (the local coder model);
    * the ledger: `Harness.Mission.Judge.SpanLedger`, every decision and verdict a
      span on the run's trace, written before it is used.

  A judge that cannot load or ready (a component down, a canary failing) is not
  an answer: the criterion is `insufficient` with the reason, and the run waits
  on a person. Nothing falls back to another model.

  The loaded, readied judge is kept per configuration (`:persistent_term`), so
  its canaries run once per VM, not once per criterion.
  """

  alias AshAcceptance.AgentRun.Judged
  alias AshAcceptance.Judge, as: AcceptanceJudge
  alias AshAgent.Mission.DoneCondition

  @doc """
  The verdict entry of `criterion` over the run's evidence (see the moduledoc).

  The run's id is bound for the judge's duration (the process dictionary, handed on to
  the judge's decision tasks by `Harness.Exemplar.Judge.Chat`), so each judge call the
  chat adapter makes is journaled as a `Harness.ModelCall` row in the run's caller
  namespace and the run's cost surface includes judging.
  """
  @spec verdict(map(), Ash.Resource.record() | nil, keyword()) :: map()
  def verdict(criterion, run, opts) do
    with_judge_run(run, fn ->
      case fetch() do
        :off ->
          DoneCondition.unjudged(criterion)

        {:error, reason} ->
          insufficient(criterion, "the judge is unavailable: #{reason}")

        {:ok, judge} ->
          judge_over(judge, criterion, opts)
      end
    end)
  end

  defp with_judge_run(run, fun) do
    previous = Process.put(:harness_judge_run, run_id(run))

    try do
      fun.()
    after
      if previous == nil,
        do: Process.delete(:harness_judge_run),
        else: Process.put(:harness_judge_run, previous)
    end
  end

  defp run_id(%{id: id}) when is_binary(id), do: id
  defp run_id(_none), do: nil

  defp judge_over(judge, criterion, opts) do
    case opts[:evidence] do
      {:ok, %AshAcceptance.AgentRun{} = record} ->
        case Judged.verdict(judge, criterion, [record], tree: tree(record)) do
          {:ok, entry} -> entry
          {:error, stop} -> insufficient(criterion, Exception.message(stop))
        end

      {:error, reason} ->
        insufficient(criterion, "no evidence: #{describe(reason)}")

      _none ->
        insufficient(criterion, "no evidence to judge over")
    end
  end

  defp tree(%{tree: %{} = tree}), do: tree
  defp tree(_record), do: nil

  @doc """
  The loaded and readied judge, `:off` when none is configured, or `{:error,
  reason}` when it cannot load or ready.
  """
  @spec fetch() :: {:ok, AcceptanceJudge.t()} | :off | {:error, String.t()}
  def fetch do
    case Application.get_env(:harness, __MODULE__, [])[:judge] do
      nil ->
        :off

      config ->
        key = {__MODULE__, :erlang.phash2(config)}

        case :persistent_term.get(key, nil) do
          nil -> load(key, config)
          judge -> {:ok, judge}
        end
    end
  end

  defp load(key, config) do
    with {:ok, judge} <- AcceptanceJudge.load(config),
         {:ok, judge} <- AcceptanceJudge.ready(judge) do
      :persistent_term.put(key, judge)
      {:ok, judge}
    else
      {:error, stop} -> {:error, Exception.message(stop)}
    end
  end

  @doc "Forgets every loaded judge (configuration changes, tests)."
  @spec reset() :: :ok
  def reset do
    for {{__MODULE__, _} = key, _} <- :persistent_term.get(), do: :persistent_term.erase(key)
    :ok
  end

  defp insufficient(criterion, reason) do
    %{
      "id" => criterion["id"],
      "kind" => "judged",
      "verdict" => "insufficient",
      "reasons" => [reason]
    }
  end

  defp describe(reason) when is_binary(reason), do: reason
  defp describe(reason), do: inspect(reason)
end
