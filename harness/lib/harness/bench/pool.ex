defmodule Harness.Bench.Pool do
  @moduledoc """
  Pools repeated draws of one arm pair into a single paired table (bench v3).

  A *draw* is one fire of the bench: its rows carry the draw's label in the `rep` column of
  the TSV `scripts/bench-ab.sh` writes (16 columns, `acceptance/ab/*.tsv`; older files have
  14, the last two read as nil; an interleaved fire writes 18, `pair` and `order`, which
  older files read as nil: see `Harness.Bench.Pool.Pairs` and `pairs/4`). A *cell* is one (draw, ticket) pair; the two arms of a pair
  ran on the same cells, so the comparison is paired. Pooling N draws of the same arm pair over
  T tickets gives N x T paired cells.

  What it reports, all pure (no I/O beyond `read/1`, no model call):

    * per ticket: wins, losses and ties across the draws (`base_only` is a cell the base arm
      resolved and the test arm did not, `test_only` the reverse, `both`/`neither` the ties);
    * resolution: the exact two-sided sign test over the discordant cells
      (`Harness.Bench.Stats.sign_test_p/2`);
    * wall, tool calls and tokens: the ratio `test / base` of the pooled sums over the cells
      both arms completed, with a paired percentile-bootstrap interval (resample cells with
      replacement, keep the pairing). The generator is seeded, so a table reproduces.

  Rules for what counts as a cell: the last row per (draw, ticket, arm) wins (a re-run
  appends, as in `priv/bench/analyze_ab.exs`); a cell where either arm is `env_blocked` is
  dropped from every statistic (the arm did not get to attempt it); the ratios use only
  cells where both arms are `completed` and report positive wall, calls and tokens.

  The caveat is part of the result: a pooled n is a count of *cells*, not of independent
  ticket-skill samples. Draws of one ticket share the ticket, and one model, so the sign test
  is an approximation that treats cells as exchangeable; the interval shows the sampling
  spread of the ratio over the cells drawn, not over tickets one has not drawn.
  """

  alias Harness.Bench.Stats

  @columns ~w(date arm model host rep ticket status resolved wall_ms steps tool_calls tokens suite check_detail mission_verdict repairs pair order)a

  @type row :: %{required(atom()) => String.t() | nil}

  @doc "The rows of TSV files (header skipped, columns by position)."
  @spec read([Path.t()]) :: [row()]
  def read(paths) when is_list(paths) do
    paths |> Enum.flat_map(&(&1 |> File.read!() |> parse()))
  end

  @doc "Parses TSV text (a header line, then rows), by column position."
  @spec parse(String.t()) :: [row()]
  def parse(text) when is_binary(text) do
    text
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "date\t"))
    |> Enum.map(fn line ->
      fields = String.split(line, "\t")
      @columns |> Enum.with_index() |> Map.new(fn {col, i} -> {col, Enum.at(fields, i)} end)
    end)
  end

  @doc """
  The exact-pair analysis of an interleaved fire's rows: see `Harness.Bench.Pool.Pairs`.
  """
  @spec pairs([row()], String.t(), String.t(), keyword()) :: map()
  defdelegate pairs(rows, base, test, opts \\ []), to: Harness.Bench.Pool.Pairs, as: :analyze

  @doc """
  Pools the rows of arm `base` and arm `test`.

  Options: `:draws` (labels to keep, default all that carry both arms), `:tickets` (default
  all), `:iterations` (bootstrap resamples, default 10_000), `:seed` (default 1).
  """
  @spec pool([row()], String.t(), String.t(), keyword()) :: map()
  def pool(rows, base, test, opts \\ []) when is_binary(base) and is_binary(test) do
    draws = opts[:draws]
    tickets = opts[:tickets]

    last =
      rows
      |> Enum.filter(&(&1.arm in [base, test]))
      |> Enum.filter(&(is_nil(draws) or &1.rep in draws))
      |> Enum.filter(&(is_nil(tickets) or &1.ticket in tickets))
      |> Enum.reduce(%{}, fn r, acc -> Map.put(acc, {r.rep, r.ticket, r.arm}, r) end)

    cells =
      last
      |> Map.keys()
      |> Enum.map(fn {rep, ticket, _arm} -> {rep, ticket} end)
      |> Enum.uniq()
      |> Enum.sort()
      |> Enum.flat_map(fn {rep, ticket} ->
        with %{} = b <- last[{rep, ticket, base}],
             %{} = t <- last[{rep, ticket, test}],
             false <- b.status == "env_blocked" or t.status == "env_blocked" do
          [%{draw: rep, ticket: ticket, base: b, test: t}]
        else
          _ -> []
        end
      end)

    tally = tally(cells)

    %{
      base: base,
      test: test,
      draws: cells |> Enum.map(& &1.draw) |> Enum.uniq() |> Enum.sort(),
      cells: length(cells),
      resolution: Map.put(tally, :p, Stats.sign_test_p(tally.base_only, tally.test_only)),
      per_ticket: per_ticket(cells),
      ratios: ratios(cells, opts[:iterations] || 10_000, opts[:seed] || 1),
      caveat: caveat(length(cells))
    }
  end

  @doc """
  A plain-text table of `pool/4`'s result. `tiers` (`Harness.Bench.Tiers.read/1`) adds each
  ticket's tier to its line and a per-tier roll-up of the cells.
  """
  @spec format(map(), %{optional(String.t()) => map()}) :: String.t()
  def format(%{} = r, tiers \\ %{}) do
    res = r.resolution

    head = [
      "arm pair: base=#{r.base}  test=#{r.test}",
      "draws pooled: #{Enum.join(r.draws, ", ")}   paired cells: #{r.cells}",
      "",
      "resolution (cells): base #{res.base_resolved}/#{r.cells}, test #{res.test_resolved}/#{r.cells}; " <>
        "base-only #{res.base_only}, test-only #{res.test_only}, both #{res.both}, neither #{res.neither}",
      "sign test over the #{res.base_only + res.test_only} discordant cells: p = #{fmt_p(res.p)} (exact, two-sided)",
      ""
    ]

    ratios =
      for {name, x} <- [
            wall_ms: r.ratios.wall_ms,
            tool_calls: r.ratios.tool_calls,
            tokens: r.ratios.tokens
          ] do
        case x do
          nil ->
            "#{name}: no cell completed by both arms"

          %{ratio: ratio, lo: lo, hi: hi, n: n} ->
            "#{name}: test/base = #{fmt(ratio)}  95% bootstrap [#{fmt(lo)}, #{fmt(hi)}]  (#{n} cells)"
        end
      end

    tickets =
      ["", "per ticket (base-only / test-only / both / neither):"] ++
        for t <- r.per_ticket do
          "  #{String.pad_trailing(t.ticket, 26)} #{t.base_only} / #{t.test_only} / #{t.both} / #{t.neither}   " <>
            "(#{t.cells} cells)#{tier_label(tiers, t.ticket)}"
        end

    Enum.join(
      head ++
        ratios ++ tickets ++ tier_rollup(r.per_ticket, tiers) ++ ["", "CAVEAT: " <> r.caveat],
      "\n"
    )
  end

  @doc """
  The draw-to-draw noise of ONE arm: the same tickets drawn again. Pairs the rows of `arm` by
  (draw, ticket) like `pool/4` (last row wins, `env_blocked` cells dropped) and reports

    * per draw: resolved cells, and the summed wall, tool calls and tokens over the tickets every
      draw completed (so the draws are comparable);
    * per ticket drawn at least twice: how many draws resolved it (`unstable` = some, not all);
    * `flip_rate`: of all pairs of draws on the same ticket, the share that disagree on
      `resolved`. This is the discordance two arms with NO difference between them would show per
      cell, the number an A/B's discordant cells have to beat.

  Options: `:draws`, `:tickets` (as `pool/4`).
  """
  @spec repeat([row()], String.t(), keyword()) :: map()
  def repeat(rows, arm, opts \\ []) when is_binary(arm) do
    draws = opts[:draws]
    tickets = opts[:tickets]

    cells =
      rows
      |> Enum.filter(&(&1.arm == arm and &1.status != "env_blocked"))
      |> Enum.filter(&(is_nil(draws) or &1.rep in draws))
      |> Enum.filter(&(is_nil(tickets) or &1.ticket in tickets))
      |> Enum.reduce(%{}, fn r, acc -> Map.put(acc, {r.rep, r.ticket}, r) end)
      |> Map.values()

    labels = cells |> Enum.map(& &1.rep) |> Enum.uniq() |> Enum.sort()

    per_ticket =
      cells
      |> Enum.group_by(& &1.ticket)
      |> Enum.filter(fn {_t, cs} -> length(cs) >= 2 end)
      |> Enum.map(fn {ticket, cs} ->
        n = length(cs)
        k = Enum.count(cs, &resolved?/1)

        %{
          ticket: ticket,
          draws: n,
          resolved: k,
          unstable: k > 0 and k < n,
          pair_flips: k * (n - k),
          pairs: div(n * (n - 1), 2)
        }
      end)
      |> Enum.sort_by(& &1.ticket)

    pairs = Enum.sum(Enum.map(per_ticket, & &1.pairs))
    flips = Enum.sum(Enum.map(per_ticket, & &1.pair_flips))

    # tickets that every labelled draw completed, for the comparable sums
    common =
      cells
      |> Enum.group_by(& &1.ticket)
      |> Enum.filter(fn {_t, cs} ->
        length(cs) == length(labels) and Enum.all?(cs, &(&1.status == "completed"))
      end)
      |> Enum.map(&elem(&1, 0))

    per_draw =
      for d <- labels do
        mine = Enum.filter(cells, &(&1.rep == d))
        shared = Enum.filter(mine, &(&1.ticket in common))

        %{
          draw: d,
          cells: length(mine),
          resolved: Enum.count(mine, &resolved?/1),
          common_cells: length(shared),
          wall_ms: Enum.sum(Enum.map(shared, &num(&1, :wall_ms))),
          tool_calls: Enum.sum(Enum.map(shared, &num(&1, :tool_calls))),
          tokens: Enum.sum(Enum.map(shared, &num(&1, :tokens)))
        }
      end

    %{
      arm: arm,
      draws: labels,
      per_draw: per_draw,
      per_ticket: per_ticket,
      unstable: Enum.count(per_ticket, & &1.unstable),
      flip_rate: if(pairs > 0, do: flips / pairs),
      flips: flips,
      pairs: pairs
    }
  end

  @doc "A plain-text table of `repeat/3`'s result."
  @spec format_repeat(map(), %{optional(String.t()) => map()}) :: String.t()
  def format_repeat(%{} = r, tiers \\ %{}) do
    draws =
      for d <- r.per_draw do
        "  #{String.pad_trailing(d.draw, 10)} resolved #{d.resolved}/#{d.cells}   over the #{d.common_cells} common tickets: " <>
          "wall #{d.wall_ms} ms, calls #{d.tool_calls}, tokens #{d.tokens}"
      end

    spread =
      for m <- [:wall_ms, :tool_calls, :tokens],
          vals = Enum.map(r.per_draw, &Map.fetch!(&1, m)),
          Enum.all?(vals, &(&1 > 0)) do
        "  #{m}: max/min over draws = #{fmt(Enum.max(vals) / Enum.min(vals))}"
      end

    tickets =
      for t <- r.per_ticket do
        "  #{String.pad_trailing(t.ticket, 26)} resolved in #{t.resolved} of #{t.draws} draws#{if t.unstable, do: "  UNSTABLE", else: ""}#{tier_label(tiers, t.ticket)}"
      end

    flip =
      case r.flip_rate do
        nil ->
          "no ticket was drawn twice"

        f ->
          "draw-to-draw flip rate: #{r.flips} of #{r.pairs} same-ticket draw pairs disagree on resolved (#{fmt(f)}); #{r.unstable} of #{length(r.per_ticket)} tickets unstable"
      end

    Enum.join(
      ["arm: #{r.arm}   draws: #{Enum.join(r.draws, ", ")}", "per draw:"] ++
        draws ++
        ["", "spread of the draw totals (the noise a wall/calls/tokens ratio has to beat):"] ++
        spread ++ ["", flip, "", "per ticket:"] ++ tickets,
      "\n"
    )
  end

  defp tier_label(tiers, ticket) do
    case Map.get(tiers, ticket) do
      %{tier: tier} -> "  [#{tier}]"
      _ -> ""
    end
  end

  defp tier_rollup(_per_ticket, tiers) when map_size(tiers) == 0, do: []

  defp tier_rollup(per_ticket, tiers) do
    rows =
      per_ticket
      |> Enum.group_by(&(get_in(tiers, [&1.ticket, :tier]) || "untiered"))
      |> Enum.sort()
      |> Enum.map(fn {tier, ts} ->
        sum = fn k -> ts |> Enum.map(&Map.fetch!(&1, k)) |> Enum.sum() end

        "  #{String.pad_trailing(tier, 14)} #{length(ts)} tickets, #{sum.(:cells)} cells: " <>
          "base-only #{sum.(:base_only)}, test-only #{sum.(:test_only)}, both #{sum.(:both)}, neither #{sum.(:neither)}"
      end)

    ["", "per tier:" | rows]
  end

  # --- internals ---------------------------------------------------------------

  defp resolved?(row), do: row.resolved == "true"

  defp tally(cells) do
    Enum.reduce(
      cells,
      %{base_resolved: 0, test_resolved: 0, base_only: 0, test_only: 0, both: 0, neither: 0},
      fn c, acc ->
        {b, t} = {resolved?(c.base), resolved?(c.test)}

        acc
        |> bump(:base_resolved, b)
        |> bump(:test_resolved, t)
        |> bump(kind(b, t), true)
      end
    )
  end

  defp kind(true, true), do: :both
  defp kind(false, false), do: :neither
  defp kind(true, false), do: :base_only
  defp kind(false, true), do: :test_only

  defp bump(acc, key, true), do: Map.update!(acc, key, &(&1 + 1))
  defp bump(acc, _key, false), do: acc

  defp per_ticket(cells) do
    cells
    |> Enum.group_by(& &1.ticket)
    |> Enum.map(fn {ticket, cs} ->
      t = tally(cs)

      %{
        ticket: ticket,
        cells: length(cs),
        base_only: t.base_only,
        test_only: t.test_only,
        both: t.both,
        neither: t.neither
      }
    end)
    |> Enum.sort_by(& &1.ticket)
  end

  defp ratios(cells, iterations, seed) do
    done =
      Enum.filter(cells, fn c ->
        c.base.status == "completed" and c.test.status == "completed" and
          Enum.all?([:wall_ms, :tool_calls, :tokens], fn m ->
            num(c.base, m) > 0 and num(c.test, m) > 0
          end)
      end)

    for m <- [:wall_ms, :tool_calls, :tokens], into: %{} do
      pairs = Enum.map(done, &{num(&1.base, m), num(&1.test, m)})
      {m, ratio_interval(pairs, iterations, seed)}
    end
  end

  defp num(row, key) do
    case Integer.parse(row[key] || "") do
      {n, _} -> n
      :error -> 0
    end
  end

  defp ratio_interval([], _iterations, _seed), do: nil

  defp ratio_interval(pairs, iterations, seed) do
    point = ratio(pairs)
    n = length(pairs)
    tuple = List.to_tuple(pairs)

    {samples, _state} =
      Enum.map_reduce(1..iterations, :rand.seed_s(:exsss, {seed, seed + 1, seed + 2}), fn _,
                                                                                          state ->
        {picked, state} =
          Enum.map_reduce(1..n, state, fn _, st ->
            {i, st} = :rand.uniform_s(n, st)
            {elem(tuple, i - 1), st}
          end)

        {ratio(picked), state}
      end)

    sorted = Enum.sort(samples)
    %{ratio: point, lo: percentile(sorted, 0.025), hi: percentile(sorted, 0.975), n: n}
  end

  defp ratio(pairs) do
    {b, t} = Enum.reduce(pairs, {0, 0}, fn {b, t}, {sb, st} -> {sb + b, st + t} end)
    t / b
  end

  defp percentile(sorted, q) do
    idx = min(length(sorted) - 1, max(0, round(q * (length(sorted) - 1))))
    Enum.at(sorted, idx)
  end

  defp caveat(cells) do
    "#{cells} pooled cells are not #{cells} independent samples: draws repeat the same tickets with one model, " <>
      "so the exact sign test treats the cells as exchangeable and the interval spreads over the cells drawn, " <>
      "not over tickets not drawn. A small p on few discordant cells, or a wide interval, is a lead, not a verdict."
  end

  defp fmt_p(p), do: :erlang.float_to_binary(p, decimals: 4)
  defp fmt(x), do: :erlang.float_to_binary(x * 1.0, decimals: 3)
end
