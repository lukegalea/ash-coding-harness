defmodule Harness.Bench.Pool.PairsTest do
  use ExUnit.Case, async: true

  alias Harness.Bench.Pool
  alias Harness.Bench.Pool.Pairs

  @header "date\tarm\tmodel\thost\trep\tticket\tstatus\tresolved\twall_ms\tsteps\ttool_calls\ttokens\tsuite\tcheck_detail\tmission_verdict\trepairs\tpair\torder"

  defp row(arm, pair, order, resolved, opts \\ []) do
    [draw, ticket] = String.split(pair, ".", parts: 2)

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
      repairs: "na",
      pair: pair,
      order: Integer.to_string(order)
    }
  end

  # One adjacent pair; the base arm ran first when `base_first?`.
  defp pair(id, base_first?, {b_res, t_res}, {b_wall, t_wall}, extra \\ []) do
    {bo, to} = if base_first?, do: {1, 2}, else: {2, 1}

    [
      row("A", id, bo, b_res, [wall: b_wall] ++ Keyword.get(extra, :base, [])),
      row("B", id, to, t_res, [wall: t_wall] ++ Keyword.get(extra, :test, []))
    ]
  end

  defp analyze(pairs, opts \\ []),
    do: Pairs.analyze(List.flatten(pairs), "A", "B", [iterations: 400, seed: 3] ++ opts)

  describe "resolution" do
    test "discordant pairs, the exact sign test, the point difference and the flip rate" do
      # 10 pairs: 1 A-only, 4 B-only, 3 both, 2 neither
      kinds =
        [{true, false}] ++
          List.duplicate({false, true}, 4) ++
          List.duplicate({true, true}, 3) ++ List.duplicate({false, false}, 2)

      pairs =
        for {k, i} <- Enum.with_index(kinds),
            do: pair("d1.t#{i}", rem(i, 2) == 0, k, {100_000, 100_000})

      r = analyze(pairs)

      assert r.n == 10

      assert %{
               base_only: 1,
               test_only: 4,
               both: 3,
               neither: 2,
               base_resolved: 4,
               test_resolved: 7,
               difference: 3
             } = r.resolution

      # 4 vs 1: n = 5, tail P(X <= 1) = (1 + 5) / 32, two-sided 12/32
      assert_in_delta r.resolution.p, 12 / 32, 1.0e-12
      assert_in_delta r.resolution.flip_rate, 0.5, 1.0e-12
    end

    test "two identical-looking arms with no discordant pair: p = 1, flip rate 0" do
      r = analyze(for i <- 1..6, do: pair("d1.t#{i}", rem(i, 2) == 0, {true, true}, {1000, 1000}))
      assert r.resolution.p == 1.0
      assert r.resolution.flip_rate == 0.0
    end
  end

  describe "which rows are a pair" do
    test "incomplete and env_blocked pairs drop, the last row wins, rows without a pair id and other arms are ignored, draws filter" do
      rows =
        List.flatten([
          pair("d1.keep", true, {true, false}, {100_000, 100_000}),
          # only the A arm ran this one (a fire aborted between the two runs)
          [row("A", "d1.half", 1, true)],
          # B env_blocked
          pair("d1.blocked", true, {true, true}, {1, 1}, test: [status: "env_blocked"]),
          # a re-run of keep appended later: A now resolves false too -> both false
          [row("A", "d1.keep", 1, false)],
          # a sequential row (no pair id) and another arm
          [%{row("A", "d1.seq", 1, true) | pair: nil, order: nil}, row("C", "d1.keep", 1, true)],
          pair("d2.other", false, {false, true}, {100_000, 100_000})
        ])

      r = Pairs.analyze(rows, "A", "B", iterations: 50)
      assert r.n == 2
      assert r.dropped == %{incomplete: 1, env_blocked: 1}
      assert r.draws == ["d1", "d2"]
      # keep: A false (the re-run), B false; other: A false, B true
      assert %{both: 0, neither: 1, test_only: 1, base_only: 0} = r.resolution

      only_d2 = Pairs.analyze(rows, "A", "B", iterations: 50, draws: ["d2"])
      assert only_d2.n == 1
    end

    test "parse reads columns 17-18 (pair, order) and nil for a 16-column row" do
      text =
        Enum.join(
          [
            @header,
            "2026-12-12\tA\tm\t201\td1\tf5\tcompleted\ttrue\t1000\t3\t4\t500\tpass\tok\tna\tna\td1.f5\t2",
            "2026-12-12\tA\tm\t201\td1\tf6\tcompleted\tfalse\t2000\t3\t4\t600\tpass\tok\tna\tna"
          ],
          "\n"
        )

      assert [%{pair: "d1.f5", order: "2"}, %{pair: nil, order: nil}] = Pool.parse(text)
    end
  end

  describe "the paired differences" do
    test "a constant 2x wall has a degenerate interval at 2, zero dispersion and a detectable-effect of 1" do
      r =
        analyze(
          for i <- 1..8, do: pair("d1.t#{i}", rem(i, 2) == 0, {true, true}, {100_000, 200_000})
        )

      wall = r.metrics.wall_ms
      assert_in_delta wall.geo, 2.0, 1.0e-9
      assert_in_delta wall.lo, 2.0, 1.0e-9
      assert_in_delta wall.hi, 2.0, 1.0e-9
      assert_in_delta wall.sum_ratio, 2.0, 1.0e-9
      assert_in_delta wall.sd_log, 0.0, 1.0e-9
      assert_in_delta wall.mde, 1.0, 1.0e-9
      assert wall.n == 8
      # tokens and calls were equal in both arms
      assert_in_delta r.metrics.tokens.geo, 1.0, 1.0e-9
    end

    test "the dispersion is the sample sd of the pair log-ratios, and the detectable ratio follows from it" do
      # ln(test/base) = +0.1, -0.1, +0.1, -0.1  -> mean 0, sample sd = sqrt(0.04 / 3)
      up = round(100_000 * :math.exp(0.1))
      down = round(100_000 * :math.exp(-0.1))

      pairs = [
        pair("d1.a", true, {true, true}, {100_000, up}),
        pair("d1.b", false, {true, true}, {100_000, down}),
        pair("d1.c", true, {true, true}, {100_000, up}),
        pair("d1.d", false, {true, true}, {100_000, down})
      ]

      wall = analyze(pairs).metrics.wall_ms
      assert_in_delta wall.sd_log, :math.sqrt(0.04 / 3), 1.0e-4
      assert_in_delta wall.geo, 1.0, 1.0e-4

      assert_in_delta wall.mde,
                      :math.exp((1.959964 + 0.841621) * :math.sqrt(0.04 / 3) / 2),
                      1.0e-3

      assert wall.lo <= wall.geo and wall.geo <= wall.hi
    end

    test "metrics use only pairs both arms completed with positive values; resolution still counts them" do
      pairs = [
        pair("d1.a", true, {true, true}, {100_000, 50_000}),
        pair("d1.b", false, {true, false}, {100_000, 50_000}, test: [status: "failed"]),
        pair("d1.c", true, {true, true}, {100_000, 50_000}, base: [tokens: 0])
      ]

      r = analyze(pairs)
      assert r.n == 3
      assert r.metrics.wall_ms.n == 2
      assert r.metrics.tokens.n == 1
      assert r.resolution.base_only == 1
    end

    test "the bootstrap reproduces under a seed and no completed pair gives nil metrics" do
      pairs =
        for i <- 1..7,
            do:
              pair(
                "d1.t#{i}",
                rem(i, 2) == 0,
                {true, true},
                {100_000 + i * 1000, 60_000 + i * 5000}
              )

      assert analyze(pairs).metrics == analyze(pairs).metrics

      none = analyze([pair("d1.a", true, {true, true}, {1, 1}, base: [status: "failed"])])
      assert none.metrics.wall_ms == nil
    end
  end

  describe "position and order" do
    test "alternating the starting arm cancels a second-run slowdown from the arm comparison, and the position effect shows it" do
      # the second run of every pair is 1.5x the first, whichever arm it is
      pairs = [
        pair("d1.a", true, {true, true}, {100_000, 150_000}),
        pair("d1.b", false, {true, true}, {150_000, 100_000}),
        pair("d1.c", true, {true, true}, {100_000, 150_000}),
        pair("d1.d", false, {true, true}, {150_000, 100_000})
      ]

      r = analyze(pairs)
      assert_in_delta r.metrics.wall_ms.geo, 1.0, 1.0e-9
      assert_in_delta r.position.geo, 1.5, 1.0e-9
      assert_in_delta r.by_order.base_first.geo, 1.5, 1.0e-9
      assert_in_delta r.by_order.base_second.geo, 1 / 1.5, 1.0e-9
    end
  end

  describe "adopt_rule/1 (the section 81 rule)" do
    defp walls(n, factor),
      do:
        for(
          i <- 1..n,
          do:
            pair(
              "d1.t#{i}",
              rem(i, 2) == 0,
              {true, true},
              {100_000 + i * 2_000, round((100_000 + i * 2_000) * factor)}
            )
        )

    test "adopts when resolution is level and wall drops by well over 20% with the interval below 1" do
      assert {:adopt, []} = Pairs.adopt_rule(analyze(walls(10, 0.6)))
    end

    test "keeps when the wall drop is under 20%, naming it" do
      assert {:keep, [reason]} = Pairs.adopt_rule(analyze(walls(10, 0.9)))
      assert reason =~ "wall: the paired ratio is 0.900"
    end

    test "keeps when the interval includes no change even if the point estimate is under 0.8" do
      # alternating 0.4x and 1.5x: geometric mean 0.775, a wide interval
      mixed =
        for i <- 1..8 do
          pair(
            "d1.t#{i}",
            rem(i, 2) == 0,
            {true, true},
            {100_000, if(rem(i, 2) == 0, do: 40_000, else: 150_000)}
          )
        end

      r = analyze(mixed)
      assert r.metrics.wall_ms.geo < 0.8
      assert {:keep, reasons} = Pairs.adopt_rule(r)
      assert Enum.any?(reasons, &(&1 =~ "upper bound"))
    end

    test "keeps when the capped arm resolves more than one pair fewer, or the sign test rejects" do
      lost =
        for i <- 1..10, do: pair("d1.t#{i}", rem(i, 2) == 0, {i <= 6, false}, {100_000, 60_000})

      {:keep, reasons} = Pairs.adopt_rule(analyze(lost))
      assert Enum.any?(reasons, &(&1 =~ "fewer pairs"))
      assert Enum.any?(reasons, &(&1 =~ "rejects equality"))

      # one fewer is within the rule
      one =
        for i <- 1..10,
            do: pair("d1.t#{i}", rem(i, 2) == 0, {true, i != 1}, {100_000 + i, 60_000 + i})

      assert {:adopt, []} = Pairs.adopt_rule(analyze(one))
    end
  end

  describe "adopt_rule/2 :nothink (a 35% wall drop, resolution within one pair, sign test reported)" do
    test "a 30% drop is enough for the cap rule and not for nothink; a 50% drop is enough for both" do
      thirty = analyze(walls(10, 0.7))
      assert {:adopt, []} = Pairs.adopt_rule(thirty, :cap)
      assert {:keep, [reason]} = Pairs.adopt_rule(thirty, :nothink)
      assert reason =~ "needed: <= 0.650"
      assert {:adopt, []} = Pairs.adopt_rule(analyze(walls(10, 0.5)), :nothink)
    end

    test "the sign test does not decide nothink, the one-pair allowance does" do
      # 6 pairs resolved by the base only: p = 0.03 (rejects) and difference -6
      lost =
        for i <- 1..10, do: pair("d1.t#{i}", rem(i, 2) == 0, {i <= 6, false}, {100_000, 40_000})

      {:keep, reasons} = Pairs.adopt_rule(analyze(lost), :nothink)
      assert Enum.any?(reasons, &(&1 =~ "fewer pairs"))
      refute Enum.any?(reasons, &(&1 =~ "rejects equality"))

      # base-only 2 of 10 (difference -2): p = 0.5, but more than one fewer: kept
      two =
        for i <- 1..10, do: pair("d1.t#{i}", rem(i, 2) == 0, {i <= 2, false}, {100_000, 40_000})

      assert {:keep, [_]} = Pairs.adopt_rule(analyze(two), :nothink)
    end
  end

  test "the formatted table names the arms, the flip rate, the noise-floor figures and the caveat" do
    out = Pairs.format(analyze(walls(6, 0.7)))
    assert out =~ "adjacent pairs: base=A  test=B"
    assert out =~ "flip rate"
    assert out =~ "mde(80%)"
    assert out =~ "position effect"
    assert out =~ "CAVEAT"
  end
end
