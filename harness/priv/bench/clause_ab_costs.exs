# Paired cost readout for the interleaved clause A/B: each ticket's two runs
# side by side, from the bench TSVs the driver writes. Outcomes can tie; cost
# is what the arms are compared on, and adjacent pairs are what makes the
# comparison survive endpoint drift.
#
#   HARNESS_BENCH_RESULTS=<results dir> mix run priv/bench/clause_ab_costs.exs
#
# Rows are the driver's TSV (`date, model, mission, ticket, status, resolved,
# step_count, tokens, wall_ms, tool_calls, check, mission_verdict, repairs`).
# The ticket column ends with `-ab-a` or `-ab-b`; everything before it names
# the ticket. The aggregate reports per-ticket ratios, whose median is the
# statistic - a mean over tickets is dominated by the longest runs.
dir = System.get_env("HARNESS_BENCH_RESULTS")
dir || raise "set HARNESS_BENCH_RESULTS to the fire's results directory"

header = [
  "ticket",
  "a_resolved",
  "b_resolved",
  "a_tokens",
  "b_tokens",
  "a_wall_ms",
  "b_wall_ms",
  "a_steps",
  "b_steps",
  "a_calls",
  "b_calls"
]

rows =
  Path.wildcard(Path.join(dir, "*.tsv"))
  |> Enum.flat_map(fn path ->
    [header_line | lines] = File.read!(path) |> String.split("\n", trim: true)

    unless header_line ==
             Enum.join(
               [
                 "date",
                 "model",
                 "mission",
                 "ticket",
                 "status",
                 "resolved",
                 "step_count",
                 "tokens",
                 "wall_ms",
                 "tool_calls",
                 "check",
                 "mission_verdict",
                 "repairs"
               ],
               "\t"
             ) do
      raise "unexpected TSV header in #{path}: #{header_line}"
    end

    lines |> Enum.map(fn line -> String.split(line, "\t") |> Enum.take(13) end)
  end)
  |> Enum.filter(fn [_d, _m, _mi, ticket | _] -> Regex.match?(~r/-ab-[ab]$/, ticket) end)
  |> Enum.map(fn [date, model, mission, ticket, status, resolved | rest] ->
    %{
      date: date,
      model: model,
      mission: mission,
      ticket: ticket,
      status: status,
      resolved: resolved,
      step_count: Enum.at(rest, 0),
      tokens: Enum.at(rest, 1),
      wall_ms: Enum.at(rest, 2),
      tool_calls: Enum.at(rest, 3)
    }
  end)

pairs =
  rows
  |> Enum.group_by(fn row ->
    {row.ticket |> String.replace(~r/-ab-[ab]$/, ""), String.last(row.ticket)}
  end)
  |> Enum.group_by(fn {{ticket, _arm}, _rows} -> ticket end, fn {{_, arm}, rows} ->
    {arm, Enum.max_by(rows, & &1.date)}
  end)
  |> Enum.map(fn {ticket, arms} -> {ticket, Map.new(arms)} end)
  |> Enum.sort_by(&elem(&1, 0))
  |> Enum.filter(fn {_ticket, arms} -> is_map_key(arms, "a") and is_map_key(arms, "b") end)

format = fn value -> if is_nil(value), do: "-", else: to_string(value) end

ratio = fn b, a ->
  if is_nil(a) or is_nil(b) do
    nil
  else
    a = String.to_integer(a)
    b = String.to_integer(b)
    if a == 0, do: nil, else: Float.round(b / a, 3)
  end
end

table =
  Enum.map(pairs, fn {ticket, arms} ->
    a = arms["a"]
    b = arms["b"]

    [
      ticket,
      format.(a.resolved),
      format.(b.resolved),
      format.(a.tokens),
      format.(b.tokens),
      format.(a.wall_ms),
      format.(b.wall_ms),
      format.(a.step_count),
      format.(b.step_count),
      format.(a.tool_calls),
      format.(b.tool_calls)
    ]
  end)

widths =
  Enum.map(Enum.zip([header | table]), fn column ->
    column |> Tuple.to_list() |> Enum.map(&String.length/1) |> Enum.max()
  end)

print_row = fn row ->
  IO.puts(
    Enum.zip(row, widths)
    |> Enum.map_join("  ", fn {cell, width} -> String.pad_trailing(cell, width) end)
  )
end

print_row.(header)
Enum.each(table, print_row)

ratios = fn field ->
  pairs
  |> Enum.map(fn {_ticket, arms} -> ratio.(arms["b"][field], arms["a"][field]) end)
  |> Enum.reject(&is_nil/1)
  |> Enum.sort()
end

median = fn values ->
  case values do
    [] -> nil
    _ -> Enum.at(values, div(length(values), 2))
  end
end

sum = fn pairs, arm, field ->
  pairs
  |> Enum.flat_map(fn {_t, arms} -> [arms[arm][field]] end)
  |> Enum.reject(&is_nil/1)
  |> Enum.map(&String.to_integer/1)
  |> Enum.sum()
end

met = fn pairs, arm -> Enum.count(pairs, fn {_t, arms} -> arms[arm].resolved == "true" end) end
IO.puts("")

IO.puts(
  "pairs: #{length(pairs)} | resolved a #{met.(pairs, "a")}/#{length(pairs)}, b #{met.(pairs, "b")}/#{length(pairs)}"
)

IO.puts(
  "tokens: a #{sum.(pairs, "a", :tokens)} b #{sum.(pairs, "b", :tokens)} | per-ticket b/a median #{format.(median.(ratios.(:tokens)))}"
)

IO.puts(
  "wall:   a #{sum.(pairs, "a", :wall_ms)} ms b #{sum.(pairs, "b", :wall_ms)} ms | per-ticket b/a median #{format.(median.(ratios.(:wall_ms)))}"
)

IO.puts(
  "steps:  a #{sum.(pairs, "a", :step_count)} b #{sum.(pairs, "b", :step_count)} | per-ticket b/a median #{format.(median.(ratios.(:step_count)))}"
)

IO.puts(
  "calls:  a #{sum.(pairs, "a", :tool_calls)} b #{sum.(pairs, "b", :tool_calls)} | per-ticket b/a median #{format.(median.(ratios.(:tool_calls)))}"
)
