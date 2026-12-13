defmodule Harness.Bench.CallLevel.Report do
  @moduledoc """
  Plain-text tables of `Harness.Bench.CallLevel`'s reports (the replay script prints them). Pure.

  `W[lo, hi]` is the Wilson interval (calls taken as independent), `C[lo, hi]` the cluster bootstrap
  over runs. A `*` on a comparison row marks a difference whose cluster interval excludes zero.
  """

  @doc "One arm's instruments. `corpus` is a `Corpora` map (or any map with `:id`, `:model`, `:host`)."
  @spec arm(map(), map()) :: String.t()
  def arm(corpus, r) do
    lines =
      [
        "== #{corpus.id}  (#{corpus.model}, host #{corpus.host})  runs #{r.runs} (resolved #{r.resolved_runs} of #{r.cells_known} with a cell), tool calls #{r.calls} (#{r.calls_with_step} with a known model step)"
      ] ++
        family_lines("edit", r.families.edit, "edit applied") ++
        family_lines("exec", r.families.exec, "command executed") ++
        [
          "  per run (mean)     #{per_run_line(r.per_run)}",
          "  left-shift (S1)    #{rate_line(r.left_shift)}",
          "  model attempts     #{r.time.attempts}: stalled #{rate_line(r.time.stalled_share)}; slow (>60 s) #{rate_line(r.time.slow_share)}; open stalls #{r.time.open_stalls}"
        ] ++ wall_lines(r.time) ++ token_lines(r.tokens) ++ class_lines(r.by_class)

    Enum.join(lines, "\n")
  end

  @doc "A comparison table (`CallLevel.compare/3`'s rows)."
  @spec compare(String.t(), String.t(), String.t(), [map()]) :: String.t()
  def compare(title, base_id, test_id, rows) do
    body =
      for r <- rows do
        mark = if r.excludes_zero?, do: " *", else: ""

        "  #{String.pad_trailing(r.name, 40)} #{String.pad_leading(num(r.base), 9)} #{String.pad_leading(num(r.test), 9)}  diff #{String.pad_leading(signed(r.diff), 8)}  C[#{signed(r.lo)}, #{signed(r.hi)}]#{mark}"
      end

    Enum.join(
      ["== #{title}   (base #{base_id}, test #{test_id}; diff = test - base)" | body],
      "\n"
    )
  end

  defp family_lines(name, f, success_label) do
    if f.calls == 0 do
      ["  #{name}: no calls"]
    else
      [
        "  #{String.pad_trailing(name, 5)} calls #{f.calls}",
        "    errors             #{rate_line(f.error_rate)}",
        "    refusals (contract)#{rate_line(f.refusal_rate)}",
        "    wasted (retried)   #{rate_line(f.wasted_rate)}; abandoned errors #{f.abandoned}",
        "    #{success_label}: #{f.successes}; calls per success #{ratio_line(f.calls_per_success)}; result tokens (est) per success #{ratio_line(f.tokens_per_success)}",
        "    extra calls per successful intent #{ratio_line(f.extra_per_success, 3)}; per recovered intent #{ratio_line(f.extra_per_recovered)}",
        "    effect-class executions #{f.effects}; calls per effect execution #{ratio_line(f.calls_per_effect)}; result tokens per effect execution #{ratio_line(f.tokens_per_effect)}"
      ]
    end
  end

  defp per_run_line(p) do
    group = fn k -> fmt(p[k].point, 1) end

    "calls #{fmt(p.calls.point, 1)} C[#{fmt(p.calls.cluster.lo, 1)}, #{fmt(p.calls.cluster.hi, 1)}] = edit #{group.(:edit)} + exec #{group.(:exec)} + read/grep/glob #{group.(:observe)} + test/diag #{group.(:test)} + write #{group.(:write)} + other #{group.(:other)}; " <>
      "model attempts #{group.(:attempts)}; result tokens (est) #{fmt(p.tokens.point, 0)} C[#{fmt(p.tokens.cluster.lo, 0)}, #{fmt(p.tokens.cluster.hi, 0)}]"
  end

  defp wall_lines(%{timed_runs: 0}), do: ["  wall split         n/a (no TSV cells attached)"]

  defp wall_lines(t) do
    other = t.wall_s - t.model_s - t.stall_s - t.tool_s
    pct = fn x -> if t.wall_s > 0, do: "#{Float.round(x / t.wall_s * 100, 1)}%", else: "n/a" end

    [
      "  wall split         #{t.timed_runs} timed runs, #{round(t.wall_s)} s = model wait #{round(t.model_s)} s (#{pct.(t.model_s)}) + stall wait #{round(t.stall_s)} s (#{pct.(t.stall_s)}) + tool wait #{round(t.tool_s)} s (#{pct.(t.tool_s)}) + unattributed #{round(other)} s (#{pct.(other)})"
    ]
  end

  defp token_lines(t) do
    [
      "  result tokens (est) total #{t.total}; per resolved ticket #{num(t.per_resolved)} (#{t.resolved_runs} resolved); per resolved run #{num(t.per_resolved_run)} vs unresolved #{num(t.per_unresolved_run)}"
    ]
  end

  defp class_lines(by_class) do
    rows =
      by_class
      |> Enum.reject(fn {{_family, _tool, class}, _n} -> class == "ok" end)
      |> Enum.sort_by(fn {key, n} -> {-n, key} end)
      |> Enum.take(12)
      |> Enum.map_join(", ", fn {{_family, tool, class}, n} -> "#{tool}/#{class} #{n}" end)

    ["  error classes      " <> if(rows == "", do: "none", else: rows)]
  end

  defp rate_line(%{n: 0}), do: "n/a (0 calls)"

  defp rate_line(r) do
    "#{r.k}/#{r.n} = #{pct(r.point)}  W[#{pct(r.wilson.lo)}, #{pct(r.wilson.hi)}]  C[#{pct(r.cluster.lo)}, #{pct(r.cluster.hi)}] (#{r.cluster.n} runs)"
  end

  defp ratio_line(r, decimals \\ 2)
  defp ratio_line(%{den: 0}, _decimals), do: "n/a"

  defp ratio_line(r, decimals) do
    "#{fmt(r.point, decimals)}  C[#{fmt(r.cluster.lo, decimals)}, #{fmt(r.cluster.hi, decimals)}] (#{r.sum}/#{r.den})"
  end

  defp pct(nil), do: "n/a"
  defp pct(x), do: "#{Float.round(x * 100, 1)}%"

  defp fmt(nil, _), do: "n/a"
  defp fmt(x, decimals), do: :erlang.float_to_binary(x * 1.0, decimals: decimals)

  defp num(nil), do: "n/a"

  defp num(x) when is_float(x),
    do: if(abs(x) >= 100, do: Integer.to_string(round(x)), else: fmt(x, 3))

  defp num(x), do: Integer.to_string(x)

  defp signed(nil), do: "n/a"
  defp signed(x) when is_float(x), do: if(abs(x) >= 100, do: "#{round(x)}", else: fmt(x, 3))
end
