defmodule Harness.Bench.StatsTest do
  use ExUnit.Case, async: true

  alias Harness.Bench.Stats

  test "no discordant cells is p = 1" do
    assert Stats.sign_test_p(0, 0) == 1.0
    assert Stats.sign_test_p(3, 3) == 1.0
  end

  test "exact two-sided sign test values" do
    # 3 vs 0: 2 * (1/8) = 0.25
    assert_in_delta Stats.sign_test_p(3, 0), 0.25, 1.0e-12
    # 6 vs 0: 2 / 64
    assert_in_delta Stats.sign_test_p(0, 6), 0.03125, 1.0e-12
    # 8 vs 2: 2 * (1 + 10 + 45) / 1024
    assert_in_delta Stats.sign_test_p(8, 2), 112 / 1024, 1.0e-12
    # symmetric
    assert Stats.sign_test_p(2, 8) == Stats.sign_test_p(8, 2)
  end

  test "a 3-of-30 resolved gap can be luck" do
    # harness resolves 3 cells omp-wb misses, and nothing else differs
    assert Stats.sign_test_p(3, 0) > 0.05
  end

  test "pairs only shared cells and tallies the four kinds" do
    a = %{
      {1, "t1"} => true,
      {1, "t2"} => true,
      {1, "t3"} => false,
      {1, "t4"} => false,
      {1, "only_a"} => true
    }

    b = %{
      {1, "t1"} => true,
      {1, "t2"} => false,
      {1, "t3"} => true,
      {1, "t4"} => false,
      {1, "only_b"} => true
    }

    assert %{pairs: 4, both: 1, neither: 1, b: 1, c: 1, p: 1.0} = Stats.paired(a, b)
  end
end
