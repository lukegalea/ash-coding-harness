defmodule Harness.Telemetry.Scorecard do
  @moduledoc """
  A run's scorecard, derived from its spans and its tool-call journal
  (engine path §2.1, "what the engine reads back").

  Figures:

    * `cache_hit_ratio`: cached prompt tokens over prompt tokens;
    * `prompt_tokens_per_call` and `context_growth` (first, last, max
      prompt tokens and the mean growth per call);
    * `tool_time_share` and `model_time_share` of the run's wall time;
    * `repeated_calls`: tool calls identical (tool and args) to an earlier
      one;
    * `reads_before_first_edit` (and `edited?`);
    * `untraced_us` / `untraced_share`: wall time no span covers, a blind
      spot the engine reports instead of accepting (target under 10%);
    * `cost_usd` and `served`: for a run started under a model registry key
      , the summed list-price cost of its model calls and the distinct
      `{model, provider}` pairs that served them (nil and `[]` otherwise).

  # GAP: span store/capture belongs in an ash_agent fragment (AGT ticket)
  """
  require Ash.Query

  alias Harness.Telemetry.Span

  @edit_tools ~w(ash_edit edit write write_file edit_file)

  @doc "The scorecard of the run `run_id`."
  @spec for_run(String.t()) :: map()
  def for_run(run_id) do
    actor = Harness.Execution.Identity.owner_actor()
    trace = trace_of(run_id, actor)
    spans = spans(trace)
    calls = tool_calls(run_id, actor)
    compute(spans, calls) |> Map.merge(%{run_id: run_id, trace_id: trace})
  end

  @doc "The spans of `trace_id`, oldest first."
  @spec spans(String.t() | nil) :: [map()]
  def spans(nil), do: []

  def spans(trace_id) do
    Span
    |> Ash.Query.for_read(:for_trace, %{trace_id: trace_id})
    |> Ash.read!(authorize?: false)
  end

  @doc false
  # Pure: the scorecard of `spans` (maps with start_us/end_us/name/attributes)
  # and `calls` (maps with tool/args/duration_ms, in order).
  def compute(spans, calls) do
    models = Enum.filter(spans, &String.starts_with?(&1.name, "chat "))
    inputs = Enum.map(models, &(attr(&1, "gen_ai.usage.input_tokens") || 0))
    input = Enum.sum(inputs)

    cached =
      models |> Enum.map(&(attr(&1, "gen_ai.usage.cache_read.input_tokens") || 0)) |> Enum.sum()

    output = models |> Enum.map(&(attr(&1, "gen_ai.usage.output_tokens") || 0)) |> Enum.sum()

    {wall_start, wall_end} =
      case spans do
        [] -> {0, 0}
        _ -> {Enum.min_by(spans, & &1.start_us).start_us, Enum.max_by(spans, & &1.end_us).end_us}
      end

    wall = wall_end - wall_start
    covered = covered_us(spans)
    model_time = models |> Enum.map(&(&1.end_us - &1.start_us)) |> Enum.sum()

    tool_time =
      case calls do
        [] ->
          spans
          |> Enum.filter(&String.starts_with?(&1.name, "execute_tool"))
          |> Enum.map(&(&1.end_us - &1.start_us))
          |> Enum.sum()

        _ ->
          calls |> Enum.map(&((&1.duration_ms || 0) * 1000)) |> Enum.sum()
      end

    first_edit = Enum.find_index(calls, &(&1.tool in @edit_tools))

    %{
      spans: length(spans),
      errors: Enum.count(spans, &(&1.status == :error)),
      model_calls: length(models),
      prompt_tokens: input,
      cached_tokens: cached,
      output_tokens: output,
      cache_hit_ratio: ratio(cached, input),
      prompt_tokens_per_call: if(models == [], do: nil, else: div(input, length(models))),
      context_growth: growth(inputs),
      wall_us: wall,
      model_time_share: ratio(model_time, wall),
      tool_calls: length(calls),
      tool_time_share: ratio(tool_time, wall),
      repeated_calls: repeated(calls),
      edited?: first_edit != nil,
      reads_before_first_edit: first_edit || length(calls),
      untraced_us: max(wall - covered, 0),
      untraced_share: ratio(max(wall - covered, 0), wall),
      cost_usd: cost_usd(models),
      served: served(models),
      dropped_spans: Harness.Telemetry.Writer.dropped()
    }
  end

  defp cost_usd(models) do
    case models |> Enum.map(&attr(&1, "harness.cost.micro_usd")) |> Enum.reject(&is_nil/1) do
      [] -> nil
      micro -> Float.round(Enum.sum(micro) / 1_000_000, 4)
    end
  end

  defp served(models) do
    models
    |> Enum.map(
      &{attr(&1, "harness.model.served_model"), attr(&1, "harness.model.served_provider")}
    )
    |> Enum.reject(&(&1 == {nil, nil}))
    |> Enum.uniq()
  end

  defp trace_of(run_id, actor) do
    case Ash.get(Harness.Execution.Run, run_id, actor: actor) do
      {:ok, run} -> Harness.Telemetry.trace_id(run)
      _ -> Harness.Telemetry.trace_id(run_id)
    end
  end

  defp tool_calls(run_id, actor) do
    Harness.ToolCall
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(seq: :asc, recorded_at: :asc)
    |> Ash.read!(actor: actor)
  rescue
    _ -> []
  end

  # The total length of the union of the spans' intervals.
  defp covered_us(spans) do
    spans
    |> Enum.map(&{&1.start_us, &1.end_us})
    |> Enum.sort()
    |> Enum.reduce({0, nil}, fn
      {s, e}, {acc, nil} -> {acc, {s, e}}
      {s, e}, {acc, {cs, ce}} when s <= ce -> {acc, {cs, max(ce, e)}}
      {s, e}, {acc, {cs, ce}} -> {acc + (ce - cs), {s, e}}
    end)
    |> case do
      {acc, nil} -> acc
      {acc, {cs, ce}} -> acc + (ce - cs)
    end
  end

  defp growth([]), do: nil

  defp growth(inputs) do
    first = hd(inputs)
    last = List.last(inputs)
    n = length(inputs)

    %{
      first: first,
      last: last,
      max: Enum.max(inputs),
      per_call: if(n > 1, do: div(last - first, n - 1), else: 0)
    }
  end

  defp repeated(calls) do
    {_seen, count} =
      Enum.reduce(calls, {MapSet.new(), 0}, fn c, {seen, n} ->
        key = {c.tool, c.args}
        if MapSet.member?(seen, key), do: {seen, n + 1}, else: {MapSet.put(seen, key), n}
      end)

    count
  end

  defp ratio(_num, 0), do: nil
  defp ratio(num, den), do: Float.round(num / den, 3)

  defp attr(span, key), do: Map.get(span.attributes || %{}, key)
end
