# Offline replay of context-protection rules over the journaled corpus. For every run with usage
# data, each exploration result (read/grep/glob) is evaluated against candidate rules that would
# replace it with a short handle stub, and scored two ways:
#
#   saved  - tokens no longer carried: (result - stub) x the model calls that would have carried it
#   needed - the result was needed afterwards: the run later edited a file it showed, or (for a
#            read) read the same file again. Recovering costs one extra model call, charged at that
#            call's input size plus the result itself (an upper bound: prefix caching discounts it).
#
#   net = saved - sum(recovery cost); cost_net re-prices tokens (cached input = 0.1 of uncached, the
#   share of input that was cached is 94% in this corpus) and charges a mid-prefix eviction the
#   rewrite of everything after it. Result tokens are bytes / 4; the stub is `@stub` tokens.
#
#   PGPORT=5444 mix run priv/bench/context_replay.exs
#
# Output: REPLAY <rule> saved=<% of all input tokens> net=<%> affected=<n> needed=<n> (<% of
# affected>) runs_hit=<% of runs>, for all runs and for runs of 40+ model calls, plus the oracle
# (evict exactly the results never needed again) as the ceiling.

import Ecto.Query

defmodule Replay do
  @stub 100
  @cache_ratio 0.1
  @edit_tools ~w(edit write apply_edit edit_symbol kit_write kit_apply_edit)
  @explore ~w(read grep glob)
  @path_re ~r/[\w.\/-]+\.(?:ex|exs|md|eex|heex|json|toml|yml|yaml|sh)\b/

  def edit_tools, do: @edit_tools
  def explore, do: @explore

  def naive(%DateTime{} = d), do: DateTime.to_naive(d)
  def naive(%NaiveDateTime{} = d), do: d

  def norm(p) when is_binary(p), do: p |> String.trim_leading("./") |> String.trim_leading("/")
  def norm(_), do: nil

  # Two paths name the same file when one is a suffix of the other (cwd differs by run).
  def same?(a, b) do
    a = norm(a)
    b = norm(b)
    a && b && (a == b || String.ends_with?(a, "/" <> b) || String.ends_with?(b, "/" <> a))
  end

  def paths(tool, args, result) do
    cond do
      tool in ["read" | @edit_tools] ->
        case args["path"] || args["file_path"] do
          p when is_binary(p) -> [p]
          _ -> []
        end

      tool in ["grep", "glob"] ->
        @path_re |> Regex.scan(result || "") |> List.flatten() |> Enum.uniq() |> Enum.take(20)

      true ->
        []
    end
  end

  # Prepare a run: tool calls annotated with the model call that produced them.
  def prepare(mcs, tcs) do
    mcs = Enum.sort_by(mcs, & &1.seq)
    m = length(mcs)

    tcs =
      tcs
      |> Enum.sort_by(& &1.at, NaiveDateTime)
      |> Enum.flat_map(fn tc ->
        j = Enum.count(mcs, &(NaiveDateTime.compare(&1.done, tc.at) != :gt)) - 1

        if j >= 0 do
          # The journal keeps arguments as a JSON object; a journal older than that has text.
          args =
            case tc.args do
              %{} = a ->
                a

              text when is_binary(text) ->
                case Jason.decode(text) do
                  {:ok, %{} = a} -> a
                  _ -> %{}
                end

              _ ->
                %{}
            end

          [
            %{
              tool: tc.tool,
              j: j,
              tokens: div(byte_size(tc.result || ""), 4),
              paths: paths(tc.tool, args, tc.result)
            }
          ]
        else
          []
        end
      end)

    %{
      mcs: mcs,
      m: m,
      tcs: tcs,
      inputs: Enum.map(mcs, & &1.input),
      cached: Enum.map(mcs, & &1.cached)
    }
  end

  # First later call index > from at which result `tc` was needed again, or nil.
  def need(run, tc, from) do
    Enum.find_value(run.tcs, fn o ->
      cond do
        o.j <= from ->
          nil

        o.tool in @edit_tools and
            Enum.any?(o.paths, fn p -> Enum.any?(tc.paths, &same?(&1, p)) end) ->
          o

        tc.tool == "read" and o.tool == "read" and
            Enum.any?(o.paths, fn p -> Enum.any?(tc.paths, &same?(&1, p)) end) ->
          o

        true ->
          nil
      end
    end)
  end

  # A rule maps (run, tc) to nil (keep) or the call index from which the result is a stub.
  def apply_rule(run, rule) do
    items = items(run, rule)
    {items, rewrite_cost(run, items)}
  end

  # Evictions that land on the same call share one prefix rewrite: everything after the earliest
  # evicted result is re-sent uncached once, plus the stubs themselves.
  def rewrite_cost(run, items) do
    items
    |> Enum.filter(&(&1.from > &1.pos_j))
    |> Enum.group_by(& &1.from)
    |> Enum.map(fn {from, group} ->
      first = group |> Enum.map(& &1.pos) |> Enum.min()
      (1 - @cache_ratio) * max(0, Enum.at(run.inputs, from, 0) - first) + @stub * length(group)
    end)
    |> Enum.sum()
  end

  def items(run, rule) do
    for tc <- run.tcs,
        tc.tool in @explore,
        tc.tokens > @stub,
        at = rule.(run, tc),
        at != nil,
        at < run.m - 1 do
      from = max(at, tc.j)
      carried = run.m - 1 - from
      saved = (tc.tokens - @stub) * carried
      o = need(run, tc, from)
      penalty = if o, do: tc.tokens + Enum.at(run.inputs, o.j, 0), else: 0

      # Cost-weighted view: a cached input token costs @cache_ratio of an uncached one. Dropping a
      # result at arrival saves its one uncached write plus cached reads; evicting it later rewrites
      # the prefix from its position on (everything after it is re-sent uncached once).
      r = @cache_ratio
      gain = tc.tokens - @stub

      cost_saved =
        if from == tc.j and carried >= 1,
          do: gain * (1 + r * (carried - 1)),
          else: r * gain * carried

      cost_penalty = if o, do: tc.tokens + r * Enum.at(run.inputs, o.j, 0), else: 0

      %{
        saved: saved,
        penalty: penalty,
        cost_saved: cost_saved,
        cost_penalty: cost_penalty,
        needed: o != nil,
        tool: tc.tool,
        from: from,
        gain: gain,
        pos_j: tc.j,
        pos: Enum.at(run.inputs, tc.j, 0)
      }
    end
  end
