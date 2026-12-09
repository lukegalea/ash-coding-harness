defmodule Harness.Loop.Verdicts do
  @moduledoc """
  Per-run state for the pre-model seam: the run's project-rules text, read once per
  run. A public ETS table owned by this process, bounded by `@max_runs` (the table
  is simply cleared past that size).

  (It held the last loop-guard verdict too, until the guards moved into the package:
  `AshAgent.Loop` fails a run itself, before the model call.)
  """
  use GenServer

  @table __MODULE__
  @max_runs 5_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc "The run's project-rules text, computed by `fun` on first use."
  def rules(run_id, fun) do
    if table?() do
      case :ets.lookup(@table, {:rules, run_id}) do
        [{_, text}] ->
          text

        [] ->
          if :ets.info(@table, :size) > @max_runs, do: :ets.delete_all_objects(@table)
          text = fun.()
          :ets.insert(@table, {{:rules, run_id}, text})
          text
      end
    else
      fun.()
    end
  end

  defp table?, do: :ets.whereis(@table) != :undefined
end
