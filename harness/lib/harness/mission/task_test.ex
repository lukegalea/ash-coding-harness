defmodule Harness.Mission.TaskTest do
  @moduledoc """
  The test command a driven task declared (`Harness.Drive.Task`): the command of the mission's
  `task-test` probe, the one its `AC-check` criterion judges the result by.

  The agent's `test` tool runs `mix test`, which means nothing in a repository that is not an
  Ash project. When the run's mission declared a command, the tool runs that instead, so the
  agent can try what it will be judged by. It is read from the mission's row, what was approved.
  """

  alias Harness.Execution.{Mission, Run}

  @doc "The declared command of the run `run_id`'s mission, or `nil` when it has none."
  @spec for_run(String.t() | nil) :: String.t() | nil
  def for_run(nil), do: nil

  def for_run(run_id) do
    with {:ok, %{mission_id: mission_id}} when is_binary(mission_id) <-
           Ash.get(Run, run_id, authorize?: false),
         {:ok, mission} <- Ash.get(Mission, mission_id, authorize?: false) do
      command(mission.criteria)
    else
      _no_mission_or_unreadable -> nil
    end
  end

  @doc false
  # Public for tests: the command in a mission's criteria.
  @spec command([map()] | nil) :: String.t() | nil
  def command(criteria) do
    for criterion <- criteria || [],
        %{"type" => "probe", "check" => "task-test", "command" => command} <-
          List.wrap(criterion["observe"]),
        is_binary(command) and String.trim(command) != "" do
      command
    end
    |> List.first()
  end
end
