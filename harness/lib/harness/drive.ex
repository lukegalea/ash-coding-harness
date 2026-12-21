defmodule Harness.Drive do
  @moduledoc """
  Driving the harness from outside: hand it a task, follow the run, read what it did, decide.

  One module, one function per verb, each returning plain data (maps of strings, numbers and
  atoms that encode as JSON). A CLI, a front end and an orchestrating agent's skill all call
  these; none of them touches a table.

  | Verb | Does |
  |---|---|
  | `submit/2` | validates a task (`Harness.Drive.Task`), defines and approves its mission, starts the run |
  | `status/1` | where the run is: `status` and a closed `blocked_on` (`blocked_on_values/0`) |
  | `events/2` | the run's tool calls after a cursor; a caller polls with the `cursor` it was given |
  | `diff/1` | what the run changed, as a patch with its digest |
  | `verdict/1` | the done-condition's verdict per criterion, how the run ended, cost against the envelope |
  | `decide/3` | a person's decision on a run waiting for review: accept (bound to the diff digest), reject, repair |
  | `cancel/1` | cancel a run that has not finished |

  The record is the rows. Nothing here keeps state; a caller that lost its cursor reads again.

  ## Who may do what

  Every verb acts as the owner (`Harness.Execution.Identity.owner_actor/0`), the one person this
  host knows. The runtime chooses the model (`HARNESS_MODEL_KEY`, a cloud model only with its
  approval variable, checked when the runtime boots); a task cannot pick one, and one that names a
  model the runtime does not run is refused. `decide(:accept)` never applies the change to
  anything: it completes the run with its worktree left as it is, and the diff digest it was
  bound to is the one the person read.
  """

  require Ash.Query

  alias Harness.Drive.{Diff, Task}
  alias Harness.Execution.{Identity, Run, RunReadings}
  alias Harness.Mission.{Missions, Workspace}
  alias Harness.Model.Registry

  @blocked_on ~w(review approval limit model_unavailable deadline none)

  @doc """
  The `blocked_on` values `status/1` reports: `review` (a person decides the result), `approval`
  (a person approves a tool call), `limit` (an envelope meter is spent; a person extends it),
  `model_unavailable` (the run failed because the model could not be reached),
  `deadline` (the run's time ran out) and `none` (nothing waits on a person).
  """
  @spec blocked_on_values() :: [String.t()]
  def blocked_on_values, do: @blocked_on

  # --- submit -----------------------------------------------------------------------------

  @doc """
  Submit a task (a `Harness.Drive.Task`, or the text of a task file) to run in `opts[:workspace]`,
  a ready workspace's id. `{:ok, %{run_id:, mission_id:, workspace_id:}}` or `{:error, reasons}`.

  Options: `:workspace` (required), `:agent` (default `"coder"`), `:envelope` (overrides of
  `Harness.Drive.Task.envelope/0`), `:key` (the task's name; default unique).
  """
  @spec submit(String.t() | Task.t(), keyword()) :: {:ok, map()} | {:error, [String.t()]}
  def submit(task, opts) do
    actor = Identity.owner_actor()

    with {:ok, task} <- parse(task),
         :ok <- check_model(task),
         {:ok, workspace} <- workspace(Keyword.get(opts, :workspace), actor) do
      key =
        Keyword.get(opts, :key) || "t" <> Integer.to_string(System.unique_integer([:positive]))

      item = Task.to_item(task, key)

      mission_opts =
        [
          agent: Keyword.get(opts, :agent, "coder"),
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace.id
        ] ++ Keyword.get(opts, :envelope, [])

      with {:ok, mission} <- Missions.define_and_approve_item(item, mission_opts),
           {:ok, run} <- start(mission, task, workspace, key, actor) do
        {:ok, %{run_id: run.id, mission_id: mission.id, workspace_id: workspace.id}}
      else
        {:error, reason} -> {:error, [format(reason)]}
      end
    end
  end

  defp parse(%{goal: _} = task), do: {:ok, task}

  defp parse(text) when is_binary(text), do: Task.parse(text)

  defp check_model(%{model: nil}), do: :ok

  defp check_model(%{model: model}) do
    case Registry.active() do
      ^model ->
        :ok

      nil ->
        {:error, ["the task names model #{inspect(model)}; the runtime runs none by key"]}

      active ->
        {:error, ["the task names model #{inspect(model)}; the runtime runs #{inspect(active)}"]}
    end
  end

  defp workspace(nil, _actor), do: {:error, ["no workspace: submit needs one (workspace: <id>)"]}

  defp workspace(id, actor) do
    case Ash.get(Workspace, id, actor: actor) do
      {:ok, %{status: :ready} = workspace} -> {:ok, workspace}
      {:ok, %{status: status}} -> {:error, ["workspace is #{status}, not ready"]}
      {:error, _} -> {:error, ["no workspace #{inspect(id)}"]}
    end
  end

  defp start(mission, task, workspace, key, actor) do
    Ash.create(
      Run,
      %{
        agent: mission.agent_key,
        run_key: "drive-" <> key,
        input: task.goal,
        subject_type: "Harness.Mission.Workspace",
        subject_id: workspace.id,
        mission_id: mission.id
      },
      action: :start,
      actor: actor
    )
  end

  # --- status -----------------------------------------------------------------------------

  @doc "Where `run_id` is. `{:error, :not_found}` for an id that is no run."
  @spec status(String.t()) :: {:ok, map()} | {:error, :not_found | {:unavailable, String.t()}}
  def status(run_id) do
    with {:ok, run} <- fetch(run_id) do
      reading =
        case RunReadings.read([run.id]) do
          {:ok, readings} -> readings[run.id]
          _ -> nil
        end

      {:ok,
       %{
         run_id: run.id,
         status: run.status,
         blocked_on: blocked_on(run, reading),
         reading: reading && reading.reading,
         step: run.step_count,
         tool_calls: run.tool_call_count,
         repairs: run.repair_count,
         deadline_at: run.deadline_at,
         error_code: run.error_code,
         model: Registry.active()
       }}
    end
  end

  @doc false
  @spec blocked_on(map(), map() | nil) :: String.t()
  def blocked_on(%{status: :waiting, blocked_on: :review}, _reading), do: "review"

  def blocked_on(%{status: :waiting, blocked_on: on}, _reading) when on in [:budget, :limit],
    do: "limit"

  def blocked_on(%{status: :waiting, blocked_on: :human}, _reading), do: "approval"

  def blocked_on(%{status: :waiting}, %{reasons: reasons}) do
    if Enum.any?(reasons, &(&1[:code] == :needs_approval)), do: "approval", else: "none"
  end

  def blocked_on(%{status: :failed, error_code: code}, _reading) when is_binary(code) do
    cond do
      code =~ ~r/deadline/ ->
        "deadline"

      code =~ ~r/^(timeout|provider|connect|ttfb|rate_limit|overloaded|unavailable)/ ->
        "model_unavailable"

      true ->
        "none"
    end
  end

  def blocked_on(_run, _reading), do: "none"

  # --- events -----------------------------------------------------------------------------

  @doc """
  The run's tool calls with `seq` after `since` (default 0), oldest first, and a `cursor` to pass
  back. Delivery over `Harness.Events` is at most once; these are the journal's rows, so a
  caller that polls misses nothing.
  """
  @spec events(String.t(), non_neg_integer()) :: {:ok, map()} | {:error, :not_found}
  def events(run_id, since \\ 0) when is_integer(since) and since >= 0 do
    with {:ok, run} <- fetch(run_id) do
      rows =
        Harness.ToolCall
        |> Ash.Query.filter(run_id == ^run.id and seq > ^since)
        |> Ash.Query.sort(seq: :asc)
        |> Ash.Query.limit(500)
        |> Ash.read!(actor: Identity.owner_actor())

      events =
        for r <- rows,
            do: %{
              seq: r.seq,
              tool: r.tool,
              status: r.status,
              exit_code: r.exit_code,
              at: r.recorded_at
            }

      {:ok,
       %{
         run_id: run.id,
         events: events,
         cursor: events |> List.last() |> then(&((&1 && &1.seq) || since)),
         status: run.status
       }}
    end
  end

  # --- diff, verdict ----------------------------------------------------------------------

  @doc "What the run changed in its workspace, with the digest `decide(:accept)` binds."
  @spec diff(String.t()) :: {:ok, map()} | {:error, term()}
  def diff(run_id) do
    with {:ok, run} <- fetch(run_id),
         {:ok, workspace} <- run_workspace(run),
         {:ok, diff} <- Diff.read(workspace.path, workspace.base) do
      scope = scope(run)

      {:ok,
       Map.merge(diff, %{
         run_id: run.id,
         outside_scope: Diff.outside_scope(diff.files, scope)
       })}
    end
  end

  @doc "The done-condition's verdict, how the run ended, and what it cost against its envelope."
  @spec verdict(String.t()) :: {:ok, map()} | {:error, :not_found}
  def verdict(run_id) do
    with {:ok, run} <- fetch(run_id) do
      mission = mission(run)
      verdict = run.verdict || %{}

      {:ok,
       %{
         run_id: run.id,
         verdict: verdict["verdict"],
         criteria:
           for c <- verdict["criteria"] || [] do
             %{id: c["id"], verdict: c["verdict"], detail: c["detail"] || c["reason"]}
           end,
         decision: verdict["decision"],
         ended: %{status: run.status, error_code: run.error_code, repairs: run.repair_count},
         cost: %{
           tool_calls: run.tool_call_count,
           tool_calls_limit: mission && mission.max_tool_calls,
           tokens: run.budget_spent,
           tokens_limit: mission && mission.max_prompt_tokens
         }
       }}
    end
  end

  # --- decide, cancel ---------------------------------------------------------------------

  @doc """
  A person's decision on a run waiting for review.

    * `:accept`, with `digest:` the digest `diff/1` returned: refused when the worktree has moved
      since, so a diff nobody read is never approved. Completes the run with the answer it holds.
    * `:reject`, with `reason:`: fails the run as rejected.
    * `:repair`, with `note:`: queues the run again with the note as a repair turn.

  `{:ok, status}` after the decision, or `{:error, reason}`.
  """
  @spec decide(String.t(), :accept | :reject | :repair, keyword()) ::
          {:ok, map()} | {:error, term()}
  def decide(run_id, decision, opts \\ [])

  def decide(run_id, :accept, opts) do
    with {:ok, run} <- fetch(run_id),
         :ok <- bound_to_diff(run, opts[:digest]) do
      apply_decision(run, :accept, opts[:note])
    end
  end

  def decide(run_id, :reject, opts) do
    with {:ok, run} <- fetch(run_id),
         :ok <- require_text(opts[:reason], :reason_required) do
      apply_decision(run, :reject, opts[:reason])
    end
  end

  def decide(run_id, :repair, opts) do
    with {:ok, run} <- fetch(run_id),
         :ok <- require_text(opts[:note], :note_required) do
      apply_decision(run, :repair, opts[:note])
    end
  end

  defp require_text(text, error) when is_binary(text) do
    if String.trim(text) == "", do: {:error, error}, else: :ok
  end

  defp require_text(_text, error), do: {:error, error}

  defp bound_to_diff(_run, nil), do: {:error, :digest_required}

  defp bound_to_diff(run, digest) do
    with {:ok, %{digest: current}} <- diff(run.id) do
      if current == digest, do: :ok, else: {:error, {:diff_changed, current}}
    end
  end

  defp apply_decision(run, decision, note) do
    run
    |> Ash.Changeset.for_update(:decide, %{decision: decision, note: note},
      actor: Identity.owner_actor()
    )
    |> Ash.update()
    |> case do
      {:ok, run} -> {:ok, %{run_id: run.id, status: run.status, decision: decision}}
      {:error, error} -> {:error, {:not_decidable, format(error)}}
    end
  end

  @doc "Cancel a run that has not finished."
  @spec cancel(String.t()) :: {:ok, map()} | {:error, term()}
  def cancel(run_id) do
    with {:ok, run} <- fetch(run_id) do
      run
      |> Ash.Changeset.for_update(:request_cancel, %{}, actor: Identity.owner_actor())
      |> Ash.update()
      |> case do
        {:ok, run} -> {:ok, %{run_id: run.id, status: run.status}}
        {:error, error} -> {:error, {:not_cancellable, format(error)}}
      end
    end
  end

  # --- reads ------------------------------------------------------------------------------

  # Only a missing run is `:not_found`; a database that cannot be read is `:unavailable`, so a caller
  # does not conclude a run does not exist from a runtime that cannot see its rows.
  defp fetch(run_id) do
    case Ash.get(Run, run_id, actor: Identity.owner_actor()) do
      {:ok, run} ->
        {:ok, run}

      {:error, %Ash.Error.Invalid{errors: errors} = error} ->
        if missing?(errors),
          do: {:error, :not_found},
          else: {:error, {:unavailable, format(error)}}

      {:error, error} ->
        {:error, {:unavailable, format(error)}}
    end
  end

  defp missing?(errors) do
    Enum.any?(errors, fn
      %Ash.Error.Query.NotFound{} -> true
      %Ash.Error.Invalid.InvalidPrimaryKey{} -> true
      _ -> false
    end)
  end

  defp run_workspace(%{subject_type: type, subject_id: id})
       when type in ["Harness.Mission.Workspace", "Elixir.Harness.Mission.Workspace"] and
              is_binary(id) do
    case Ash.get(Workspace, id, actor: Identity.owner_actor()) do
      {:ok, workspace} -> {:ok, workspace}
      {:error, _} -> {:error, :no_workspace}
    end
  end

  defp run_workspace(_run), do: {:error, :no_workspace}

  defp mission(%{mission_id: nil}), do: nil

  defp mission(%{mission_id: id}) do
    case Ash.get(Harness.Execution.Mission, id, actor: Identity.owner_actor()) do
      {:ok, mission} -> mission
      _ -> nil
    end
  end

  defp scope(run) do
    case mission(run) do
      %{write_scope: %{"paths" => paths}} when is_list(paths) -> paths
      _ -> []
    end
  end

  defp format(%{__exception__: true} = error), do: Exception.message(error)
  defp format(other) when is_binary(other), do: other
  defp format(other), do: inspect(other)
end
