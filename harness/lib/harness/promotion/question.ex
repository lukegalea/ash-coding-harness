defmodule Harness.Promotion.Question do
  @moduledoc """
  One judged criterion, asked from a promotion packet: the shared reading both
  the model decoder (`Harness.Promotion.JudgeDecoder`) and the residual route
  (`Harness.Promotion.Residual`) use to call `Harness.Mission.Judge.verdict/3`
  unchanged.

  The packet payload names the criterion, the run and — when the caller has the
  done-condition's evidence in hand — the evidence to judge over:

      %{"criterion" => criterion_map, "run_id" => uuid,
        "evidence" => evidence_opts, "criterion_id" => id, "kind" => "judged"}

  `criterion_id`/`kind` are for the rule seam (the packets are journaled; a rule
  candidate reads the flat fields). The judged reader needs the criterion map
  itself.
  """

  alias Harness.Execution.Run

  @verdict_off ["insufficient", "unjudged"]

  @doc """
  Reads the packet payload and calls the judge. `{:ok, entry}` — a verdict entry
  map; `:unknown` — the judge declined (`map_verdict/1`); `{:error, reason}` — a
  packet that names nothing judgeable.
  """
  @spec ask(map()) :: {:ok, map()} | :unknown | {:error, term()}
  def ask(payload) when is_map(payload) do
    with {:ok, criterion} <- required(payload, "criterion"),
         {:ok, run} <- run(payload) do
      opts = if Map.has_key?(payload, "evidence"), do: [evidence: payload["evidence"]], else: []
      map_verdict(Harness.Mission.Judge.verdict(criterion, run, opts))
    end
  end

  def ask(other), do: {:error, {:bad_packet, {:payload, other}}}

  @doc """
  The verdict entry's own words decide the answer: `insufficient`/`unjudged`
  is the judge declining — `:unknown`, never coerced — a real verdict entry is
  `{:ok, entry}`. Anything that is not a verdict map is not an answer either.
  """
  @spec map_verdict(term()) :: {:ok, map()} | :unknown
  def map_verdict(%{"verdict" => verdict}) when verdict in @verdict_off, do: :unknown
  def map_verdict(%{"verdict" => verdict} = entry) when is_binary(verdict), do: {:ok, entry}
  def map_verdict(_other), do: :unknown

  @spec required(map(), String.t()) :: {:ok, term()} | {:error, {:bad_packet, String.t()}}
  def required(payload, key) do
    case payload[key] do
      nil -> {:error, {:bad_packet, key}}
      value -> {:ok, value}
    end
  end

  # The run: a record the caller already holds (`"run"`), or its id (`"run_id"`).
  defp run(%{"run" => %Run{} = run}), do: {:ok, run}
  defp run(%{"run" => other}) when not is_nil(other), do: {:error, {:bad_packet, {:run, other}}}
  defp run(%{"run_id" => id}) when is_binary(id), do: run_by_id(id)
  defp run(_payload), do: {:error, {:bad_packet, "run_id"}}

  defp run_by_id(id) do
    case Ash.get(Run, id, authorize?: false) do
      {:ok, run} -> {:ok, run}
      _error -> {:error, {:bad_packet, {:run_not_found, id}}}
    end
  end
end
