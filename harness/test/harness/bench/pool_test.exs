defmodule Harness.Bench.PoolTest do
  use ExUnit.Case, async: true

  alias Harness.Bench.Pool

  @header "date\tarm\tmodel\thost\trep\tticket\tstatus\tresolved\twall_ms\tsteps\ttool_calls\ttokens\tsuite\tcheck_detail\tmission_verdict\trepairs"

  defp row(arm, draw, ticket, resolved, opts \\ []) do
    %{
      date: "2026-12-12",
      arm: arm,
      model: "m",
      host: "host-a",
      rep: draw,
      ticket: ticket,
      status: Keyword.get(opts, :status, "completed"),
      resolved: to_string(resolved),
      wall_ms: Integer.to_string(Keyword.get(opts, :wall, 100_000)),
      steps: "10",
      tool_calls: Integer.to_string(Keyword.get(opts, :calls, 20)),
      tokens: Integer.to_string(Keyword.get(opts, :tokens, 500_000)),
      suite: "pass",
      check_detail: "ok",
      mission_verdict: "na",
      repairs: "na"
    }
  end

  # 30 paired cells over 3 draws x 10 tickets: 8 only the test arm resolves, 2 only the base arm,
  # 15 both, 5 neither.
  defp cells do
    kinds =
      List.duplicate({false, true}, 8) ++
        List.duplicate({true, false}, 2) ++
        List.duplicate({true, true}, 15) ++ List.duplicate({false, false}, 5)

    for {{b, t}, i} <- Enum.with_index(kinds),
        do: {"draw-#{div(i, 10) + 1}", "t#{rem(i, 10) + 1}", b, t}
  end

  defp rows(opts \\ []) do
    for {draw, ticket, b, t} <- cells(),
        r <- [
          row("base", draw, ticket, b, opts[:base] || []),
          row("test", draw, ticket, t, opts[:test] || [])
        ],
        do: r
  end

  test "the sign test is exact over the discordant cells (8 vs 2: 112/1024)" do
    r = Pool.pool(rows(), "base", "test")
    assert r.cells == 30
    assert r.draws == ["draw-1", "draw-2", "draw-3"]

    assert %{
             base_only: 2,
             test_only: 8,
             both: 15,
             neither: 5,
             base_resolved: 17,
             test_resolved: 23
           } = r.resolution

    assert_in_delta r.resolution.p, 112 / 1024, 1.0e-12
  end

  test "no discordant cell is p = 1, and a lopsided 6-0 is 2/64" do
    all_tie =
      for d <- ["a", "b"], t <- ["x", "y"], arm <- ["base", "test"], do: row(arm, d, t, true)

    assert Pool.pool(all_tie, "base", "test").resolution.p == 1.0

    six = for i <- 1..6, arm <- ["base", "test"], do: row(arm, "d", "t#{i}", arm == "test")
    assert_in_delta Pool.pool(six, "base", "test").resolution.p, 2 / 64, 1.0e-12
  end

  test "per ticket the draws are tallied as base-only / test-only / both / neither" do
    r = Pool.pool(rows(), "base", "test")
    assert Enum.all?(r.per_ticket, &(&1.cells == 3))

    totals =
      Enum.reduce(r.per_ticket, {0, 0, 0, 0}, fn t, {a, b, c, d} ->
        {a + t.base_only, b + t.test_only, c + t.both, d + t.neither}
      end)

    assert totals == {2, 8, 15, 5}
  end

  test "an env_blocked cell, an unpaired cell and a draw filter drop out; the last row of a cell wins" do
    rows =
      [
        row("base", "d1", "t1", true),
        row("test", "d1", "t1", false),
        # env_blocked in the test arm: the cell is not a comparison
        row("base", "d1", "t2", true),
        row("test", "d1", "t2", false, status: "env_blocked"),
        # only one arm ran it
        row("base", "d1", "t3", true),
        # a re-run appended later wins: the first row said false
        row("base", "d1", "t4", false),
        row("test", "d1", "t4", false),
        row("base", "d1", "t4", true),
        # another draw
        row("base", "d2", "t1", false),
        row("test", "d2", "t1", true)
      ]

    r = Pool.pool(rows, "base", "test")
    assert r.cells == 3
    assert %{base_only: 2, test_only: 1} = r.resolution

    only_d1 = Pool.pool(rows, "base", "test", draws: ["d1"])
    assert only_d1.cells == 2
    assert only_d1.draws == ["d1"]
  end

  test "a constant ratio has a degenerate interval at that ratio" do
    r =
      Pool.pool(
        rows(
          base: [wall: 100_000, calls: 20, tokens: 400_000],
          test: [wall: 200_000, calls: 10, tokens: 400_000]
        ),
        "base",
        "test"
      )

    assert %{ratio: 2.0, lo: 2.0, hi: 2.0, n: 30} = r.ratios.wall_ms
    assert %{ratio: 0.5, lo: 0.5, hi: 0.5} = r.ratios.tool_calls
    assert %{ratio: 1.0, lo: 1.0, hi: 1.0} = r.ratios.tokens
  end

  test "the paired bootstrap brackets the pooled ratio, reproduces under a seed, and cells need both arms completed" do
    walls = for {_, _, _, _} = c <- cells(), do: c

    base_rows =
      for {{d, t, b, _}, i} <- Enum.with_index(walls),
          do: row("base", d, t, b, wall: 100_000 + i * 1_000)

    test_rows =
      for {{d, t, _, tr}, i} <- Enum.with_index(walls),
          do:
            row("test", d, t, tr,
              wall: 50_000 + i * 3_000,
              status: if(i == 0, do: "failed", else: "completed")
            )

    rows = base_rows ++ test_rows

    a = Pool.pool(rows, "base", "test", iterations: 500, seed: 7)
    b = Pool.pool(rows, "base", "test", iterations: 500, seed: 7)
    assert a.ratios == b.ratios
    # cell 0 was not completed by the test arm: 29 cells enter the ratios, 30 the resolution table
    assert a.cells == 30
    assert a.ratios.wall_ms.n == 29
    wall = a.ratios.wall_ms
    assert wall.lo <= wall.ratio and wall.ratio <= wall.hi
    assert wall.lo < wall.hi
  end

  test "parse reads the 16-column file by position, skips the header, and tolerates 14 columns" do
    text =
      Enum.join(
        [
          @header,
          "2026-12-12\tharness\tm\t201\tdraw-1\tf5\tcompleted\ttrue\t1000\t3\t4\t500\tpass\tok\tna\tna",
          "2026-12-12\tharness\tm\t201\tdraw-1\tf6\tcompleted\tfalse\t2000\t3\t4\t600\tpass\tfailed"
        ],
        "\n"
      )

    assert [a, b] = Pool.parse(text)

    assert %{
             arm: "harness",
             rep: "draw-1",
             ticket: "f5",
             resolved: "true",
             wall_ms: "1000",
             tokens: "500",
             mission_verdict: "na"
           } = a

    assert %{
             ticket: "f6",
             resolved: "false",
             check_detail: "failed",
             mission_verdict: nil,
             repairs: nil
           } = b
  end

  test "the formatted table carries the p-value, the ratios and the small-sample caveat" do
    out = Pool.format(Pool.pool(rows(), "base", "test", iterations: 200))
    assert out =~ "p = 0.1094"
    assert out =~ "test/base"
    assert out =~ "CAVEAT"
    assert out =~ "not 30 independent samples"
  end

  describe "repeat/3: the noise of one arm drawn again" do
    defp repeat_rows do
      [
        # t1 solved in all three draws, t2 in one of three, t3 in none, t4 only drawn once
        row("a", "d1", "t1", true, wall: 100_000, calls: 10, tokens: 100),
        row("a", "d2", "t1", true, wall: 200_000, calls: 20, tokens: 200),
        row("a", "d3", "t1", true, wall: 100_000, calls: 10, tokens: 100),
        row("a", "d1", "t2", true, wall: 100_000, calls: 10, tokens: 100),
        row("a", "d2", "t2", false, wall: 100_000, calls: 10, tokens: 100),
        row("a", "d3", "t2", false, wall: 100_000, calls: 10, tokens: 100),
        row("a", "d1", "t3", false),
        row("a", "d2", "t3", false),
        row("a", "d3", "t3", false),
        row("a", "d1", "t4", true),
        # another arm and an env_blocked cell do not count
        row("b", "d1", "t1", false),
        row("a", "d3", "t4", true, status: "env_blocked")
      ]
    end

    test "counts unstable tickets and the pairwise flip rate" do
      r = Pool.repeat(repeat_rows(), "a")
      assert r.draws == ["d1", "d2", "d3"]
      by = Map.new(r.per_ticket, &{&1.ticket, &1})
      # t4 was drawn once (the second one is env_blocked): not a repeat
      assert Map.keys(by) |> Enum.sort() == ["t1", "t2", "t3"]
      assert %{resolved: 3, draws: 3, unstable: false} = by["t1"]
      assert %{resolved: 1, draws: 3, unstable: true} = by["t2"]
      assert %{resolved: 0, unstable: false} = by["t3"]
      # t2: 3 pairs of draws, 2 of them disagree; the others 0 of 3
      assert r.unstable == 1
      assert {r.flips, r.pairs} == {2, 9}
      assert_in_delta r.flip_rate, 2 / 9, 1.0e-12
    end

    test "draw totals use only the tickets every draw completed" do
      r = Pool.repeat(repeat_rows(), "a")
      [d1, d2, _d3] = r.per_draw
      assert d1.resolved == 3 and d2.resolved == 1
      # t4 is not common (one draw, one env_blocked): t1..t3 only
      assert d1.common_cells == 3
      assert d1.tool_calls == 10 + 10 + 20
      assert d2.tool_calls == 20 + 10 + 20
    end

    test "the table names the flip rate and the unstable ticket" do
      out =
        Pool.format_repeat(Pool.repeat(repeat_rows(), "a"), %{
          "t2" => %{tier: "discriminating", basis: ""}
        })

      assert out =~ "2 of 9 same-ticket draw pairs disagree"
      assert out =~ "t2"
      assert out =~ "UNSTABLE"
      assert out =~ "[discriminating]"
    end
  end

  test "format with tiers prints each ticket's tier and a per-tier roll-up" do
    tiers = %{"t1" => %{tier: "easy", basis: ""}, "t2" => %{tier: "hard", basis: ""}}
    out = Pool.format(Pool.pool(rows(), "base", "test", iterations: 50), tiers)
    assert out =~ ~r/t1 .*\[easy\]/
    assert out =~ "per tier:"
    assert out =~ ~r/untiered/
  end
end
