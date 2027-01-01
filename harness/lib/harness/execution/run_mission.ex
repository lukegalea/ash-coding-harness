defmodule Harness.Execution.RunMission do
  @moduledoc """
  The mission of a run, through its root run.

  A delegated child is started under its parent's mission, but the run row carries
  `root_run_id` rather than the parent's `mission_id`. Readers that need the approved mission
  (its write scope, its test command and its ExUnit check) resolve it through the root run so
  a child sees the same mission the root does.

  A run with no mission, and no root mission, has `{:ok, nil}`. An unreadable run, root or
  mission is an error: callers refuse or return no mission rather than treating it as
  unscoped.
  """

  alias Harness.Execution.{Mission, Run}

  @type run :: Run.t() | map()

  @doc "The mission of `run` (or run id), resolving a child through its root run."
  @spec for_run(String.t() | run() | nil) :: {:ok, Mission.t() | nil} | {:error, term()}
  def for_run(run_id) when is_binary(run_id) do
    case Ash.get(Run, run_id, authorize?: false) do
      {:ok, run} -> mission_for(run, MapSet.new([run.id]))
      {:error, _reason} = error -> error
    end
  end

  def for_run(%{id: id} = run) when is_binary(id), do: mission_for(run, MapSet.new([id]))
  def for_run(nil), do: {:error, :no_run}
  def for_run(_other), do: {:error, :no_run}

  defp mission_for(run, seen) do
    run_id = Map.get(run, :id)
    root_id = Map.get(run, :root_run_id)

    cond do
      is_binary(root_id) and root_id != run_id ->
        if MapSet.member?(seen, root_id) do
          {:error, :run_root_cycle}
        else
          case Ash.get(Run, root_id, authorize?: false) do
            {:ok, root} -> mission_for(root, MapSet.put(seen, root_id))
            {:error, _reason} = error -> error
          end
        end

      true ->
        own_or_parent_mission(run, seen)
    end
  end

  defp own_or_parent_mission(run, seen) do
    case Map.get(run, :mission_id) do
      mission_id when is_binary(mission_id) ->
        fetch_mission(mission_id)

      _none ->
        parent_id = Map.get(run, :parent_run_id)

        cond do
          not is_binary(parent_id) ->
            {:ok, nil}

          MapSet.member?(seen, parent_id) ->
            {:error, :run_parent_cycle}

          true ->
            case Ash.get(Run, parent_id, authorize?: false) do
              {:ok, parent} -> mission_for(parent, MapSet.put(seen, parent_id))
              {:error, _reason} = error -> error
            end
        end
    end
  end

  defp fetch_mission(mission_id) do
    case Ash.get(Mission, mission_id, authorize?: false) do
      {:ok, mission} -> {:ok, mission}
      {:error, _reason} = error -> error
    end
  end
end
