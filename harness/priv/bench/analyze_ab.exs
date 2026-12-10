# A/B analyzer (plan A2.5 / A5): turns A/B TSVs into the verification report.
#
#   mix run priv/bench/analyze_ab.exs <tsv...>
#
# Writes <repo>/docs/verification/ab-report-<date>.md with: per-arm
# resolved/total, the ticket x arm matrix, median wall_ms and tool_calls per
# resolved ticket, the A5 decision, and an EMPTY attribution table for the
# implementer to fill (run_trace.exs / omp transcripts are the sources).
#
# Row selection: the LAST row per (rep, ticket, arm) wins — env_blocked
# re-runs append a second row for the same cell by design (A4).

defmodule AnalyzeAB do
  @header ~w(date arm model host rep ticket status resolved wall_ms steps tool_calls tokens suite check_detail)

  def main([path | _] = paths) do
    rows =
      for p <- paths,
          line <- rows_of(p),
          reduce: %{} do
        acc -> Map.put(acc, key(line), line)
      end

    rows = Map.values(rows)

    arms = rows |> Enum.map(&arm/1) |> Enum.uniq() |> Enum.sort()

    counts =
      Map.new(arms, fn arm ->
        rs = Enum.filter(rows, &(arm(&1) == arm))
        {arm, %{total: length(rs), resolved: Enum.count(rs, &(resolved(&1) == "true"))}}
      end)

    # medians over resolved rows only
    medians =
      Map.new(arms, fn arm ->
        rs = Enum.filter(rows, &(arm(&1) == arm and resolved(&1) == "true"))

        walls = rs |> Enum.map(&wall/1) |> Enum.reject(&(&1 <= 0)) |> Enum.sort()
        tools = rs |> Enum.map(&tools/1) |> Enum.sort()

        {arm,
         %{
           wall_ms: median(walls),
           tool_calls: median(tools),
           n: length(rs)
         }}
      end)

    rh = counts["harness"] || %{resolved: 0, total: 0}
    rw = counts["omp-wb"] || %{resolved: 0, total: 0}

    auth_viol =
      Enum.count(rows, fn r ->
        arm(r) == "harness" and String.contains?(check_detail(r), "authority_violation")
      end)

    decision =
      cond do
        (rh.resolved - rw.resolved >= 3 and auth_viol == 0 and
           medians["harness"]) && medians["omp-wb"] &&
            medians["harness"].wall_ms <= 2 * medians["omp-wb"].wall_ms ->
          "win"

        rw.resolved - rh.resolved >= 3 ->
          "loss"

        true ->
          "parity"
      end

    # Paired discordant-cell counts + the exact
    # sign test, reported beside the A5 heuristic (never replacing it).
    paired = %{
      "harness vs omp-wb" =>
        Harness.Bench.Stats.paired(cells(rows, "harness"), cells(rows, "omp-wb")),
      "omp-wb vs omp-plain" =>
        Harness.Bench.Stats.paired(cells(rows, "omp-wb"), cells(rows, "omp-plain"))
    }

    date = Date.utc_today() |> to_string()
    out_dir = Path.expand("../docs/verification", File.cwd!())
    File.mkdir_p!(out_dir)
    out = Path.join(out_dir, "ab-report-#{date}.md")

    File.write!(
      out,
      report(
        date,
        Path.basename(paths |> hd()),
        arms,
        counts,
        medians,
        rows,
        decision,
        paired,
        auth_viol
      )
    )

    IO.puts("REPORT #{out}")

    IO.puts(
      "DECISION #{decision} harness=#{rh.resolved}/#{rh.total} omp-wb=#{rw.resolved}/#{rw.total}"
    )

    for {name, s} <- paired do
      IO.puts("PAIRED #{name} pairs=#{s.pairs} b=#{s.b} c=#{s.c} p=#{Float.round(s.p, 4)}")
    end
  end

  def main(_), do: IO.puts("usage: mix run priv/bench/analyze_ab.exs <tsv...> [more.tsv]")

  # --- helpers -------------------------------------------------------------

  defp rows_of(path) do
    path
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.reject(&String.starts_with?(&1, "date\t"))
  end

  defp key(line), do: line |> String.split("\t") |> Enum.slice(1, 5) |> Enum.join("\t")

  defp cols(line), do: String.split(line, "\t")

  # {rep, ticket} => resolved? for one arm (rows are already last-wins).
  defp cells(rows, arm) do
    for r <- rows, arm(r) == arm, into: %{} do
      c = cols(r)
      {{Enum.at(c, 4), Enum.at(c, 5)}, resolved(r) == "true"}
    end
  end

  defp arm(line), do: Enum.at(cols(line), 1)
  defp resolved(line), do: Enum.at(cols(line), 7)
  defp wall(line), do: int(line, 8)
  defp tools(line), do: int(line, 10)
  defp check_detail(line), do: Enum.at(cols(line), 13, "")

  defp int(line, idx) do
    case Integer.parse(Enum.at(cols(line), idx, "0")) do
      {n, _} -> n
      :error -> 0
    end
  end

  defp median([]), do: 0

  defp median(list) do
    n = length(list)

    if rem(n, 2) == 1 do
      Enum.at(list, div(n, 2))
    else
      div(Enum.at(list, div(n, 2) - 1) + Enum.at(list, div(n, 2)), 2)
    end
  end

  # --- report --------------------------------------------------------------

  defp report(date, src, arms, counts, medians, rows, decision, paired, auth_viol) do
    paired_rows =
      Enum.map_join(paired, "\n", fn {name, s} ->
        "| #{name} | #{s.pairs} | #{s.both} | #{s.neither} | #{s.b} | #{s.c} | #{Float.round(s.p, 4)} |"
      end)

    tickets =
      rows |> Enum.map(&Enum.at(cols(&1), 5)) |> Enum.uniq() |> Enum.sort()

    matrix =
      Enum.map_join(tickets, "\n", fn t ->
        cells =
          Enum.map_join(arms, " | ", fn a ->
            r =
              rows
              |> Enum.filter(&(arm(&1) == a and Enum.at(cols(&1), 5) == t))
              |> Enum.map(&resolved(&1))
              |> Enum.join("/")

            String.pad_trailing(if(r == "", do: "-", else: r), 8)
          end)

        "| #{String.pad_trailing(t, 24)} | #{cells} |"
      end)

    arm_rows =
      Enum.map_join(arms, "\n", fn a ->
        c = counts[a] || %{total: 0, resolved: 0}
        m = medians[a] || %{wall_ms: 0, tool_calls: 0, n: 0}

        "| #{a} | #{c.resolved}/#{c.total} | #{m.n} | #{m.wall_ms} | #{m.tool_calls} |"
      end)

    attribution_header = """
    | ticket | arm | class | evidence (one sentence) |
    |---|---|---|---|
    """

    """
    # A/B verification report — #{date}

    Source TSV: `#{src}` (last row per rep/ticket/arm wins; env_blocked re-runs
    append rows by design). Decision rule per plan A5 (pre-registered heuristic,
    not a significance test).

    ## Decision: **#{decision}**

    ## Per-arm counts

    | arm | resolved/total | resolved rows in medians | median wall_ms | median tool_calls |
    |---|---|---|---|---|
    #{arm_rows}

    ## Ticket x arm (resolved per rep, e.g. `true/false`)

    | ticket | #{Enum.join(arms, " | ")} |
    |---|#{Enum.map_join(arms, "|", fn _ -> "---" end)}|
    #{matrix}

    ## Paired comparison (exact sign test over discordant cells)

    A cell is one (rep, ticket). `b` = cells only the first arm resolved, `c` =
    cells only the second resolved. p is two-sided; with ~30 cells only large
    differences reach p < 0.05, so read the A5 decision with this beside it.

    | comparison | pairs | both | neither | b | c | p |
    |---|---|---|---|---|---|---|
    #{paired_rows}

    ## Authority

    authority_violation rows in `harness` arm: **#{auth_viol}** (win requires 0).

    ## Attribution (fill from run_trace.exs + omp transcripts)

    Every unresolved row gets exactly one class — `wrong_answer | edit_rejected |
    compile_fail | test_fail | check_fail | timeout | gave_up | harness_plumbing |
    env` — plus one sentence of evidence. Unreadable transcript = `env`.

    #{attribution_header}

    ## Measurement limits (recorded, per plan)

    - Steps/Invocations carry no execution-window timestamps, so per-model-call
      and per-tool durations cannot be replayed; B0's overhead attribution uses
      run counters (wall_ms/step_count/model_calls/tool_call_count) and per-target
      invocation counts.
    - Token/thinking settings are each tool's defaults (harness max_tokens 32_768;
      profile maxTokens 16384, reasoning on), recorded here, not equalized.
    - serena is absent from the bench container (no uvx): the omp arms run without
      it; omp's native lsp (Expert) is present for both omp arms and unused by the
      harness arm.
    """
  end
end

# No System.no_halt/1: `mix run` must exit once the report is written (it
# never did — a no_halt(true) here kept the VM alive forever).
AnalyzeAB.main(System.argv())
