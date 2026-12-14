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
         {:ok, mission} <- mission(run.mission_id) do
      {:ok, mission && List.wrap((mission.write_scope || %{})["paths"])}
    else
      {:error, _error} ->
        {:error,
         {:out_of_scope,
          "the files this run may change could not be read from its mission, so nothing was changed"}}
    end
  end

  defp mission(nil), do: {:ok, nil}
  defp mission(id), do: Ash.get(Mission, id, authorize?: false)

  @doc """
  `:ok` when `scope` covers every one of `paths` (relative to the workspace root), else an
  error for the model that names those it does not.
  """
  @spec check(t(), [String.t()]) :: :ok | {:error, {:out_of_scope, String.t()}}
  def check(nil, _paths), do: :ok

  def check(scope, paths) do
    case Enum.reject(paths, &covers?(scope, &1)) do
      [] -> :ok
      outside -> {:error, {:out_of_scope, refusal(scope, outside)}}
    end
  end

  # The commands the raw shell allows that change files, and they name none.
  @changes_files ~w(format ash.codegen deps.get)

  @doc """
  `check/2` for a raw shell command. The shell's allow-list has three that change files,
  across the whole project, so only a scope of none refuses them.
  """
  @spec check_command(t(), String.t() | nil) :: :ok | {:error, {:out_of_scope, String.t()}}
  def check_command([], command) when is_binary(command) do
    case String.split(command) do
      ["mix", task | _] when task in @changes_files -> check([], ["mix #{task}"])
      _ -> :ok
    end
  end

  def check_command(_scope, _command), do: :ok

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
