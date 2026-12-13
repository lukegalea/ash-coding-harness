defmodule Harness.Bench.Interval do
  @moduledoc """
  Intervals for the call-level instruments. Pure; no I/O.

  Two kinds, because a call-level rate has two honest readings:

    * `wilson/2` — the Wilson score interval of a proportion `k / n`, **assuming the n calls are
      independent**. It is the width the call count alone buys.
    * `ratio/2` and `difference/3` — a percentile bootstrap that resamples **runs** (clusters), not
      calls: the calls of one run share a ticket, a model state and a context, so they are not
      independent samples, and the run is the unit a draw repeats. A cluster is a `{numerator,
      denominator}` pair per run (`{errors, calls}`, `{wasted, calls}`, `{tokens, successes}`);
      the statistic is `sum(numerators) / sum(denominators)` over the resampled runs. The generator
      is seeded, so a table reproduces.

  Report both: the Wilson interval says what n calls could show; the cluster interval says what the
  runs drawn support. When they disagree the cluster one is the one to believe.
  """

  @z 1.959963984540054

  @type interval :: %{
          point: float() | nil,
          lo: float() | nil,
          hi: float() | nil,
          n: non_neg_integer()
        }

  @doc """
  The 95% Wilson score interval of `k` successes in `n` trials, `%{point:, lo:, hi:, n:}`. With
  `n == 0` there is no estimate: all three are nil.
  """
  @spec wilson(non_neg_integer(), non_neg_integer()) :: interval()
  def wilson(_k, 0), do: %{point: nil, lo: nil, hi: nil, n: 0}

  def wilson(k, n) when is_integer(k) and is_integer(n) and k >= 0 and k <= n do
    p = k / n
    z2 = @z * @z
    denom = 1 + z2 / n
    center = (p + z2 / (2 * n)) / denom
    half = @z * :math.sqrt(p * (1 - p) / n + z2 / (4 * n * n)) / denom
    %{point: p, lo: max(center - half, 0.0), hi: min(center + half, 1.0), n: n}
  end

  @doc """
  The ratio `sum(num) / sum(den)` of `clusters` (`[{num, den}]`, one per run) with a 95% percentile
  bootstrap interval over resampled clusters. Options: `:iterations` (default 5000), `:seed`
  (default 1). `n` is the number of clusters. A resample whose denominators sum to zero is skipped;
  no clusters, or a zero total denominator, give nils.
  """
  @spec ratio([{number(), number()}], keyword()) :: interval()
  def ratio(clusters, opts \\ []) do
    n = length(clusters)

    case point(clusters) do
      nil ->
        %{point: nil, lo: nil, hi: nil, n: n}

      point ->
        samples = resample(clusters, opts) |> Enum.reject(&is_nil/1) |> Enum.sort()
        %{point: point, lo: percentile(samples, 0.025), hi: percentile(samples, 0.975), n: n}
    end
  end

  @doc """
  The difference `ratio(b) - ratio(a)` of two arms' cluster ratios with a 95% bootstrap interval:
  each arm's runs are resampled independently (the arms ran different runs). `n` is `{na, nb}`.
  """
  @spec difference([{number(), number()}], [{number(), number()}], keyword()) :: %{
          point: float() | nil,
          lo: float() | nil,
          hi: float() | nil,
          n: {non_neg_integer(), non_neg_integer()}
        }
  def difference(a, b, opts \\ []) do
    n = {length(a), length(b)}

    with pa when not is_nil(pa) <- point(a), pb when not is_nil(pb) <- point(b) do
      seed = opts[:seed] || 1
      sa = resample(a, Keyword.put(opts, :seed, seed))
      sb = resample(b, Keyword.put(opts, :seed, seed + 1000))

      diffs =
        Enum.zip(sa, sb)
        |> Enum.flat_map(fn
          {x, y} when not is_nil(x) and not is_nil(y) -> [y - x]
          _ -> []
        end)
        |> Enum.sort()

      %{point: pb - pa, lo: percentile(diffs, 0.025), hi: percentile(diffs, 0.975), n: n}
    else
      _ -> %{point: nil, lo: nil, hi: nil, n: n}
    end
  end

  defp point(clusters) do
    {num, den} = totals(clusters)
    if den > 0, do: num / den
  end

  defp totals(clusters),
    do: Enum.reduce(clusters, {0, 0}, fn {n, d}, {sn, sd} -> {sn + n, sd + d} end)

  # `iterations` resampled ratios (nil where the resample's denominator is zero), in draw order.
  defp resample([], _opts), do: []

  defp resample(clusters, opts) do
    iterations = opts[:iterations] || 5000
    seed = opts[:seed] || 1
    n = length(clusters)
    tuple = List.to_tuple(clusters)

    {samples, _state} =
      Enum.map_reduce(1..iterations, :rand.seed_s(:exsss, {seed, seed + 1, seed + 2}), fn _,
                                                                                          state ->
        {picked, state} =
          Enum.map_reduce(1..n, state, fn _, st ->
            {i, st} = :rand.uniform_s(n, st)
            {elem(tuple, i - 1), st}
          end)

        {num, den} = totals(picked)
        {if(den > 0, do: num / den), state}
      end)

    samples
  end

  defp percentile([], _q), do: nil

  defp percentile(sorted, q) do
    idx = min(length(sorted) - 1, max(0, round(q * (length(sorted) - 1))))
    Enum.at(sorted, idx)
  end
end
