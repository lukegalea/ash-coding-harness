#!/usr/bin/env bash
# catalog-census.sh — the evidence replay (READ-ONLY: no model
# call, no fire; it writes nothing but its own stdout).
#
#   scripts/catalog-census.sh [lib-dir]
#
# Over the post-apply_edit bench corpora (runs keyed by
# agent_key and run-key range):
#
#   ds95     — coder-bench-intent   (apply_edit arm)
#   ds100   — coder-bench-wall     (apply_edit default)
#   ds106       — coder-bench-clauses + the same draw's coder-bench-wall arm
#
# for every journaled `shell` call it projects (command, recorded cwd)
# through `Harness.Action.Catalog.from_command/2` — the census question:
# can the catalog DECLARE this call (verb + params)? — and reports:
#
#   * catalog coverage: the fraction of shell calls whose (verb, params)
#     the catalog can represent, per corpus and overall;
#   * composition fidelity: of the covered calls, how many the pure
#     composer re-splits to the journaled argv (OptionParser round trip);
#   * the malformed heads: shell calls the shell path refused (the
#     allow-list's post-hoc fence), split into what the catalog now
#     LEGALIZES as a typed verb (e.g. git clean, mix run -e) and what
#     stays a gap signal for the next verb;
#   * the gap signals: the uncovered heads, counted (the induction input);
#   * 10 sampled projections for hand verification.
#
# Runs where the intent replay does: inside the app container on the gate
# host, e.g.
#
#   bin/devc.sh exec bash scripts/catalog-census.sh
#
# LIB defaults to /workspace/harness (main once merges; a gate
# worktree of the aeg135-catalog branch until then).
set -euo pipefail
LIB="${1:-/workspace/harness}"
cd "$LIB"
[ -d "$PWD/deps/ash_induction" ] || timeout 600 mix deps.get > /tmp/catalog-census-depsget.log 2>&1

: "${PGDATABASE:=harness_dev}"
export PGDATABASE

cat > /tmp/catalog-census.exs <<'EXS'

{:ok, _} = Application.ensure_all_started(:postgrex)
{:ok, _} = Application.ensure_all_started(:ecto_sql)
case Harness.Repo.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

corpora = [
  {"ds95", "coder-bench-intent", ~S"""
    (r.agent_key='coder-bench-intent' and (regexp_match(r.run_key, '-(\d+)$'))[1]::bigint between 1796944002 and 1796946088)
  """},
  {"ds100", "coder-bench-wall", ~S"""
    (r.agent_key='coder-bench-wall' and (regexp_match(r.run_key, '-(\d+)$'))[1]::bigint between 1796949240 and 1796951140)
  """},
  {"ds106", "coder-bench-clauses+wall", ~S"""
    ((r.agent_key='coder-bench-clauses' and (regexp_match(r.run_key, '-(\d+)$'))[1]::bigint between 1797009413 and 1797014676)
  or (r.agent_key='coder-bench-wall' and (regexp_match(r.run_key, '-(\d+)$'))[1]::bigint between 1797010000 and 1797013000))
  """}
]

# The corpora are CLOSED run-key ranges: nothing from a later (live) draw
# is read, whatever is running while this replay executes.

defmodule CatalogCensus do
  def decode(nil), do: %{}
  def decode(text) when is_binary(text), do: Jason.decode!(text)
  def decode(%{} = m), do: m

  # Combined short flags ("-rn") and their expansion ("-r -n") are the same
  # argv to every tool involved; fidelity compares modulo the clustering.
  def normalize(argv) when is_list(argv) do
    Enum.flat_map(argv, fn
      "-" <> letters when letters != "" -> normalize(letters)
      token -> [token]
    end)
  end

  def normalize(letters) do
    if Regex.match?(~r/\A[a-z]+\z/, letters) do
      Enum.map(String.graphemes(letters), &("-" <> &1))
    else
      ["-" <> letters]
    end
  end
end

