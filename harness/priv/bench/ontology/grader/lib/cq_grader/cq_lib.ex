defmodule CqGrader.CqLib do
  @moduledoc """
  The CQ set library kept beside the templates (`../cq/cq_lib.exs`: templates, roots,
  the acceptance lock and run-record admission), loaded into this VM on first use.

  It is a script, not a compiled dependency, so its modules are reached through
  `apply/3` here and nowhere else. `modules/0` lists what loading it defined, which
  `CqGrader.Isolation` accepts as the grader's own code.
  """

  @path Path.expand("../../../cq/cq_lib.exs", __DIR__)
  @external_resource @path

  @run_record :"Elixir.Harness.Bench.Cq.RunRecord"
  @template :"Elixir.Harness.Bench.Cq.Template"
  @lock :"Elixir.Harness.Bench.Cq.Lock"
  @root :"Elixir.Harness.Bench.Cq.Root"

  @doc "The path of the library."
  @spec path() :: Path.t()
  def path, do: @path

  @doc "Loads the library once; returns the modules it defined."
  @spec load!() :: [module()]
  def load! do
    case :persistent_term.get({__MODULE__, :modules}, nil) do
      nil ->
        modules = @path |> Code.compile_file() |> Enum.map(&elem(&1, 0))
        :persistent_term.put({__MODULE__, :modules}, modules)
        modules

      modules ->
        modules
    end
  end

  @doc "The modules loading the library defined (`[]` before it is loaded)."
  @spec modules() :: [module()]
  def modules, do: :persistent_term.get({__MODULE__, :modules}, [])

  @doc "The roots at `dirs`, loaded, locked and merged, with `key_root` (see `cq_lib.exs`)."
  @spec context([Path.t()], Path.t()) :: {:ok, map()} | {:error, [String.t()]}
  def context(dirs, key_root), do: call(@run_record, :context, [dirs, key_root])

  @doc "Every record admitted or refused, in input order (see `cq_lib.exs`)."
  @spec admit_all([term()], map()) :: %{admitted: [map()], refused: [{term(), [String.t()]}]}
  def admit_all(records, ctx), do: call(@run_record, :admit_all, [records, ctx])

  @doc "A run record for one draw (see `cq_lib.exs`)."
  @spec build_record(map(), map(), String.t(), map(), String.t(), String.t()) ::
          {:ok, map()} | {:error, [String.t()]}
  def build_record(ctx, entry, run_id, draw, key_file, oracle_version),
    do: call(@run_record, :build, [ctx, entry, run_id, draw, key_file, oracle_version])

  @doc "What is wrong with `record` as a template (`cq.schema.json`); `[]` when nothing."
  @spec template_problems(term()) :: [String.t()]
  def template_problems(record), do: call(@template, :problems, [record])

  @doc "Whether a loaded root's lock records exactly its templates (see `cq_lib.exs`)."
  @spec lock_current(map()) :: :ok | {:error, [String.t()]}
  def lock_current(root), do: call(@lock, :current?, [root])

  @doc "The probe check id a template's criterion reads."
  @spec check_id(String.t()) :: String.t()
  def check_id(cq), do: call(@template, :check_id, [cq])

  @doc "The agent-run criterion a template is locked as."
  @spec criterion(map(), String.t()) :: map()
  def criterion(template, item), do: call(@template, :criterion, [template, item])

  @doc "The root at `dir` (see `cq_lib.exs`)."
  @spec load_root(Path.t()) :: {:ok, map()} | {:error, [String.t()]}
  def load_root(dir), do: call(@root, :load, [dir])

  @doc "Writes the lock of a loaded root (see `cq_lib.exs`)."
  @spec write_lock(map()) :: :ok | {:error, [String.t()]}
  def write_lock(root), do: call(@lock, :write, [root])

  defp call(module, fun, args) do
    load!()
    apply(module, fun, args)
  end
end
