# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.Judge.Runs do
  @moduledoc """
  The owner of the judge-run table: which run a judge call belongs to.

  The acceptance cascade runs the judge in a task of its own, so a process
  dictionary set by `Harness.Mission.Judge.verdict/3` does not reach the judge's
  chat calls. A task does record its callers (`:$callers`), so `verdict/3` binds
  its process to the run id in this table and `Harness.Exemplar.Judge.Chat` finds
  the binding by walking its `$callers` chain. The owner lives in the harness's
  supervision tree, so the table outlives any single judge call.
  """

  use GenServer

  @table :harness_judge_runs

  @doc "Start the owner. Called by the harness's supervision tree."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    end

    {:ok, %{}}
  end

  @doc "Binds `run_id` (and an optional journal scope) to the calling process until `delete/0`."
  @spec put(String.t() | nil, String.t() | nil) :: :ok
  def put(run_id, scope \\ nil) when is_binary(run_id) or is_nil(run_id) do
    if :ets.whereis(@table) != :undefined,
      do: :ets.insert(@table, {self(), {run_id, scope}})

    :ok
  end

  @doc "Drops the calling process's binding, if any."
  @spec delete() :: :ok
  def delete do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table, self())
    :ok
  end

  @doc """
  The run id bound to the calling process or to one of its callers (the
  `$callers` chain the task machinery records), or nil.
  """
  @spec lookup() :: String.t() | nil
  def lookup do
    case lookup_binding() do
      {run_id, _scope} when is_binary(run_id) -> run_id
      _other -> nil
    end
  end

  @doc "The journal scope bound with the run id (for example `\"repeat\"` or `\"control\"`), or nil."
  @spec scope() :: String.t() | nil
  def scope do
    case lookup_binding() do
      {_run_id, scope} when is_binary(scope) -> scope
      _other -> nil
    end
  end

  defp lookup_binding do
    if :ets.whereis(@table) == :undefined do
      nil
    else
      pids = [self() | List.wrap(Process.get(:"$callers"))]

      Enum.find_value(pids, fn pid ->
        case :ets.lookup(@table, pid) do
          [{^pid, {run_id, scope}}] -> {run_id, scope}
          [{^pid, run_id}] when is_binary(run_id) -> {run_id, nil}
          _none -> nil
        end
      end)
    end
  end
end
