defmodule Harness.Bench.CallLevel.Journal do
  @moduledoc """
  Reads a journal dump (`scripts/call-level.sh dump`: JSONL, one row per line, `t` naming the table)
  into the run maps the call-level instruments consume. Pure but for `read/1`.

  A run map is `%{run_key, agent_key, calls: [call], model: [model_call], wall_ms: nil, resolved: nil}`:

    * `call` — `%{tool, args, result, duration_ms, step}`; `args` and `result` are the journal's raw
      JSON text; `step` is the model step the call was issued in, or nil.
    * `model_call` — `%{status, started_at, duration_us, stalled, attempt}`, ordered by start.

  **Order.** `tool_calls.recorded_at` has one-second resolution and no sequence column, so two calls
  of one fast step (or two steps of two fast model turns) share a timestamp. The step each call was
  issued in lives on the `invocations` row. `pair_steps/2` matches each call to its invocation by
  (tool, decoded arguments), first-come within identical keys, and a run whose every call found its
  step is ordered by step (stable: same-step calls keep the recorded order). A call with no
  invocation partner keeps `step: nil`, and a run with any such call keeps the recorded order.
  """

  @doc "The rows of dump files, grouped by run key: `%{run_key => run}`."
  @spec read([Path.t()]) :: %{String.t() => map()}
  def read(paths) do
    paths
    |> Enum.flat_map(fn path -> path |> File.stream!() |> Enum.to_list() end)
    |> build()
  end

  @doc "Builds the run maps from dump lines (JSON text) or already-decoded rows."
  @spec build([String.t() | map()]) :: %{String.t() => map()}
  def build(rows) do
    decoded =
      Enum.map(rows, fn
        line when is_binary(line) -> Jason.decode!(line)
        %{} = row -> row
      end)

    by_table = Enum.group_by(decoded, & &1["t"])
    by_run = fn table -> Enum.group_by(Map.get(by_table, table, []), & &1["run_key"]) end
    calls = by_run.("call")
    model = by_run.("model")
    invs = by_run.("inv")

    Map.new(Map.get(by_table, "run", []), fn run ->
      key = run["run_key"]

      {key,
       %{
         run_key: key,
         agent_key: run["agent_key"],
         status: run["status"],
         calls: calls |> Map.get(key, []) |> order_calls(Map.get(invs, key, [])),
         model:
           model |> Map.get(key, []) |> Enum.map(&model_call/1) |> Enum.sort_by(& &1.started_at),
         wall_ms: nil,
         resolved: nil
       }}
    end)
  end

  defp model_call(row) do
    %{
      status: row["status"],
      started_at: row["started_at"],
      duration_us: row["duration_us"],
      stalled: row["stalled"] == true,
      attempt: row["attempt"] || 1
    }
  end

  @doc """
  The calls of one run in step order: `rows` are the run's `call` dump rows in recorded order,
  `invs` its `inv` rows. See the moduledoc for the pairing.
  """
  @spec order_calls([map()], [map()]) :: [map()]
  def order_calls(rows, invs) do
    calls =
      rows
      |> Enum.map(fn r ->
        %{
          tool: r["tool"],
          args: r["args"],
          result: r["result"],
          duration_ms: r["duration_ms"],
          step: nil
        }
      end)
      |> pair_steps(invs)

    if calls != [] and Enum.all?(calls, & &1.step),
      do: Enum.sort_by(calls, & &1.step),
      else: calls
  end

  @doc """
  Sets each call's `step` from the run's invocations: the first unused invocation of the same tool
  whose arguments decode to the same map. Calls with no partner keep `step: nil`.
  """
  @spec pair_steps([map()], [map()]) :: [map()]
  def pair_steps(calls, invs) do
    pool =
      invs
      |> Enum.sort_by(& &1["step_seq"])
      |> Enum.group_by(&{&1["tool"], &1["args"] |> decode() |> trim()}, & &1["step_seq"])

    {paired, _pool} =
      Enum.map_reduce(calls, pool, fn call, pool ->
        key = {call.tool, call.args |> decode() |> trim()}

        case Map.get(pool, key) do
          [step | rest] -> {%{call | step: step}, Map.put(pool, key, rest)}
          _ -> {call, pool}
        end
      end)

    paired
  end

  @doc """
  Attaches the cells of the draws' TSVs to the runs: each run keyed in a TSV row's `check_detail`
  (`run=<run_key>`) gets `resolved` (the evaluator's flag) and `wall_ms`. `rows` are
  `Harness.Bench.Pool.read/1` rows. Runs no row names keep nil.
  """
  @spec attach_cells(%{String.t() => map()}, [map()]) :: %{String.t() => map()}
  def attach_cells(runs, rows) do
    cells =
      for row <- rows,
          [_, key] <- [Regex.run(~r/\brun=(bench-\S+)/, row.check_detail || "")],
          into: %{},
          do: {key, row}

    Map.new(runs, fn {key, run} ->
      case Map.get(cells, key) do
        nil ->
          {key, run}

        row ->
          {key, %{run | resolved: row.resolved == "true", wall_ms: int(row.wall_ms)}}
      end
    end)
  end

  defp int(nil), do: nil

  defp int(text) do
    case Integer.parse(text) do
      {n, _} -> n
      :error -> nil
    end
  end

  # What the Ash cast does to a string argument, applied to both sides of the pairing.
  defp trim(value) when is_binary(value), do: String.trim(value)
  defp trim(value) when is_list(value), do: Enum.map(value, &trim/1)
  defp trim(%{} = map), do: Map.new(map, fn {k, v} -> {k, trim(v)} end)
  defp trim(other), do: other

  defp decode(nil), do: nil

  defp decode(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, value} -> value
      _ -> text
    end
  end

  defp decode(other), do: other
end
