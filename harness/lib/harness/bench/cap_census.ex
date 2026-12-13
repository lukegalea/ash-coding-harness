defmodule Harness.Bench.CapCensus do
  @moduledoc """
  The call-level readout of a reasoning-cap experiment: what the model calls of one
  bench run (or of all the runs of one arm) looked like, with and without `Harness.AI.ReasoningCap`.

  Pure (no I/O, no model call). `summarize/1` reads the `model_calls` rows of one run (maps with
  `caller`, `attempt`, `status`, `usage`, `reasoning_cap`, `cap_hit`, `reasoning_est`,
  `finish_reason`) and returns the census record `priv/bench/stall_census.exs` appends to the fire's
  `census-<rep>.jsonl`; `aggregate/1` adds records up per arm (the tag's last segment); `format/1`
  prints the arms side by side.

  Definitions, all per MODEL CALL (one `caller` string = one step's call, however many attempts it took):

    * `output_per_call`, `reasoning_per_call`: the provider's own `usage` on the rows that finished
      (a cap-aborted attempt has no usage; its tokens are estimates, counted under `est_wasted`);
    * `cap_calls`: calls whose first attempt ran under a cap; `cap_hits`: attempts cut off at the cap;
      `hit_share = cap_hits / cap_calls`;
    * `retries_after_cap`: the thinking-off attempts that followed a cap hit (one per hit);
    * `est_error`: over finished capped attempts that report `usage.reasoning_tokens`, the estimator's
      mean absolute error in tokens and its signed bias (estimate minus provider), the check on how
      far the cap's own yardstick can be trusted;
    * `est_wasted`: the reasoning tokens streamed and thrown away by cap hits (the estimate at the abort).
  """

  @doc "The census record of one run's rows."
  @spec summarize([map()]) :: map()
  def summarize(rows) do
    by_call = Enum.group_by(rows, & &1.caller)
    finished = Enum.filter(rows, &(&1.status == :completed))
    hits = Enum.filter(rows, &(&1.cap_hit == true))

    # one thinking-off attempt follows each hit (a row of the same call, later, with no cap)
    retries =
      Enum.count(hits, fn hit ->
        Enum.any?(by_call[hit.caller], &(&1.attempt > hit.attempt and &1.reasoning_cap == nil))
      end)

    capped_finished =
      Enum.filter(
        finished,
        &(&1.reasoning_cap != nil and tokens(&1, :reasoning_tokens) != nil and
            &1.reasoning_est != nil)
      )

    errors = Enum.map(capped_finished, &(&1.reasoning_est - tokens(&1, :reasoning_tokens)))

    %{
      "model_calls" => map_size(by_call),
      "attempts" => length(rows),
      "output_tokens" => sum(finished, :output_tokens),
      "reasoning_tokens" => sum(finished, :reasoning_tokens),
      "cap_calls" =>
        Enum.count(by_call, fn {_c, rs} -> Enum.any?(rs, &(&1.reasoning_cap != nil)) end),
      "cap_hits" => length(hits),
      "retries_after_cap" => retries,
      "est_wasted" => hits |> Enum.map(&(&1.reasoning_est || 0)) |> Enum.sum(),
      "est_n" => length(errors),
      "est_abs_error" => errors |> Enum.map(&abs/1) |> Enum.sum(),
      "est_bias" => Enum.sum(errors),
      "reasoning_provider_on_capped" =>
        capped_finished |> Enum.map(&tokens(&1, :reasoning_tokens)) |> Enum.sum(),
      "length_finishes" => Enum.count(rows, &(&1.finish_reason == "length"))
    }
  end

  @doc "Sums census records (as decoded from the JSONL) per arm: the tag is `<rep>.<ticket>.<arm>`."
  @spec aggregate([map()]) :: %{String.t() => map()}
  def aggregate(records) do
    records
    |> Enum.filter(&is_binary(&1["tag"]))
    |> Enum.group_by(&arm_of(&1["tag"]))
    |> Map.new(fn {arm, rs} ->
      keys =
        rs
        |> Enum.flat_map(&Map.keys/1)
        |> Enum.uniq()
        |> Enum.filter(
          &(&1 not in [
              "tag",
              "since",
              "by_status",
              "by_finish",
              "stalls_over_120s",
              "max_duration_ms"
            ])
        )

      totals = Map.new(keys, fn k -> {k, rs |> Enum.map(&number(&1[k])) |> Enum.sum()} end)
      {arm, Map.put(totals, "runs", length(rs))}
    end)
  end

  @doc "The arm in a census tag `<rep>.<ticket>.<arm>` (an arm token has no dots)."
  @spec arm_of(String.t()) :: String.t()
  def arm_of(tag), do: tag |> String.split(".") |> List.last()

  @doc "A plain-text table of `aggregate/1`."
  @spec format(%{String.t() => map()}) :: String.t()
  def format(arms) do
    lines =
      for {arm, a} <- Enum.sort(arms) do
        g = fn key -> number(a[key]) end
        calls = max(g.("model_calls"), 1)

        [
          "arm #{arm}: #{trunc(g.("runs"))} runs, #{trunc(g.("model_calls"))} model calls, #{trunc(g.("attempts"))} attempts",
          "  output tokens per call #{f(g.("output_tokens") / calls)}, reasoning tokens per call #{f(g.("reasoning_tokens") / calls)} " <>
            "(reasoning share of output #{pct(g.("reasoning_tokens"), g.("output_tokens"))})",
          "  calls under a cap #{trunc(g.("cap_calls"))}; cap hits #{trunc(g.("cap_hits"))} (#{pct(g.("cap_hits"), g.("cap_calls"))} of capped calls); " <>
            "retries after the cap #{trunc(g.("retries_after_cap"))}; ~#{trunc(g.("est_wasted"))} reasoning tokens streamed and thrown away",
          "  finishes by length #{trunc(g.("length_finishes"))}",
          estimator(a)
        ]
      end

    lines |> List.flatten() |> Enum.join("\n")
  end

  defp estimator(%{"est_n" => n} = a) when n > 0 do
    "  estimator vs the provider's reasoning_tokens on #{trunc(n)} finished capped attempts: mean abs error #{f(a["est_abs_error"] / n)} tokens, " <>
      "bias #{f(a["est_bias"] / n)} tokens per attempt (provider mean #{f(a["reasoning_provider_on_capped"] / n)})"
  end

  defp estimator(_), do: "  estimator: no finished capped attempt with a provider count"

  defp tokens(%{usage: usage}, key) when is_map(usage) do
    case Map.get(usage, key) || Map.get(usage, Atom.to_string(key)) do
      n when is_number(n) -> n
      _ -> nil
    end
  end

  defp tokens(_row, _key), do: nil

  defp sum(rows, key), do: rows |> Enum.map(&(tokens(&1, key) || 0)) |> Enum.sum()

  defp number(n) when is_number(n), do: n
  defp number(_), do: 0

  defp pct(_a, b) when b in [0, nil], do: "-"
  defp pct(a, b), do: "#{:erlang.float_to_binary(100 * a / b, decimals: 1)}%"
  defp f(x), do: :erlang.float_to_binary(x * 1.0, decimals: 1)
end
