defmodule Harness.Bench.IntervalTest do
  @moduledoc """
  The intervals under the call-level instruments, against hand-computed values. The Wilson numbers
  are the closed form: for k of n, with z = 1.96,
  `centre = (p + z^2/2n) / (1 + z^2/n)`, `half = z * sqrt(p(1-p)/n + z^2/4n^2) / (1 + z^2/n)`.
  """

  use ExUnit.Case, async: true

  alias Harness.Bench.Interval

  test "wilson: 5 of 10 is symmetric about one half" do
    # centre 0.5; half = 1.96 * sqrt(0.025 + 0.009604) / 1.38416 = 0.26341
    w = Interval.wilson(5, 10)
    assert w.point == 0.5
    assert_in_delta w.lo, 0.2366, 0.0005
    assert_in_delta w.hi, 0.7634, 0.0005
    assert w.n == 10
  end

  test "wilson: zero of ten is bounded below by zero, above by z^2/(n+z^2)" do
    w = Interval.wilson(0, 10)
    assert w.point == 0.0
    assert_in_delta w.lo, 0.0, 1.0e-9
    # 3.8416 / 13.8416
    assert_in_delta w.hi, 0.2775, 0.0005
  end

  test "wilson: ten of ten is bounded above by one, below by n/(n+z^2)" do
    w = Interval.wilson(10, 10)
    assert_in_delta w.hi, 1.0, 1.0e-9
    # 10 / 13.8416
    assert_in_delta w.lo, 0.7225, 0.0005
  end

  test "wilson: no trials is no estimate" do
    assert Interval.wilson(0, 0) == %{point: nil, lo: nil, hi: nil, n: 0}
  end

  test "ratio: identical runs have a zero-width interval at the pooled ratio" do
    r = Interval.ratio([{1, 2}, {1, 2}, {1, 2}], iterations: 200)
    assert r.point == 0.5
    assert r.lo == 0.5 and r.hi == 0.5
    assert r.n == 3
  end

  test "ratio: two runs, 0 of 1 and 1 of 1, span the whole range the resampling can produce" do
    # resamples are {0,1}x2 -> 0, mixed -> 0.5, {1,1}x2 -> 1, each of the first and last with
    # probability 1/4, so the 2.5th percentile is 0 and the 97.5th is 1
    r = Interval.ratio([{0, 1}, {1, 1}], iterations: 4000)
    assert r.point == 0.5
    assert r.lo == 0.0
    assert r.hi == 1.0
  end

  test "ratio: pools numerators and denominators, not per-run ratios" do
    # 1/10 and 9/10 pool to 10/20, not the mean of 0.1 and 0.9 weighted equally by run size
    assert Interval.ratio([{1, 10}, {9, 10}], iterations: 10).point == 0.5
    assert Interval.ratio([{1, 1}, {1, 99}], iterations: 10).point == 0.02
  end

  test "ratio: nothing to divide is nil, not a crash" do
    assert %{point: nil, lo: nil, hi: nil, n: 0} = Interval.ratio([])
    assert %{point: nil, n: 2} = Interval.ratio([{0, 0}, {0, 0}])
  end

  test "ratio: a seed reproduces the interval" do
    clusters = [{1, 3}, {0, 4}, {2, 2}, {1, 5}]

    assert Interval.ratio(clusters, seed: 7, iterations: 300) ==
             Interval.ratio(clusters, seed: 7, iterations: 300)
  end

  test "difference: arms whose runs never vary differ by exactly the gap" do
    d = Interval.difference([{0, 1}, {0, 1}], [{1, 1}, {1, 1}], iterations: 200)
    assert d.point == 1.0
    assert d.lo == 1.0 and d.hi == 1.0
    assert d.n == {2, 2}
  end

  test "difference: overlapping arms straddle zero" do
    a = [{0, 1}, {1, 1}, {0, 1}, {1, 1}]
    d = Interval.difference(a, a, iterations: 2000)
    assert d.point == 0.0
    assert d.lo < 0 and d.hi > 0
  end

  test "difference: an arm with no denominator has no difference" do
    assert %{point: nil, lo: nil, hi: nil} = Interval.difference([{0, 0}], [{1, 1}])
  end
end
