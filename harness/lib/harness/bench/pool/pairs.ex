defmodule Harness.Bench.Pool.Pairs do
  @moduledoc """
  The exact-pair analysis of an interleaved fire (`AB_INTERLEAVE=1 scripts/bench-ab.sh`).

  An interleaved fire runs each ticket under both arms adjacently, so its rows carry a `pair`
  id (`<rep>.<ticket>`, column 17) and the arm's place in the pair, `order` 1 or 2 (column 18).
  A *pair* is the two rows that share a pair id. This module compares the arms pair by pair:
  there is no pooling of sums across tickets of different size, and no assumption that the
  arms saw the same endpoint weather, beyond that the two runs of a pair were adjacent.

  What it reports, all pure (no I/O, no model call, a seeded bootstrap):

    * which pairs enter: both arms present, neither `env_blocked` (`dropped` counts the rest);
    * resolution: the discordant pairs (`base_only`, `test_only`), the exact two-sided sign test
      (`Harness.Bench.Stats.sign_test_p/2`), the point difference `test_resolved - base_resolved`
      and the `flip_rate` (discordant pairs over pairs: for two identical arms this is the
      noise floor an A/B has to beat);
    * wall, tool calls and tokens, over the pairs both arms `completed` with positive values:
      the paired log-ratio `ln(test / base)` per pair, summarised as the geometric-mean ratio
      with a percentile-bootstrap interval over pairs, the ratio of the sums with its interval,
      the median pair ratio, and the dispersion `sd_log` (the sample standard deviation of the
      pair log-ratios: `exp(sd_log)` is the factor by which two runs of one pair typically
      disagree). `mde` is the ratio an effect would need to differ from 1 to be detected with
      80% power at two-sided 5% over this many pairs (a normal approximation: the smallest
      effect `exp(2.8 * sd_log / sqrt(n))` the instrument can see);
    * the position effect: the geometric mean of `second / first` over the pairs, whichever arm
      ran first. Alternating the starting arm cancels it from the arm comparison; it is reported
      so a large one (the endpoint warming up or tiring inside a pair) is visible;
    * the arm effect by order: the geometric-mean `test / base` among the pairs where the base
      arm ran first and where it ran second. They agree when adjacency did its job.

  Rules for a pair, as in `Harness.Bench.Pool`: the last row of a (pair, arm) wins (a re-run
  appends). `n` is a count of pairs; pairs of one ticket across draws share the ticket and the
  model, so the sign test treats them as exchangeable (the caveat printed with every table).
  """

  alias Harness.Bench.Stats

  @metrics [:wall_ms, :tool_calls, :tokens]
  # two-sided 5% size, 80% power
  @z_power 1.959964 + 0.841621

  @type row :: %{required(atom()) => String.t() | nil}

  @doc """
  The paired analysis of arms `base` and `test` in `rows` (`Harness.Bench.Pool.read/1`).

  Options: `:draws` (rep labels to keep), `:tickets`, `:iterations` (bootstrap resamples,
  default 10_000), `:seed` (default 1).
  """
  @spec analyze([row()], String.t(), String.t(), keyword()) :: map()
  def analyze(rows, base, test, opts \\ []) when is_binary(base) and is_binary(test) do
    draws = opts[:draws]
    tickets = opts[:tickets]
    iterations = opts[:iterations] || 10_000
    seed = opts[:seed] || 1

    last =
      rows
      |> Enum.filter(&(&1.arm in [base, test] and is_binary(&1.pair) and &1.pair != ""))
      |> Enum.filter(&(is_nil(draws) or &1.rep in draws))
      |> Enum.filter(&(is_nil(tickets) or &1.ticket in tickets))
      |> Enum.reduce(%{}, fn r, acc -> Map.put(acc, {r.pair, r.arm}, r) end)

    grouped =
      last
      |> Enum.group_by(fn {{pair, _arm}, _row} -> pair end, fn {{_pair, arm}, row} ->
        {arm, row}
      end)
      |> Enum.sort_by(&elem(&1, 0))

    {pairs, dropped} =
      Enum.reduce(grouped, {[], %{incomplete: 0, env_blocked: 0}}, fn {id, arms}, {acc, drop} ->
        arms = Map.new(arms)

        cond do
          not (Map.has_key?(arms, base) and Map.has_key?(arms, test)) ->
            {acc, Map.update!(drop, :incomplete, &(&1 + 1))}

          arms[base].status == "env_blocked" or arms[test].status == "env_blocked" ->
            {acc, Map.update!(drop, :env_blocked, &(&1 + 1))}

          true ->
            b = arms[base]
            t = arms[test]

            {[
               %{
                 pair: id,
                 draw: b.rep,
                 ticket: b.ticket,
                 base: b,
                 test: t,
                 base_first?: order(b) < order(t)
               }
               | acc
             ], drop}
        end
      end)

    pairs = Enum.reverse(pairs)
    tally = tally(pairs)

    %{
      base: base,
      test: test,
      draws: pairs |> Enum.map(& &1.draw) |> Enum.uniq() |> Enum.sort(),
      n: length(pairs),
      dropped: dropped,
      resolution:
        Map.merge(tally, %{
          p: Stats.sign_test_p(tally.base_only, tally.test_only),
          difference: tally.test_resolved - tally.base_resolved,
          flip_rate:
            if(pairs == [], do: nil, else: (tally.base_only + tally.test_only) / length(pairs))
        }),
      metrics: Map.new(@metrics, &{&1, metric(pairs, &1, iterations, seed)}),
      position: position(pairs, iterations, seed),
      by_order: by_order(pairs, iterations, seed),
      per_pair: Enum.map(pairs, &per_pair/1),
      caveat:
        "#{length(pairs)} pairs are not #{length(pairs)} independent samples: pairs of one ticket across draws share " <>
          "the ticket and the model, so the exact sign test treats them as exchangeable, and the intervals spread " <>
          "over the pairs drawn, not over tickets not drawn. `mde` is a normal approximation from the sample's own " <>
          "dispersion. A small p on few discordant pairs, or a wide interval, is a lead, not a verdict."
    }
  end

  @doc """
  The pre-registered adoption rules, read off an `analyze/4` result with `base` = the
  unchanged arm and `test` = the changed one.

  Rule `:cap` (default; a reasoning cap or a `max_tokens` cap for the local profile): adopt iff paired
  resolution is not worse (the sign test does NOT reject equality, `p > 0.05`, AND the test arm resolves
  at most one pair fewer than the base: `difference >= -1`) AND paired wall drops by at least 20% with
  the interval excluding zero (the geometric-mean wall ratio test/base is `<= 0.80` and its bootstrap
  upper bound is below 1).

  Rule `:nothink` (thinking switched off): an adopt-CANDIDATE iff the paired wall drops by at least 35%
  (ratio `<= 0.65`, upper bound below 1) AND resolution is not worse by more than one pair (point
  estimate `difference >= -1`); the sign test is reported, not decisive.

  Returns `{:adopt | :keep, [reason]}`; every clause that failed is named.
  """
  @spec adopt_rule(map(), :cap | :nothink) :: {:adopt | :keep, [String.t()]}
  def adopt_rule(%{resolution: res, metrics: metrics}, rule \\ :cap)
      when rule in [:cap, :nothink] do
    wall = metrics.wall_ms
    needed = if rule == :nothink, do: 0.65, else: 0.80

    failures =
      [
        {rule == :cap and res.p <= 0.05,
         "resolution: the sign test rejects equality (p = #{fmt_p(res.p)})"},
        {res.difference < -1,
         "resolution: the test arm resolves #{-res.difference} fewer pairs than the base (allowed: 1)"},
        {is_nil(wall), "wall: no pair was completed by both arms"},
        {wall != nil and wall.geo > needed,
         "wall: the paired ratio is #{fmt(wall && wall.geo)} (needed: <= #{fmt(needed)})"},
        {wall != nil and wall.hi >= 1.0,
         "wall: the 95% interval's upper bound #{fmt(wall && wall.hi)} does not exclude no change (needed: < 1)"}
      ]
      |> Enum.filter(fn {failed?, _} -> failed? end)
      |> Enum.map(&elem(&1, 1))

    if failures == [], do: {:adopt, []}, else: {:keep, failures}
  end

  @doc "A plain-text table of `analyze/4`'s result."
  @spec format(map()) :: String.t()
  def format(%{} = r) do
    res = r.resolution

    head = [
      "adjacent pairs: base=#{r.base}  test=#{r.test}",
      "draws: #{Enum.join(r.draws, ", ")}   pairs: #{r.n}   dropped: #{r.dropped.incomplete} incomplete, #{r.dropped.env_blocked} env_blocked",
      "",
      "resolution (pairs): base #{res.base_resolved}/#{r.n}, test #{res.test_resolved}/#{r.n}; " <>
        "base-only #{res.base_only}, test-only #{res.test_only}, both #{res.both}, neither #{res.neither}; " <>
        "difference (test - base) #{signed(res.difference)}",
      "flip rate (discordant pairs / pairs): #{if res.flip_rate, do: fmt(res.flip_rate), else: "-"}",
      "sign test over the #{res.base_only + res.test_only} discordant pairs: p = #{fmt_p(res.p)} (exact, two-sided)",
      ""
    ]

    metrics =
      for m <- @metrics do
        case r.metrics[m] do
          nil ->
            "#{m}: no pair completed by both arms"

          x ->
            "#{m}: test/base geometric mean #{fmt(x.geo)}  95% bootstrap [#{fmt(x.lo)}, #{fmt(x.hi)}]; " <>
              "sum ratio #{fmt(x.sum_ratio)} [#{fmt(x.sum_lo)}, #{fmt(x.sum_hi)}]; median pair #{fmt(x.median)}; " <>
              "sd(ln ratio) #{fmt(x.sd_log)} (typical disagreement x#{fmt(:math.exp(x.sd_log || 0.0))}); " <>
              "mde(80%) #{mde(x)}  (#{x.n} pairs)"
        end
      end

    pos =
      case r.position do
        nil ->
          ["position effect: no usable pair"]

        p ->
          [
            "position effect (second run / first run, wall): geometric mean #{fmt(p.geo)} [#{fmt(p.lo)}, #{fmt(p.hi)}] over #{p.n} pairs"
          ]
      end

    by_order =
      for {label, x} <- [
            {"base first", r.by_order.base_first},
            {"base second", r.by_order.base_second}
          ] do
        case x do
          nil -> "wall test/base when #{label}: no usable pair"
          x -> "wall test/base when #{label}: #{fmt(x.geo)} (#{x.n} pairs)"
        end
      end

    table =
      ["", "per pair (first run first; wall s base/test, calls base/test, tokens base/test):"] ++
        for p <- r.per_pair do
          "  #{String.pad_trailing(p.pair, 34)} #{if p.base_first?, do: "B>T", else: "T>B"}  " <>
            "#{resolved_mark(p.base_resolved)}/#{resolved_mark(p.test_resolved)}  " <>
            "wall #{secs(p.base_wall)}/#{secs(p.test_wall)}  calls #{p.base_calls}/#{p.test_calls}  tokens #{p.base_tokens}/#{p.test_tokens}"
        end

    Enum.join(
      head ++ metrics ++ [""] ++ pos ++ by_order ++ table ++ ["", "CAVEAT: " <> r.caveat],
      "\n"
    )
  end

  # --- internals ----------------------------------------------------------------------------

  defp order(row) do
    case Integer.parse(row.order || "") do
      {n, _} -> n
      :error -> 0
    end
  end

  defp resolved?(row), do: row.resolved == "true"

  defp tally(pairs) do
    Enum.reduce(
      pairs,
      %{base_resolved: 0, test_resolved: 0, base_only: 0, test_only: 0, both: 0, neither: 0},
      fn p, acc ->
        {b, t} = {resolved?(p.base), resolved?(p.test)}

        acc
        |> bump(:base_resolved, b)
        |> bump(:test_resolved, t)
        |> Map.update!(kind(b, t), &(&1 + 1))
      end
    )
  end

  defp kind(true, true), do: :both
  defp kind(false, false), do: :neither
  defp kind(true, false), do: :base_only
  defp kind(false, true), do: :test_only

  defp bump(acc, key, true), do: Map.update!(acc, key, &(&1 + 1))
  defp bump(acc, _key, false), do: acc

  defp num(row, key) do
    case Integer.parse(row[key] || "") do
      {n, _} -> n
      :error -> 0
    end
  end

  # pairs both arms completed, with the metric positive in both
  defp usable(pairs, m) do
    pairs
    |> Enum.filter(fn p ->
      p.base.status == "completed" and p.test.status == "completed" and num(p.base, m) > 0 and
        num(p.test, m) > 0
    end)
    |> Enum.map(fn p -> {num(p.base, m), num(p.test, m), p.base_first?} end)
  end

  defp metric(pairs, m, iterations, seed) do
    case usable(pairs, m) do
      [] ->
        nil

      used ->
        logs = Enum.map(used, fn {b, t, _} -> :math.log(t / b) end)
        n = length(logs)
        {lo, hi} = bootstrap(logs, &mean/1, iterations, seed)
        {sum_ratio, {sum_lo, sum_hi}} = sum_interval(used, iterations, seed)
        sd = sd(logs)

        %{
          n: n,
          geo: :math.exp(mean(logs)),
          lo: :math.exp(lo),
          hi: :math.exp(hi),
          sum_ratio: sum_ratio,
          sum_lo: sum_lo,
          sum_hi: sum_hi,
          median: :math.exp(median(logs)),
          sd_log: sd,
          mde: if(sd && n >= 2, do: :math.exp(@z_power * sd / :math.sqrt(n)))
        }
    end
  end

  defp sum_interval(used, iterations, seed) do
    stat = fn items ->
      {b, t} = Enum.reduce(items, {0, 0}, fn {b, t, _}, {sb, st} -> {sb + b, st + t} end)
      t / b
    end

    {lo, hi} = bootstrap(used, stat, iterations, seed)
    {stat.(used), {lo, hi}}
  end

  # the second run's wall over the first run's, whichever arm ran first
  defp position(pairs, iterations, seed) do
    case usable(pairs, :wall_ms) do
      [] ->
        nil

      used ->
        logs =
          Enum.map(used, fn {b, t, base_first?} ->
            if base_first?, do: :math.log(t / b), else: :math.log(b / t)
          end)

        {lo, hi} = bootstrap(logs, &mean/1, iterations, seed)
        %{n: length(logs), geo: :math.exp(mean(logs)), lo: :math.exp(lo), hi: :math.exp(hi)}
    end
  end

  defp by_order(pairs, _iterations, _seed) do
    used = usable(pairs, :wall_ms)

    geo = fn rows ->
      if rows == [],
        do: nil,
        else: %{
          n: length(rows),
          geo: :math.exp(mean(Enum.map(rows, fn {b, t, _} -> :math.log(t / b) end)))
        }
    end

    %{
      base_first: geo.(Enum.filter(used, &elem(&1, 2))),
      base_second: geo.(Enum.reject(used, &elem(&1, 2)))
    }
  end

  defp per_pair(p) do
    %{
      pair: p.pair,
      ticket: p.ticket,
      base_first?: p.base_first?,
      base_resolved: resolved?(p.base),
      test_resolved: resolved?(p.test),
      base_wall: num(p.base, :wall_ms),
      test_wall: num(p.test, :wall_ms),
      base_calls: num(p.base, :tool_calls),
      test_calls: num(p.test, :tool_calls),
      base_tokens: num(p.base, :tokens),
      test_tokens: num(p.test, :tokens)
    }
  end

  defp mean(xs), do: Enum.sum(xs) / length(xs)

  defp sd(xs) when length(xs) < 2, do: nil

  defp sd(xs) do
    m = mean(xs)
    :math.sqrt(Enum.sum(Enum.map(xs, &((&1 - m) * (&1 - m)))) / (length(xs) - 1))
  end

  defp median(xs) do
    sorted = Enum.sort(xs)
    n = length(sorted)

    if rem(n, 2) == 1,
      do: Enum.at(sorted, div(n, 2)),
      else: (Enum.at(sorted, div(n, 2) - 1) + Enum.at(sorted, div(n, 2))) / 2
  end

  # percentile bootstrap of `stat` over `items` (resample with replacement); seeded, so reproducible
  defp bootstrap(items, stat, iterations, seed) do
    n = length(items)
    tuple = List.to_tuple(items)

    {samples, _} =
      Enum.map_reduce(1..iterations, :rand.seed_s(:exsss, {seed, seed + 1, seed + 2}), fn _,
                                                                                          state ->
        {picked, state} =
          Enum.map_reduce(1..n, state, fn _, st ->
            {i, st} = :rand.uniform_s(n, st)
            {elem(tuple, i - 1), st}
          end)

        {stat.(picked), state}
      end)

    sorted = Enum.sort(samples)
    {percentile(sorted, 0.025), percentile(sorted, 0.975)}
  end

  defp percentile(sorted, q) do
    idx = min(length(sorted) - 1, max(0, round(q * (length(sorted) - 1))))
    Enum.at(sorted, idx)
  end

  defp mde(%{mde: nil}), do: "-"
  defp mde(%{mde: m}), do: "x#{fmt(m)} / x#{fmt(1 / m)}"

  defp resolved_mark(true), do: "Y"
  defp resolved_mark(false), do: "n"

  defp secs(ms), do: Integer.to_string(div(ms, 1000))
  defp signed(n) when n > 0, do: "+#{n}"
  defp signed(n), do: Integer.to_string(n)

  defp fmt_p(p), do: :erlang.float_to_binary(p, decimals: 4)
  defp fmt(nil), do: "-"
  defp fmt(x), do: :erlang.float_to_binary(x * 1.0, decimals: 3)
end
