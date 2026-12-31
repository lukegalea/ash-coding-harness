defmodule Harness.Mission.PostLimit do
  @moduledoc """
  One evidence pass for a run parked on its tool-call limit.

  When a run claims a step and the claim parks it on the tool-call limit
  (`blocked_on: :limit`, `error_code: "envelope_tool_calls"` or
  `"max_tool_calls"`), the run's mission's ExUnit checks are run once and
  recorded as an evidence row. The run stays parked and is never completed or
  acceptable by this row: no verdict is written and no acceptance or landing
  reads it as one. Only ExUnit checks are run here, because they execute in
  their temporary overlay and never touch the worktree.

  Each check in the row carries `"source" => "post_limit"`. The pass is
  recorded once per run: a requeue that parks again finds the row and does not
  run the checks a second time.
  """

  require Ash.Query

  alias Harness.Execution.{Evidence, Mission, Run}
  alias Harness.Mission.{Checks, DoneCondition}

  @source "post_limit"
  @tool_limit_codes ["envelope_tool_calls", "max_tool_calls"]

  @doc """
  Run and record the mission's ExUnit checks for `run` if it is parked on the
  tool-call limit and has no post-limit row yet. Returns `:ok`, `:skip`, or
  `{:error, reason}`.
  """
  @spec maybe_record(String.t() | map()) :: :ok | :skip | {:error, term()}
  def maybe_record(run_id) when is_binary(run_id) do
    case Ash.get(Run, run_id, authorize?: false, not_found_error?: false) do
      {:ok, run} -> maybe_record(run)
      _ -> :skip
    end
  end

  def maybe_record(%{status: :waiting, blocked_on: :limit, error_code: code} = run)
      when code in @tool_limit_codes do
    :global.trans(
      {{__MODULE__, run.id}, self()},
      fn -> record_once(run) end
    )
  end

  def maybe_record(_run), do: :skip

  defp record_once(run) do
    with {:ok, mission} <- mission(run),
         %{} = workspace <- DoneCondition.workspace(run),
         specs = exunit_specs(mission, workspace.base),
         true <- specs != [],
         false <- recorded?(run.id) do
      checks =
        workspace.path
        |> Checks.run(specs)
        |> Harness.Mission.Evidence.stamp()
        |> Enum.map(&Map.put(&1, "source", @source))

      tree =
        Harness.Mission.Evidence.tree(
          Checks.tree(workspace.path),
          Checks.clean?(workspace.path)
        )

      Harness.Mission.Evidence.record(run, checks, tree)
    else
      true -> :skip
      [] -> :skip
      _no_mission_or_workspace -> :skip
      {:error, _reason} -> :skip
    end
  end

  defp mission(%{mission_id: mission_id}) when is_binary(mission_id) do
    Ash.get(Mission, mission_id, authorize?: false, not_found_error?: false)
  end

  defp mission(_run), do: :skip

  defp exunit_specs(mission, base) do
    DoneCondition.check_specs(mission, base)
    |> Enum.filter(&(&1["kind"] == "exunit"))
  end

  defp recorded?(run_id) do
    case Evidence
         |> Ash.Query.filter(run_id == ^run_id)
         |> Ash.read(authorize?: false) do
      {:ok, rows} ->
        Enum.any?(rows, fn row ->
          Enum.any?(row.checks || [], &(&1["source"] == @source))
        end)

      _ ->
        false
    end
  end
end
