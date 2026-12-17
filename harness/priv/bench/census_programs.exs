# The tool-programs census (Direction v2, tool programs, decided strictly census-first:
# `docs/design/direction-v2-remainder.md`). Reads every recorded bench run's tool_calls
# from the local journal database and mines repeated, parameterizable tool-call
# sequences — the support a program candidate needs before anything hand-declared.
#
#   PGPORT=5444 mix run priv/bench/census_programs.exs            # n-grams 2..4, support >= 5
#   MIN_SUPPORT=3 GRAM_MAX=5 mix run priv/bench/census_programs.exs
#
# A shape is `tool` plus the call's argument KEYS (never values), so a program candidate
# is "these tools in this order with these parameter kinds". Output:
#
#   CENSUS runs=<n> calls=<n> tools=<list>
#   CENSUS grams=<n> <rank>: support=<runs> count=<occurrences> <a -> b -> c> {arg keys}
#   CENSUS facade_before=<tool>=<n> ...     (what immediately precedes the edit facade)
#   CENSUS facade_after=<tool>=<n> ...      (what immediately follows it)
#   CENSUS_RESULT support_top=<best support for a >=3 gram with the facade inside>

min_support =
  case System.get_env("MIN_SUPPORT") do
    nil ->
      5

    v ->
      case Integer.parse(v) do
        {n, ""} -> n
        _ -> 5
      end
  end

gram_max =
  case System.get_env("GRAM_MAX") do
    nil ->
      4

    v ->
      case Integer.parse(v) do
        {n, ""} -> n
        _ -> 4
      end
  end

import Ecto.Query

runs =
  Harness.Repo.all(
    from(r in Harness.Execution.Run,
      where: like(fragment("run_key::text"), "bench-%"),
      select: %{id: r.id, key: fragment("run_key::text")}
    )
  )

by_run =
  Harness.Repo.all(
    from(tc in Harness.ToolCall,
      order_by: [asc: tc.run_id, asc: tc.seq],
      select: %{run_id: tc.run_id, seq: tc.seq, tool: tc.tool, args: tc.args}
    )
  )
  |> Enum.group_by(& &1.run_id)

shape = fn args ->
  args =
    case args do
      # The journal stores arguments as JSON text; decode before shaping.
      v when is_binary(v) -> Jason.decode!(v)
      other -> other
    end

  case args do
    %{} = m when map_size(m) >= 0 ->
      keys = m |> Map.keys() |> Enum.map(&to_string/1) |> Enum.sort() |> Enum.join(",")

      # One coarse position marker: the first path-like value's leading segment, so
      # `lib/…` edits and `test/…` edits do not merge into one shape.
      position =
        m
        |> Map.values()
        |> Enum.map(fn
          v when is_binary(v) ->
            case Regex.run(~r{^(?:\./)?([a-z_]+)/(?:[a-z_]+/)?}, v) do
              [_, seg] -> seg
              _ -> ""
            end

          _ ->
            ""
        end)
        |> Enum.reject(&(&1 == ""))
        |> List.first("")

      if position == "", do: keys, else: keys <> "@" <> position
  end
end

sequences =
  runs
  |> Enum.map(fn run ->
    calls =
      by_run
      |> Map.get(run.id, [])
      |> Enum.map(&{&1.tool, shape.(&1.args)})

    {run.key, calls}
  end)
  |> Enum.reject(fn {_key, calls} -> calls == [] end)

tool_counts =
  sequences
  |> Enum.flat_map(fn {_k, calls} -> Enum.map(calls, &elem(&1, 0)) end)
  |> Enum.frequencies()
  |> Enum.sort(:desc)

IO.puts(
  "CENSUS runs=" <>
    inspect(length(sequences)) <>
    " calls=" <>
    inspect(sequences |> Enum.map(fn {_k, c} -> length(c) end) |> Enum.sum()) <>
    " tools=" <> Enum.map_join(tool_counts, " ", fn {t, n} -> "#{t}=#{n}" end)
)