end

runs =
  Harness.Repo.all(
    from(m in "model_calls",
      where:
        like(m.caller, "run:%") and not is_nil(m.usage) and
          like(m.model, ^"#{System.get_env("REPLAY_MODEL", "")}%"),
      select: %{caller: m.caller, usage: m.usage, done: m.completed_at}
    )
  )
  |> Enum.flat_map(fn r ->
    case u = :erlang.binary_to_term(r.usage) do
      %{input_tokens: n} when is_integer(n) and n > 0 and not is_nil(r.done) ->
        [_, run, seq] = Regex.run(~r/^run:([0-9a-f-]{36}):(\d+)/, r.caller)

        [
          {run,
           %{
             seq: String.to_integer(seq),
             input: n,
             cached: Map.get(u, :cached_tokens) || 0,
             done: Replay.naive(r.done)
           }}
        ]

      _ ->
        []
    end
  end)
  |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
  |> Map.new(fn {run, mcs} ->
    {run, mcs |> Enum.group_by(& &1.seq) |> Enum.map(fn {_, g} -> List.last(g) end)}
  end)

tcs =
  Harness.Repo.all(
    from(t in "tool_calls",
      select: %{
        run: type(t.run_id, :string),
        tool: t.tool,
        args: t.args,
        result: t.result,
        at: t.recorded_at
      }
    )
  )
  |> Enum.group_by(& &1.run)

prepared =
  for {id, mcs} <- runs, t = tcs[id], t != [] do
    Replay.prepare(mcs, Enum.map(t, &%{&1 | at: Replay.naive(&1.at)}))
  end

IO.puts(
  "REPLAY_CORPUS runs=#{length(prepared)} model_calls=#{prepared |> Enum.map(& &1.m) |> Enum.sum()} " <>
    "explore_results=#{prepared |> Enum.flat_map(& &1.tcs) |> Enum.count(&(&1.tool in Replay.explore() and &1.tokens > 100))}"
)

