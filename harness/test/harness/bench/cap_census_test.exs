defmodule Harness.Bench.CapCensusTest do
  use ExUnit.Case, async: true

  alias Harness.Bench.CapCensus

  defp row(caller, attempt, opts \\ []) do
    %{
      caller: caller,
      attempt: attempt,
      status: Keyword.get(opts, :status, :completed),
      usage: Keyword.get(opts, :usage),
      reasoning_cap: Keyword.get(opts, :cap),
      cap_hit: Keyword.get(opts, :hit, false),
      reasoning_est: Keyword.get(opts, :est),
      finish_reason: Keyword.get(opts, :finish, "stop")
    }
  end

  defp usage(out, reasoning),
    do: %{input_tokens: 1000, output_tokens: out, reasoning_tokens: reasoning}

  test "an uncapped run: per-call tokens from the provider's usage, no cap figures" do
    s =
      CapCensus.summarize([
        row("c1", 1, usage: usage(500, 400)),
        row("c2", 1, usage: usage(100, 50))
      ])

    assert %{
             "model_calls" => 2,
             "attempts" => 2,
             "output_tokens" => 600,
             "reasoning_tokens" => 450
           } = s

    assert %{
             "cap_calls" => 0,
             "cap_hits" => 0,
             "retries_after_cap" => 0,
             "est_n" => 0,
             "est_wasted" => 0
           } = s
  end

  test "a hit is one failed capped attempt followed by one thinking-off retry; its estimate is counted as wasted, not as usage" do
    rows = [
      # call 1: reached the cap at ~1200 estimated tokens, then answered with thinking off
      row("c1", 1, status: :failed, cap: 1200, hit: true, est: 1200),
      row("c1", 2, usage: usage(150, 0)),
      # call 2: finished under the cap; the estimate was 900, the provider says 1000
      row("c2", 1, cap: 1200, est: 900, usage: usage(1300, 1000)),
      # call 3: finished under the cap; estimate 100, provider 120
      row("c3", 1, cap: 1200, est: 100, usage: usage(200, 120))
    ]

    s = CapCensus.summarize(rows)
    assert s["model_calls"] == 3
    assert s["attempts"] == 4
    assert s["cap_calls"] == 3
    assert s["cap_hits"] == 1
    assert s["retries_after_cap"] == 1
    assert s["est_wasted"] == 1200
    # the cut-off attempt reports no usage: only the three finished attempts count tokens
    assert s["output_tokens"] == 150 + 1300 + 200
    assert s["reasoning_tokens"] == 0 + 1000 + 120
    # estimator error over the two finished capped attempts with a provider count: -100 and -20
    assert s["est_n"] == 2
    assert s["est_abs_error"] == 120
    assert s["est_bias"] == -120
    assert s["reasoning_provider_on_capped"] == 1120
  end

  test "a stall retry of a capped attempt is not a retry after the cap" do
    rows = [
      row("c1", 1, status: :failed, cap: 1200),
      row("c1", 2, cap: 1200, est: 10, usage: usage(40, 10))
    ]

    assert %{"cap_hits" => 0, "retries_after_cap" => 0, "attempts" => 2} =
             CapCensus.summarize(rows)
  end

  test "records add up per arm, taken from the tag's last segment, and the table reads per call" do
    a = %{
      "tag" => "draw1.h5-oban-test-race.harness",
      "model_calls" => 10,
      "attempts" => 10,
      "output_tokens" => 5000,
      "reasoning_tokens" => 4000,
      "cap_calls" => 0,
      "cap_hits" => 0,
      "retries_after_cap" => 0,
      "est_wasted" => 0,
      "est_n" => 0,
      "length_finishes" => 0
    }

    b1 = %{
      "tag" => "draw1.h5-oban-test-race.harness~cap",
      "model_calls" => 10,
      "attempts" => 12,
      "output_tokens" => 2000,
      "reasoning_tokens" => 1000,
      "cap_calls" => 10,
      "cap_hits" => 2,
      "retries_after_cap" => 2,
      "est_wasted" => 2400,
      "est_n" => 8,
      "est_abs_error" => 80,
      "est_bias" => -40,
      "reasoning_provider_on_capped" => 800,
      "length_finishes" => 0
    }

    b2 = %{
      b1
      | "tag" => "draw1.h3-suite-classifier.harness~cap",
        "model_calls" => 10,
        "cap_hits" => 3,
        "retries_after_cap" => 3
    }

    arms = CapCensus.aggregate([a, b1, b2])
    assert Map.keys(arms) |> Enum.sort() == ["harness", "harness~cap"]

    assert %{"runs" => 2, "model_calls" => 20, "cap_hits" => 5, "cap_calls" => 20} =
             arms["harness~cap"]

    out = CapCensus.format(arms)
    assert out =~ "arm harness: 1 runs, 10 model calls"
    assert out =~ "output tokens per call 500.0, reasoning tokens per call 400.0"
    assert out =~ "cap hits 5 (25.0% of capped calls)"
    assert out =~ "retries after the cap 5"
    assert out =~ "mean abs error 10.0 tokens"
  end
end