grams_counts = :ets.new(:grams_counts, [:set, :public])
grams_seen = :ets.new(:grams_seen, [:bag, :public])

for {run_key, calls} <- sequences, n <- 2..gram_max do
  calls
  |> Enum.chunk_every(n, 1, :discard)
  |> Enum.each(fn chunk ->
    key =
      {n, Enum.map_join(chunk, " -> ", &elem(&1, 0)), Enum.map_join(chunk, " | ", &elem(&1, 1))}

    :ets.update_counter(grams_counts, key, 1, {key, 0})
    :ets.insert(grams_seen, {key, run_key})
  end)
end

rows =
  :ets.tab2list(grams_counts)
  |> Enum.map(fn {gram, count} ->
    support =
      grams_seen |> :ets.lookup(gram) |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> length()

    {gram, count, support}
  end)

:ets.delete(grams_counts)
:ets.delete(grams_seen)

by_support =
  rows
  |> Enum.filter(fn {gram, _count, support} ->
    {n, _seq, _shapes} = gram
    n >= 2 and support >= min_support
  end)
  |> Enum.sort(fn {g1, c1, s1}, {g2, c2, s2} ->
    {s1, c1, -elem(g1, 0)} >= {s2, c2, -elem(g2, 0)}
  end)

IO.puts("CENSUS grams=<2..#{gram_max} support>=#{min_support}> ranked by support:")

by_support
|> Enum.take(30)
|> Enum.each(fn {{n, seq, shapes}, count, support} ->
  IO.puts("CENSUS support=#{support} count=#{count} n=#{n} #{seq} {#{shapes}}")
end)

# The edit facade's neighbours: what a program bundling the facade would bundle with it.
facade = System.get_env("FACADE", "edit")

facade_calls =
  sequences
  |> Enum.count(fn {_k, calls} -> Enum.any?(calls, fn {t, _} -> to_string(t) == facade end) end)

IO.puts("CENSUS facade_calls_runs=#{facade_calls}")

neighbours =
  sequences
  |> Enum.flat_map(fn {_k, calls} ->
    tools = Enum.map(calls, fn {t, _} -> to_string(t) end)

    tools
    |> Enum.with_index()
    |> Enum.flat_map(fn {t, i} ->
      cond do
        t == facade and i > 0 -> [{:before, Enum.at(tools, i - 1)}]
        t == facade and i < length(tools) - 1 -> [{:after, Enum.at(tools, i + 1)}]
        true -> []
      end
    end)
  end)
  |> Enum.frequencies()

IO.puts(
  "CENSUS neighbours=" <>
    inspect(Enum.take(Enum.sort_by(neighbours, fn {_, n} -> -n end), 6),
      limit: 6,
      printable_limit: 300
    )
)

before_s =
  neighbours
  |> Enum.filter(fn {{side, _tool}, _count} -> side == :before end)
  |> Enum.sort_by(fn {{_side, _tool}, count} -> -count end)
  |> Enum.take(5)
  |> Enum.map_join(" ", fn {{_side, tool}, count} -> "#{tool}=#{count}" end)

after_s =
  neighbours
  |> Enum.filter(fn {{side, _tool}, _count} -> side == :after end)
  |> Enum.sort_by(fn {{_side, _tool}, count} -> -count end)
  |> Enum.take(5)
  |> Enum.map_join(" ", fn {{_side, tool}, count} -> "#{tool}=#{count}" end)

IO.puts("CENSUS facade_before=#{before_s}")
IO.puts("CENSUS facade_after=#{after_s}")

best =
  by_support
  |> Enum.filter(fn {{n, seq, _shapes}, _count, _support} ->
    n >= 3 and String.contains?(seq, facade)
  end)
  |> case do
    [] -> nil
    candidates -> Enum.max_by(candidates, fn {_gram, _count, support} -> support end)
  end

case best do
  nil ->
    IO.puts("CENSUS_RESULT support_top=none")

  {{n, seq, _}, count, support} ->
    IO.puts("CENSUS_RESULT support_top=#{support} count=#{count} n=#{n} #{seq}")
end
