#!/usr/bin/env bash
# intent-ratio.sh — the left-shift standing query over a bench corpus's
# journal, READ-ONLY: runs + tool_calls → intent records →
# Harness.Intent.Ratio.
#
#   scripts/intent-ratio.sh ds81|ds95|ds100|ds115|ds121|localc|locals
#
# Runs where the bench journals do (PGDATABASE, default harness_dev on the
# gate host's postgres container); the script runs inside the app
# container, e.g. via bin/devc.sh exec or docker exec:
#
#   bin/devc.sh exec bash scripts/intent-ratio.sh ds100
#
# Corpora:
#   ds81   — coder-bench-nudge (EditPolicy ON, four-tool zoo)
#   ds95    — coder-bench-intent (apply_edit arm)
#   ds100  — coder-bench-wall (apply_edit default, confirming fire)
#   ds115/ds121   — coder-bench-catalog (the catalog arm, DeepSeek)
#   localc/locals   the local-model draw (local 27B) — coder-bench-wall; the two arms share
#                 the agent key, so the epoch window tells them apart: localc = `harness`
#                 (catalog ON), locals = `harness-shell` (catalog OFF)
set -euo pipefail
# lib dir holding the compiled harness with the intent modules (the main
# checkout once S1 merges; the gate worktree until then):
LIB="${2:-/workspace/harness}"
cd "$LIB"
[ -d "$PWD/deps/ash_induction" ] || timeout 600 mix deps.get > /tmp/intent-ratio-depsget.log 2>&1

CORPUS="${1:-}"
: "${PGDATABASE:=harness_dev}"
export PGDATABASE

case "$CORPUS" in
  ds81) ARM="coder-bench-nudge"; LO=1796926833; HI=1796928538; NAME="(ds81) — nudge arm" ;;
  ds95) ARM="coder-bench-intent"; LO=1796944002; HI=1796946088; NAME="(ds95) — apply_edit arm" ;;
  ds100) ARM="coder-bench-wall"; LO=1796949240; HI=1796951140; NAME="(ds100) — apply_edit default" ;;
  ds115) ARM="coder-bench-catalog"; LO=1797026042; HI=1797027314; NAME="(ds115) — catalog arm" ;;
  ds121) ARM="coder-bench-catalog"; LO=1797046084; HI=1797047767; NAME="confirm (ds121) — catalog arm" ;;
  localc) ARM="coder-bench-wall"; LO=1797049587; HI=1797067167; NAME="(local) — harness arm, catalog ON" ;;
  locals) ARM="coder-bench-wall"; LO=1797068210; HI=1797086973; NAME="(local) — harness-shell arm, catalog OFF" ;;
  *) echo "usage: intent-ratio.sh ds81|ds95|ds100|ds115|ds121|localc|locals [lib-dir]" >&2; exit 2 ;;
esac

cat > /tmp/intent-ratio.exs <<'EXS'

arm = Enum.at(System.argv(), 0)
lo = Enum.at(System.argv(), 1) |> String.to_integer()
hi = Enum.at(System.argv(), 2) |> String.to_integer()
name = Enum.at(System.argv(), 3)

{:ok, _} = Application.ensure_all_started(:postgrex)
{:ok, _} = Application.ensure_all_started(:ecto_sql)
case Harness.Repo.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

runs =
  Ecto.Adapters.SQL.query!(Harness.Repo, """
    select id::text, run_key, status
    from runs
    where agent_key = $1
      and (string_to_array(run_key, '-'))[array_length(string_to_array(run_key, '-'), 1)]::bigint between $2 and $3
    order by run_key
  """, [arm, lo, hi])

run_rows = runs.rows
run_ids = Enum.map(run_rows, &hd(&1))
count = length(run_ids)
IO.puts("== #{name}: #{count} runs (#{arm}, run keys #{lo}..#{hi})")

rows =
  if count == 0 do
    []
  else
    result =
      Ecto.Adapters.SQL.query!(Harness.Repo, """
        select t.run_id::text, t.tool, coalesce(t.args, '{}'), coalesce(t.result, '{}'), t.exit_code
        from tool_calls t
        where t.run_id::text = any($1::text[])
        order by t.recorded_at, t.id
      """, [run_ids])

    Enum.map(result.rows, fn [run_id, tool, args, res, exit_code] ->
      %{"run_id" => run_id, "tool" => tool, "args" => args, "result" => res, "exit_code" => exit_code}
    end)
  end

records = rows |> Enum.flat_map(&List.wrap(Harness.Intent.Record.from_tool_call(&1)))
total = length(rows)
result = Harness.Intent.Ratio.query(records, total)

IO.puts("tool calls (denominator): #{total}")

IO.puts(
  "overall: deterministic=#{result.overall.deterministic} total=#{result.overall.total} " <>
    "ratio=#{:erlang.float_to_binary(result.overall.ratio, decimals: 4)}"
)

Enum.each(Enum.sort(result.decision_points), fn {point, s} ->
  ratio = if s.ratio, do: :erlang.float_to_binary(s.ratio, decimals: 4), else: "n/a"
  IO.puts("  #{point}: deterministic=#{s.deterministic} total=#{s.total} ratio=#{ratio}")
end)

# Hand-verification aid for ds100: sample 10 apply_edit rows against the
# raw journal (run_key, mechanism as journaled, ok flag).
apply_edit = Enum.filter(rows, &(&1["tool"] == "apply_edit"))
IO.puts("apply_edit calls: #{length(apply_edit)}")

sample = Enum.take_every(apply_edit, div(max(length(apply_edit), 1), 10) + 1) |> Enum.take(10)

Enum.each(sample, fn r ->
  res = Jason.decode!(r["result"])
  ok = res["ok"]
  mech = ok && get_in(res, ["result", "mechanism"])
  err = res["error"]
  point =
    cond do
      ok -> "apply_edit.route"
      is_binary(err) and String.starts_with?(err, "apply_edit_route:") -> "discretion.fallback"
      true -> "apply_edit.route (failed after the route)"
    end
  IO.puts("  hand-check #{r["run_id"]} ok=#{ok} mechanism=#{inspect(mech)} → #{point}")
end)
# end of elixir
EXS
mix run --no-start /tmp/intent-ratio.exs "$ARM" "$LO" "$HI" "$NAME"