rules =
  [
    {"oracle: drop every result never needed again", :oracle},
    {"size>1k at arrival", fn _run, tc -> if tc.tokens > 1_000, do: tc.j end},
    {"size>2k at arrival", fn _run, tc -> if tc.tokens > 2_000, do: tc.j end},
    {"size>4k at arrival", fn _run, tc -> if tc.tokens > 4_000, do: tc.j end},
    {"size>1k and context>32k",
     fn run, tc -> if tc.tokens > 1_000 and Enum.at(run.inputs, tc.j, 0) > 32_000, do: tc.j end},
    {"size>1k and context>64k",
     fn run, tc -> if tc.tokens > 1_000 and Enum.at(run.inputs, tc.j, 0) > 64_000, do: tc.j end},
    {"size>2k and context>64k",
     fn run, tc -> if tc.tokens > 2_000 and Enum.at(run.inputs, tc.j, 0) > 64_000, do: tc.j end}
  ] ++
    for ctx <- [128_000, 160_000, 200_000], min <- [500, 1_000] do
      {"size>#{min} and context>#{div(ctx, 1000)}k",
       fn run, tc -> if tc.tokens > min and Enum.at(run.inputs, tc.j, 0) > ctx, do: tc.j end}
    end ++
    [] ++
    for {k, b} <- [{5, 1}, {10, 1}, {10, 10}, {10, 20}, {20, 10}], b == 1 or true do
      {"age>#{k} calls, file untouched, folded every #{b} call(s)",
       fn run, tc ->
         at = ceil((tc.j + k) / b) * b

         window = Enum.filter(run.tcs, &(&1.j > tc.j and &1.j <= at))

         touched? =
           Enum.any?(window, fn o ->
             o.tool in ["read" | Replay.edit_tools()] and
               Enum.any?(o.paths, fn p -> Enum.any?(tc.paths, &Replay.same?(&1, p)) end)
           end)

         if not touched?, do: at
       end}
    end

pct = fn a, b -> if b == 0, do: 0.0, else: Float.round(100 * a / b, 1) end

score = fn label, rule, group ->
  total = group |> Enum.map(&Enum.sum(&1.inputs)) |> Enum.sum()

  base_cost =
    group
    |> Enum.map(fn run ->
      run.inputs
      |> Enum.zip(run.cached)
      |> Enum.map(fn {i, c} -> i - c + 0.1 * c end)
      |> Enum.sum()
    end)
    |> Enum.sum()

  per_run =
    for run <- group do
      rule_fn =
        if rule == :oracle,
          do: fn r, tc -> if Replay.need(r, tc, tc.j) == nil, do: tc.j end,
          else: rule

      Replay.apply_rule(run, rule_fn)
    end

  rewrites = per_run |> Enum.map(&elem(&1, 1)) |> Enum.sum()
  per_run = Enum.map(per_run, &elem(&1, 0))
  all = List.flatten(per_run)
  saved = all |> Enum.map(& &1.saved) |> Enum.sum()
  penalty = all |> Enum.map(& &1.penalty) |> Enum.sum()
  needed = Enum.count(all, & &1.needed)

  cost_net =
    ((all |> Enum.map(&(&1.cost_saved - &1.cost_penalty)) |> Enum.sum()) - rewrites) / base_cost *
      100

  hit_runs = Enum.count(per_run, fn rs -> Enum.any?(rs, & &1.needed) end)

  # The peak the rule would leave: at call k the context is the input minus what was already
  # dropped (an eviction at call f shrinks the calls after f). Reported against the window.
  window = String.to_integer(System.get_env("REPLAY_WINDOW", "262144"))

  peaks =
    for {run, items} <- Enum.zip(group, per_run) do
      before = Enum.max(run.inputs)

      after_peak =
        run.inputs
        |> Enum.with_index()
        |> Enum.map(fn {input, k} ->
          input - (items |> Enum.filter(&(&1.from < k)) |> Enum.map(& &1.gain) |> Enum.sum())
        end)
        |> Enum.max()

      {before, after_peak}
    end

  near = trunc(window * 0.9)

  window_note =
    "peak>#{div(near, 1000)}k #{Enum.count(peaks, &(elem(&1, 0) > near))}->" <>
      "#{Enum.count(peaks, &(elem(&1, 1) > near))} " <>
      "max #{div(peaks |> Enum.map(&elem(&1, 0)) |> Enum.max(), 1000)}k->" <>
      "#{div(peaks |> Enum.map(&elem(&1, 1)) |> Enum.max(), 1000)}k"

  IO.puts(
    "REPLAY #{label}: saved=#{pct.(saved, total)}% net=#{pct.(saved - penalty, total)}% " <>
      "cost_net=#{Float.round(cost_net, 1)}% " <>
      "affected=#{length(all)} needed=#{needed} (#{pct.(needed, length(all))}%) " <>
      "runs_hit=#{pct.(hit_runs, length(group))}% | #{window_note}"
  )
end

for {title, group} <- [
      {"ALL", prepared},
      {"LONG(40+calls)", Enum.filter(prepared, &(&1.m >= 40))}
    ] do
  IO.puts("REPLAY_GROUP #{title} runs=#{length(group)}")
  for {label, rule} <- rules, do: score.(label, rule, group)
end