for {label, arm, where} <- corpora do
  sql =
    "select r.run_key, t.args, t.result, t.exit_code " <>
      "from runs r join tool_calls t on t.run_id = r.id " <>
      "where t.tool = 'shell' and " <> where <>
      " order by r.run_key, t.seq"

  result = Ecto.Adapters.SQL.query!(Harness.Repo, sql, [])

  rows =
    Enum.map(result.rows, fn [run_key, args, res, exit_code] ->
      args = CatalogCensus.decode(args)
      res = CatalogCensus.decode(res)
      cwd = (is_map(res) && res["result"] && res["result"]["cwd"]) || "."
      refused = is_map(res) and res["ok"] == false
      %{
        run_key: run_key,
        command: args["command"] || "",
        cwd: cwd,
        exit_code: exit_code,
        refused: refused
      }
    end)

  IO.puts("== #{label} (#{arm}): #{length(rows)} shell calls")

  projections =
    Enum.map(rows, fn row ->
      projection = Harness.Action.Catalog.from_command(row.command, row.cwd)
      Map.put(row, :projection, projection)
    end)

  covered = Enum.filter(projections, &match?({:ok, _, _}, &1.projection))
  total = length(projections)
  covered_n = length(covered)

  round_tripped =
    Enum.count(covered, fn row ->
      {:ok, verb, params} = row.projection
      {:ok, decl} = Harness.Action.Catalog.fetch(verb)

      with {:ok, clean} <- Harness.Action.Catalog.validate(decl, params),
           {:ok, composed} <- Harness.Action.Catalog.compose(decl, clean) do
        CatalogCensus.normalize(OptionParser.split(composed)) == CatalogCensus.normalize(OptionParser.split(row.command))
      else
        _ -> false
      end
    end)

  coverage = if total == 0, do: 0.0, else: covered_n / total * 100
  fidelity = if covered_n == 0, do: 0.0, else: round_tripped / covered_n * 100

  IO.puts(
    "   catalog coverage: #{covered_n}/#{total} = " <>
      :erlang.float_to_binary(coverage, decimals: 1) <>
      "%  |  composer fidelity (covered, argv round trip): #{round_tripped}/#{covered_n} = " <>
      :erlang.float_to_binary(fidelity, decimals: 1) <> "%"
  )

  obviated_n =
    Enum.count(projections, fn row ->
      not match?({:ok, _, _}, row.projection) and Harness.Action.Catalog.obviated?(row.command)
    end)

  IO.puts(
    "   obviated (a bare cd: every verb pins its own directory, nothing to declare): #{obviated_n}  |  " <>
      "coverage excluding obviated: #{covered_n}/#{total - obviated_n} = " <>
      :erlang.float_to_binary(covered_n / max(total - obviated_n, 1) * 100, decimals: 1) <> "%"
  )

  acc = Process.get(:census_acc, %{total: 0, covered: 0, obviated: 0, round: 0})

  Process.put(:census_acc, %{
    total: acc.total + total,
    covered: acc.covered + covered_n,
    obviated: acc.obviated + obviated_n,
    round: acc.round + round_tripped
  })

  new_rows =
    for row <- covered, elem(row.projection, 1) in ["mix.migrate", "fs.rm"], do: row

  Process.put(:census_new, Process.get(:census_new, []) ++ new_rows)

  verb_counts =
    covered
    |> Enum.map(fn row -> elem(row.projection, 1) end)
    |> Enum.frequencies()
    |> Enum.sort(fn {_, a}, {_, b} -> a >= b end)

  IO.puts("   covered by verb: " <> Enum.map_join(verb_counts, ", ", fn {v, n} -> "#{v} #{n}" end))

  gaps =
    projections
    |> Enum.reject(&match?({:ok, _, _}, &1.projection))
    |> Enum.frequencies_by(fn row ->
      case String.split(row.command, " ", parts: 2) do
        [head, _] -> head
        [head] -> head
        _ -> "<empty>"
      end
    end)
    |> Enum.sort(fn {_, a}, {_, b} -> a >= b end)

  IO.puts("   gap signals (uncovered heads): " <> Enum.map_join(gaps, ", ", fn {h, n} -> "#{h} #{n}" end))

  if System.get_env("CENSUS_GAPS") do
    top =
      projections
      |> Enum.reject(&match?({:ok, _, _}, &1.projection))
      |> Enum.frequencies_by(fn row -> "[cwd=#{row.cwd}] #{String.slice(row.command, 0, 110)}" end)
      |> Enum.sort(fn {_, a}, {_, b} -> a >= b end)
      |> Enum.take(25)

    for {cmd, n} <- top, do: IO.puts("     gap #{n}x #{cmd}")
  end

  refused = Enum.filter(projections, & &1.refused)
  legalized = Enum.count(refused, &match?({:ok, _, _}, &1.projection))

  IO.puts(
    "   malformed heads (shell-path refusals): #{length(refused)} — the catalog legalizes " <>
      "#{legalized} of them as typed verbs; #{length(refused) - legalized} stay gap signals"
  )

  IO.puts("")
