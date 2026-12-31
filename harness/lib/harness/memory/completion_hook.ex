defmodule Harness.Memory.CompletionHook do
  @moduledoc """
  The run-completion observation the memory layer needs, wired into the
  run lifecycle.

  The vendor's run engine gives the host exactly one callback into step
  execution: the optional `AshAgent.Runtime` `around_step/2`. The stepper
  wraps every *claimed* step in it, so `Harness.AgentRuntime` implements
  it by delegating here:

  1. The step runs exactly as it would without the hook — the callback's
     return value is the step's own result, unchanged.
  2. If the step's outcome completes the run, the memory extraction
     (`Harness.Memory.Extractor.extract/2`) starts in a spawned task:
     best-effort, logged on failure, never propagated into the run.

  (The `Harness.Memory.Checkpoint` compaction boundary does not exist in
  the run lifecycle yet — see that module; it is exposed, not hooked.)
  """

  require Logger

  alias Harness.Execution.Run

  # The vendor stepper calls the host runtime's `around_step/2`; we are the
  # delegated target, not a behaviour implementer (the behaviour's required
  # `loop_options/3` lives in `Harness.AgentRuntime`), so no `@impl` here.
  def around_step(run, fun) do
    result = fun.()

    try do
      observe(run, result)
    rescue
      e ->
        Logger.error(
          "memory: completion hook raised #{Exception.message(e)}; step result preserved"
        )
    end

    result
  end

  defp observe(%Run{id: run_id}, result) do
    outcome = outcome_of(result)

    if outcome in [:completed, :failed, :cancelled, :waiting] do
      Harness.Drive.Formatting.record_run(run_id)
    end

    if outcome == :completed, do: spawn_memory(run_id)
    :ok
  end

  # The stepper wraps `run_claimed/2` in a telemetry span: `result` is
  # `{{:ok, outcome} | {:error, _}, metadata}` — or, off the claimed
  # path, a bare status atom. Terminal outcomes other than completion
  # (failed, cancelled, ...) leave the memory layer alone: extraction
  # is the run-completion job.
  defp outcome_of({{:ok, outcome}, _metadata}), do: outcome
  defp outcome_of({{:error, _reason}, _metadata}), do: nil
  defp outcome_of({:ok, outcome}) when is_atom(outcome), do: outcome
  defp outcome_of({:error, _reason}), do: nil
  defp outcome_of(outcome) when is_atom(outcome), do: outcome
  defp outcome_of(_), do: nil

  # This nix Elixir build exports no `Task.spawn/1` (its `Task` is
  # yield-only; same host-toolchain class of gap as the `:open_port`
  # regression in AGENTS.md). The bare BEAM spawn is the primitive.
  defp spawn_memory(run_id) do
    :erlang.spawn(fn ->
      actor = Harness.Execution.Identity.owner_actor()

      case Harness.Memory.Extractor.extract(run_id, actor: actor) do
        {:ok, records} ->
          Logger.info("memory: #{length(records)} record(s) extracted for run #{run_id}")

        {:error, reason} ->
          Logger.warning("memory: extraction for run #{run_id} skipped: #{inspect(reason)}")
      end
    end)
  end
end
