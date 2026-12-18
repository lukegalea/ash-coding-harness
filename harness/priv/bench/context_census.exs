# Context-window census: how large the model's input actually gets, per call and per run, from
# the journaled usage of every run-loop model call (`model_calls.usage.input_tokens`, the
# provider's own count: system prompt, tool schemas and history included). Run before deciding
# whether a context-protection mechanism (exploration delegation, inline folding) has anything
# to protect against; the tool-traffic estimate of the tool_calls table is a lower bound.
#
#   PGPORT=5444 mix run priv/bench/context_census.exs
#
# Output: CONTEXT model=<m> calls=<n> runs=<n> call_p50 call_p90 call_max, run_peak p50/p90/max,
# and the share of runs whose peak input exceeds 16k/32k/64k/100k/128k tokens.

import Ecto.Query

rows =
  Harness.Repo.all(
    from(m in "model_calls",
      where: like(m.caller, "run:%") and not is_nil(m.usage),
      select: %{caller: m.caller, model: m.model, usage: m.usage}
    )
  )
  |> Enum.flat_map(fn r ->
    case :erlang.binary_to_term(r.usage) do
      %{input_tokens: n} when is_integer(n) and n > 0 ->
        [run] = Regex.run(~r/^run:([0-9a-f-]{36})/, r.caller, capture: :all_but_first)
        [%{run: run, model: r.model |> String.split(" (") |> hd(), input: n}]

      _ ->
        []
    end
  end)

pct = fn sorted, p ->
  Enum.at(sorted, min(length(sorted) - 1, trunc(p * (length(sorted) - 1))))
end

k = fn n -> "#{div(n, 1000)}k" end

report = fn label, rows ->
  inputs = rows |> Enum.map(& &1.input) |> Enum.sort()

  peaks =
    rows
    |> Enum.group_by(& &1.run)
    |> Enum.map(fn {_r, rs} -> rs |> Enum.map(& &1.input) |> Enum.max() end)
    |> Enum.sort()

  if inputs != [] do
    share = fn t -> "#{round(100 * Enum.count(peaks, &(&1 > t)) / length(peaks))}%" end

    IO.puts(
      "CONTEXT #{label} calls=#{length(inputs)} runs=#{length(peaks)} " <>
        "call p50=#{k.(pct.(inputs, 0.5))} p90=#{k.(pct.(inputs, 0.9))} max=#{k.(List.last(inputs))} | " <>
        "run_peak p50=#{k.(pct.(peaks, 0.5))} p90=#{k.(pct.(peaks, 0.9))} max=#{k.(List.last(peaks))} | " <>
        "runs>16k #{share.(16_000)} >32k #{share.(32_000)} >64k #{share.(64_000)} >100k #{share.(100_000)} >128k #{share.(128_000)}"
    )
  end
end

report.("all", rows)
for {model, rs} <- Enum.group_by(rows, & &1.model), do: report.(model, rs)
