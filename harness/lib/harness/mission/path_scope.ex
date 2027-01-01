defmodule Harness.Mission.PathScope do
  @moduledoc """
  The files a run may change: the `write_scope["paths"]` a person approved on its mission.

  One answer for every tool that writes (`Harness.ToolCall.Actions` asks it before the
  call runs). The globs are the `AC-scope` footprint's, matched by the same code, so a
  path a tool may change is a path the mission is judged to have changed in scope.

  | The run | It may change |
  |---|---|
  | has no mission | any file of its workspace |
  | has a mission with paths | the files they match |
  | has a mission with none | nothing |
  | has a mission nobody could read | nothing: the call is refused and says so |

  It is read from the mission's row, which is what was approved, not from the catalogue
  the mission was defined from, which may have changed since.

  ## What it does not see

  A command the workspace runs (`mix.eval`, `mix.test`, a raw `mix format`) can write where
  it likes, and no declaration says where. The mission's footprint criterion reads the
  changed files afterwards and decides on those.
  """

  alias AshAcceptance.AgentRun.Observe
  alias Harness.Execution.{Mission, Run}

  @typedoc "`nil`: the whole workspace. Otherwise the globs of the files that may change."
  @type t :: nil | [String.t()]

  @doc "The scope of the run `run_id`."
  @spec for_run(String.t() | nil) :: {:ok, t()} | {:error, {:out_of_scope, String.t()}}
  def for_run(nil), do: {:ok, nil}

  def for_run(run_id) do
    with {:ok, run} <- Ash.get(Run, run_id, authorize?: false),
         {:ok, mission} <- mission_for(run) do
      scope = mission && List.wrap((mission.write_scope || %{})["paths"])
      {:ok, scope && scope ++ judged_denials(mission)}
    else
      {:error, _error} ->
        {:error,
         {:out_of_scope,
          "the files this run may change could not be read from its mission, so nothing was changed"}}
    end
  end

  # A delegated child carries a narrowed write scope and its root run, but not the parent's
  # `mission_id`; its mission is the root run's mission, so its file tools stay inside the
  # approved scope too.
  defp mission_for(%{mission_id: id}) when is_binary(id), do: mission(id)

  defp mission_for(%{root_run_id: root_id}) when is_binary(root_id) do
    case Ash.get(Run, root_id, authorize?: false) do
      {:ok, %{mission_id: id}} -> mission(id)
      {:ok, _run} -> {:ok, nil}
      error -> error
    end
  end

  defp mission_for(%{parent_run_id: parent_id}) when is_binary(parent_id) do
    case Ash.get(Run, parent_id, authorize?: false) do
      {:ok, parent} -> mission_for(parent)
      error -> error
    end
  end

  defp mission_for(_run), do: {:ok, nil}

  defp mission(nil), do: {:ok, nil}
  defp mission(id), do: Ash.get(Mission, id, authorize?: false)

  # The judging test the run may not change: the test files the mission's
  # AC-check probe names — `mix test test/foo_test.exs` — that already exist in the
  # run's workspace. A file the probe names that does not exist yet is a deliverable,
  # not a guard, so creating it stays legal. The probe is the same bound command the
  # landing's tamper recheck compares, so the guard and the gate read one source of
  # truth, and the denial is part of what the mission's approval digest covers.
  defp judged_denials(nil), do: []

  defp judged_denials(mission) do
    with {:ok, workspace} <- workspace_of(mission),
         path when is_binary(path) <- workspace.path,
         files when files != [] <- judged_files(mission, path) do
      Enum.map(files, &("!" <> &1))
    else
      _ -> []
    end
  end

  defp judged_files(mission, workspace_path) do
    mission.criteria
    |> Enum.flat_map(fn criterion -> Map.get(criterion, "observe") || [] end)
    |> Enum.find_value(fn
      %{"type" => "probe", "check" => "task-test", "command" => command} -> command
      _ -> nil
    end)
    |> case do
      command when is_binary(command) ->
        case String.split(command) do
          ["mix", "test" | rest] ->
            rest
            |> Enum.reject(&String.starts_with?(&1, "-"))
            |> Enum.filter(&File.regular?(Path.join(workspace_path, &1)))

          _ ->
            []
        end

      _ ->
        []
    end
  end

  defp workspace_of(mission) do
    if mission.subject_type == "Harness.Mission.Workspace" do
      Ash.get(Harness.Mission.Workspace, mission.subject_id, authorize?: false)
    else
      :error
    end
  end

  @doc """
  `:ok` when `scope` covers every one of `paths` (relative to the workspace root) and none
  of them is denied, else an error for the model that names those it does not.

  A denial is a scope entry beginning with `!`: the glob that follows may not change even
  when an allow glob covers it. Denials guard what a run is judged by — its judging test —
  so the run cannot edit the file that decides whether it is done.
  """
  @spec check(t(), [String.t()]) :: :ok | {:error, {:out_of_scope, String.t()}}
  def check(nil, _paths), do: :ok

  def check(scope, paths) do
    denials = Enum.filter(scope, &String.starts_with?(&1, "!"))

    denied =
      for path <- paths,
          glob <- denials,
          Regex.match?(
            Observe.glob(String.replace_prefix(glob, "!", "")),
            path |> Path.expand("/") |> Path.relative_to("/")
          ),
          uniq: true,
          do: path

    case {Enum.reject(paths, &covers?(scope, &1)), denied} do
      {[], []} -> :ok
      {[], judged} -> {:error, {:out_of_scope, judging_refusal(judged)}}
      {outside, _} -> {:error, {:out_of_scope, refusal(scope, outside)}}
    end
  end

  defp judging_refusal(judged) do
    "these files are what this run is judged by, and a run may not change them: " <>
      Enum.join(judged, ", ")
  end

  # The commands the raw shell allows that change files, each with the flags that make it
  # only look. They write across the project, and what they name (if anything) is relative
  # to the shell's directory, so only a scope of the whole workspace admits a writing form.
  @changes_files %{
    "format" => ~w(--check-formatted --dry-run),
    "ash.codegen" => ~w(--check --dry-run),
    "deps.get" => []
  }

  @doc """
  `check/2` for a raw shell command. A command that would change files is refused unless
  `scope` is the whole workspace; the `run` tool's verbs name their files and are checked
  one by one.
  """
  @spec check_command(t(), String.t() | nil) :: :ok | {:error, {:out_of_scope, String.t()}}
  def check_command(nil, _command), do: :ok

  def check_command(scope, command) when is_binary(command) do
    with ["mix", task | args] <- String.split(command),
         {:ok, look_only} <- Map.fetch(@changes_files, task),
         false <- Enum.any?(args, &(&1 in look_only)),
         false <- "**" in scope do
      {:error, {:out_of_scope, command_refusal(scope, task)}}
    else
      _ -> :ok
    end
  end

  def check_command(_scope, _command), do: :ok

  defp command_refusal([], task), do: refusal([], ["mix #{task}"])

  defp command_refusal(scope, task),
    do:
      "\"mix #{task}\" writes across the project, and this run may change only " <>
        "#{Enum.join(scope, ", ")}. Use the run tool's verbs, which name their files."

  @doc "Whether `scope` covers `path`: a file it matches, or a directory it holds all of."
  @spec covers?(t(), String.t()) :: boolean()
  def covers?(nil, _path), do: true

  def covers?(scope, path) do
    # Expanded under a root of its own, so `./a`, `a/` and `a/../b` are what they name.
    path = path |> Path.expand("/") |> Path.relative_to("/")
    Enum.any?(scope, &(&1 == path <> "/**" or Regex.match?(Observe.glob(&1), path)))
  end

  defp refusal([], outside),
    do: "#{names(outside)}: this run's mission changes no files. Answer without an edit."

  defp refusal(scope, outside),
    do:
      "#{names(outside)}: outside the mission's write scope. This run may change " <>
        "#{Enum.join(scope, ", ")}. Reading is not limited."

  defp names(paths), do: Enum.map_join(paths, ", ", &inspect/1)
end