end

acc = Process.get(:census_acc)

IO.puts(
  "== overall: coverage #{acc.covered}/#{acc.total} = " <>
    :erlang.float_to_binary(acc.covered / acc.total * 100, decimals: 1) <>
    "%  |  excluding obviated cd (#{acc.obviated}): #{acc.covered}/#{acc.total - acc.obviated} = " <>
    :erlang.float_to_binary(acc.covered / (acc.total - acc.obviated) * 100, decimals: 1) <>
    "%  |  composer fidelity #{acc.round}/#{acc.covered} = " <>
    :erlang.float_to_binary(acc.round / acc.covered * 100, decimals: 1) <> "%"
)

IO.puts("")
IO.puts("== every projection onto the gap verbs added after the first census (hand-verify)")

for row <- Process.get(:census_new, []) do
  {:ok, verb, params} = row.projection
  IO.puts("   [cwd=#{row.cwd}] #{row.command}  =>  #{verb} #{Jason.encode!(params)}")
end

IO.puts("")

# --- 10 samples for hand verification ---------------------------------------

result =
  Ecto.Adapters.SQL.query!(Harness.Repo, ~S"""
    select r.run_key, t.args, t.result from runs r join tool_calls t on t.run_id = r.id
    where t.tool = 'shell' and (
      (r.agent_key='coder-bench-intent' and (regexp_match(r.run_key, '-(\d+)$'))[1]::bigint between 1796944002 and 1796946088)
   or (r.agent_key='coder-bench-wall' and (regexp_match(r.run_key, '-(\d+)$'))[1]::bigint between 1796949240 and 1796951140)
   or (r.agent_key='coder-bench-clauses' and (regexp_match(r.run_key, '-(\d+)$'))[1]::bigint between 1797009413 and 1797014676)
   or (r.agent_key='coder-bench-wall' and (regexp_match(r.run_key, '-(\d+)$'))[1]::bigint between 1797010000 and 1797013000))
    order by r.run_key, t.seq
    limit 10 offset 40
  """, [])

IO.puts("== 10 sampled projections (hand-verify these)")

for [run_key, args, res] <- result.rows do
  args = CatalogCensus.decode(args)
  res = CatalogCensus.decode(res)
  command = args["command"] || ""
  cwd = (is_map(res) && res["result"] && res["result"]["cwd"]) || "."

  line =
    case Harness.Action.Catalog.from_command(command, cwd) do
      {:ok, verb, params} -> "COVERED  #{verb}  #{Jason.encode!(params)}"
      :error -> "GAP      (outside the catalog)"
    end

  IO.puts("   #{run_key} | cwd=#{cwd}")
  IO.puts("     shell: #{command}")
  IO.puts("     #{line}")
end

IO.puts("")
IO.puts("== teach-error design, over the census's malformed heads")
IO.puts("   A refused declaration names the verb's allowed values (the apply_edit pattern).")
IO.puts("   The malformed heads the catalog LEGALIZES above are the failure history the")
IO.puts("   declarations answer: git clean (allow-listed OUT of the shell) becomes a typed")
IO.puts("   effect verb under the mission's write scope; mix run -e becomes mix.eval with")
IO.puts("   the code as a declared argument. The heads still outside stay on the raw shell")
IO.puts("   fallback and count as the next verb's gap signal.")

EXS

mix run /tmp/catalog-census.exs
