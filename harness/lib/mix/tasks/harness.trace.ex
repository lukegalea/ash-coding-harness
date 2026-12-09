defmodule Mix.Tasks.Harness.Trace do
  @shortdoc "Print a run's scorecard and span waterfall"
  @moduledoc """
  Print a run's scorecard and a compact waterfall of its spans.

      mix harness.trace RUN_ID [--all]

  Without `--all` the waterfall shows the first 200 spans. Each line is the
  span's offset from the run's first span and its duration (ms), indented by
  depth, with its name and, for model calls, prompt/cached/output tokens.
  """
  use Mix.Task

  alias Harness.Telemetry.Scorecard

  @limit 200

  @impl true
  def run(args) do
    {opts, rest, _} = OptionParser.parse(args, strict: [all: :boolean])

    run_id =
      case rest do
        [id | _] -> id
        [] -> Mix.raise("usage: mix harness.trace RUN_ID [--all]")
      end

    Mix.Task.run("app.start")
    Harness.Telemetry.Writer.flush()

    card = Scorecard.for_run(run_id)
    Mix.shell().info("scorecard " <> inspect(card, pretty: true, limit: :infinity))

    spans = Scorecard.spans(card.trace_id)
    shown = if opts[:all], do: spans, else: Enum.take(spans, @limit)
    origin = case spans do
      [] -> 0
      [first | _] -> first.start_us
    end

    depth = depths(spans)

    for s <- shown do
      indent = String.duplicate("  ", Map.get(depth, s.span_id, 0))
      offset = div(s.start_us - origin, 1000)
      dur = div(s.end_us - s.start_us, 1000)
      flag = if s.status == :error, do: " !", else: ""

      Mix.shell().info(
        "#{pad(offset)} #{pad(dur)}ms #{indent}#{s.name}#{tokens(s)}#{flag}"
      )
    end

    if length(shown) < length(spans) do
      Mix.shell().info("... #{length(spans) - length(shown)} more (--all)")
    end
  end

  defp depths(spans) do
    parents = Map.new(spans, &{&1.span_id, &1.parent_span_id})
    Map.new(spans, &{&1.span_id, depth_of(&1.span_id, parents, 0)})
  end

  defp depth_of(id, parents, n) when n < 32 do
    case Map.get(parents, id) do
      nil -> n
      parent -> if Map.has_key?(parents, parent), do: depth_of(parent, parents, n + 1), else: n
    end
  end

  defp depth_of(_id, _parents, n), do: n

  defp tokens(%{attributes: a}) when is_map(a) do
    case a["gen_ai.usage.input_tokens"] do
      nil ->
        ""

      input ->
        " [in #{input} cached #{a["gen_ai.usage.cache_read.input_tokens"] || 0} out #{a["gen_ai.usage.output_tokens"] || 0}]"
    end
  end

  defp tokens(_), do: ""

  defp pad(n), do: n |> Integer.to_string() |> String.pad_leading(7)
end
