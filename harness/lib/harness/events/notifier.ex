defmodule Harness.Events.Notifier do
  @moduledoc """
  Publishes a run's boundaries (`Harness.Events`) after the write that made them has committed.

  Ash holds an action's notifications until the outermost transaction has committed, so nothing is
  published for a write that rolled back. What is published, and what is not:

    * a run's **status change** (`:run`), and its first row;
    * a **recorded step** (`:step`), once per turn, with the counts;
    * a **journaled call** (`:tool_call`), objection (`:objection`), checkpoint (`:checkpoint`) and
      a workspace's status change (`:workspace`).

  Claims, lease renewals, model calls and tokens are not: that is the hot loop, and a reader needs
  the boundaries.
  """
  use Ash.Notifier

  require Logger

  alias Harness.Events
  alias Harness.Events.Event
  alias Harness.Execution.RunMission

  # Only a run's previous status is wanted. Asking for the original data makes an update
  # non-atomic, which the fragments' own update actions are not declared to be.
  @impl true
  def requires_original_data?(Harness.Execution.Run, _action), do: true
  def requires_original_data?(_resource, _action), do: false

  @impl true
  def notify(%Ash.Notifier.Notification{} = notification) do
    notification |> events() |> Enum.each(&Events.broadcast/1)
    trigger_post_limit(notification)
  end

  # A run that just parked on its tool-call limit gets one evidence pass of
  # its mission's ExUnit checks (Harness.Mission.PostLimit), outside the
  # transaction that parked it. The run stays parked; a failure is logged and
  # never changes the run.
  defp trigger_post_limit(%{
         resource: Harness.Execution.Run,
         action: %{name: :claim_step},
         data: %{status: :waiting, blocked_on: :limit, error_code: code} = run
       })
       when code in ["envelope_tool_calls", "max_tool_calls"] do
    child = fn ->
      try do
        Harness.Mission.PostLimit.maybe_record(run)
      rescue
        e ->
          Logger.error(
            "post_limit: run #{run.id} evidence pass raised #{Exception.message(e)}; run unchanged"
          )
      end
    end

    case Task.Supervisor.start_child(Harness.Mission.PostLimit.TaskSupervisor, child) do
      {:ok, _pid} ->
        :ok

      {:error, reason} ->
        Logger.error("post_limit: could not start pass for run #{run.id}: #{inspect(reason)}")
    end
  end

  defp trigger_post_limit(_notification), do: :ok

  # A recorded step is a `:step`, and a `:run` too when it moved the run (the last turn of a run
  # ends it in the same write).
  defp events(%{resource: Harness.Execution.Run, action: %{name: :record_step}} = notification) do
    Enum.reject([step_event(notification), event(notification)], &is_nil/1)
  end

  defp events(notification), do: Enum.reject([event(notification)], &is_nil/1)

  # --- what each resource says -------------------------------------------------------------

  defp step_event(%{data: run}) do
    %Event{
      kind: :step,
      id: run.id,
      run_id: run.id,
      mission_id: mission_id(run),
      data: %{
        step_seq: run.step_seq,
        step_count: run.step_count,
        tool_call_count: run.tool_call_count
      }
    }
  end

  defp event(%{resource: Harness.Execution.Run, action: %{type: type}, data: run, changeset: cs}) do
    previous = if type == :update, do: cs.data.status

    if type == :create or run.status != previous do
      %Event{
        kind: :run,
        id: run.id,
        run_id: run.id,
        mission_id: mission_id(run),
        data: %{status: run.status, previous: previous, step_count: run.step_count}
      }
    end
  end

  defp event(%{resource: Harness.ToolCall, action: %{name: :record}, data: call}) do
    %Event{
      kind: :tool_call,
      id: call.id,
      run_id: call.run_id,
      workspace_id: call.workspace_id,
      data: %{
        seq: call.seq,
        tool: call.tool,
        status: call.status,
        exit_code: call.exit_code,
        duration_ms: call.duration_ms,
        paths: call.paths
      }
    }
  end

  defp event(%{resource: Harness.Objection, data: objection}) do
    %Event{
      kind: :objection,
      id: objection.id,
      run_id: objection.run_id,
      data: %{
        gate: objection.gate,
        severity: objection.severity,
        status: objection.status,
        path: objection.path,
        tool_call_id: objection.tool_call_id
      }
    }
  end

  defp event(%{resource: Harness.Checkpoint, data: checkpoint}) do
    %Event{
      kind: :checkpoint,
      id: checkpoint.id,
      run_id: checkpoint.run_id,
      workspace_id: checkpoint.workspace_id,
      data: %{seq: checkpoint.seq, kind: checkpoint.kind}
    }
  end

  # Every write of a workspace row is a step of its lifecycle.
  defp event(%{resource: Harness.Mission.Workspace, data: workspace}) do
    %Event{
      kind: :workspace,
      id: workspace.id,
      run_id: workspace.run_id,
      workspace_id: workspace.id,
      data: %{status: workspace.status, path: workspace.path}
    }
  end

  defp event(_other), do: nil

  defp mission_id(run) do
    case RunMission.for_run(run) do
      {:ok, %{id: id}} when is_binary(id) -> id
      _ -> nil
    end
  end
end
