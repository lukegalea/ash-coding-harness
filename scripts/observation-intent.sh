#!/usr/bin/env bash
# observation-intent.sh — the S2 evidence bar, READ-ONLY:
# over a bench corpus's journal, measure what fraction of the run's early
# observation tool calls (kit read/grep/glob in the first N steps) the
# observation compiler WOULD have predicted from the run's declared inputs
# (the ticket text, the mission's catalogue goal, the worktree file index).
#
#   scripts/observation-intent.sh ds95|ds100 [lib-dir]
#
# The replay runs on the gate host , inside the app container, against
# a scratch CLONE of the dev journal (PGDATABASE harness_s2obs_test, created
# from harness_dev with createdb -T when missing) — the live database is
# never touched. The lib dir is a compiled harness WITH the S2 modules (the
# s2-observation gate worktree by default). The declared file index comes
# from the corpus's kept gate worktree (.worktrees/gate-local_ds_<ds>), via
# the same WorkspaceOps.list_files/2 the seam uses.
#
# Corpora:
#   ds95    — coder-bench-intent (apply_edit arm)
#   ds100  — coder-bench-wall (apply_edit default, confirming fire)
set -euo pipefail
LIB="${2:-/workspace/harness}"
cd "$LIB"
[ -d "$PWD/deps/ash_induction" ] || timeout 600 mix deps.get > /tmp/obs-intent-depsget.log 2>&1

CORPUS="${1:-}"
: "${PGDATABASE:=harness_s2obs_test}"
export PGDATABASE
if [ "$(psql -U postgres -tAc "select 1 from pg_database where datname='$PGDATABASE'")" != "1" ]; then
  createdb -U postgres -T harness_dev "$PGDATABASE"
fi

case "$CORPUS" in
  ds95) ARM="coder-bench-intent"; LO=1796944002; HI=1796946088; WT=/workspace/.worktrees/gate-local_ds_ds95; NAME="(ds95) — apply_edit arm" ;;
  ds100) ARM="coder-bench-wall"; LO=1796949240; HI=1796951140; WT=/workspace/.worktrees/gate-local_ds_ds100; NAME="(ds100) — apply_edit default" ;;
  *) echo "usage: observation-intent.sh ds95|ds100 [lib-dir]" >&2; exit 2 ;;
esac

cat > /tmp/observation-intent.exs <<'EXS'

arm = Enum.at(System.argv(), 0)
lo = Enum.at(System.argv(), 1) |> String.to_integer()
hi = Enum.at(System.argv(), 2) |> String.to_integer()
wt = Enum.at(System.argv(), 3)
name = Enum.at(System.argv(), 4)

{:ok, _} = Application.ensure_all_started(:postgrex)
{:ok, _} = Application.ensure_all_started(:ecto_sql)
case Harness.Repo.start_link() do
  {:ok, _} -> :ok
  {:error, {:already_started, _}} -> :ok
end

# The mission's catalogue goal reads from the corpus's own missions dir.
Application.put_env(:harness, :catalogue_root, Path.join(wt, "harness/missions"))

{:ok, rows} =
  Ecto.Adapters.SQL.query(Harness.Repo, """
    select r.id::text, r.run_key, r.input, m.goal_item
    from runs r
    left join agent_missions m on m.id = r.mission_id
    where r.agent_key = $1
      and (string_to_array(r.run_key, '-'))[array_length(string_to_array(r.run_key, '-'), 1)]::bigint between $2 and $3
    order by r.run_key
  """, [arm, lo, hi])

IO.puts("== #{name}: #{length(rows.rows)} runs (arm #{arm}, worktree #{wt})")

# The declared file index: the same WorkspaceOps.list_files/2 the seam uses,
# over the corpus's kept worktree (its base state; a run's own fixture files
# are not in it, which makes the hit rate conservative).
index = Harness.Mission.WorkspaceOps.list_files(wt, "")

goal_for = fn
  goal_item when is_binary(goal_item) ->
    case Harness.Mission.Catalogue.item(goal_item) do
      {:ok, item} -> item[:goal]
      _ -> nil
    end

  _ -> nil
end

tool_calls_for = fn run_id ->
  {:ok, result} =
    Ecto.Adapters.SQL.query(Harness.Repo, """
      select row_number() over (order by recorded_at, id) as pos, tool, coalesce(args, '{}') as args
      from tool_calls
      where run_id::text = $1
      order by recorded_at, id
    """, [run_id])

  Enum.map(result.rows, fn [pos, tool, args] ->
    %{"seq" => pos, "tool" => tool, "args" => Jason.decode!(args)}
  end)
end

observation? = fn tool -> tool in ["read", "grep", "glob"] end

# A call is predicted when the compiler compiled a query that answers it:
# obs_v1 compiles reads only, so a read call whose path is a compiled path
# is a hit; grep/glob are counted and never hit by this vocabulary.
hits? = fn call, predicted ->
  call["tool"] == "read" and MapSet.member?(predicted, call["args"]["path"])
end

results =
  Enum.map(rows.rows, fn [run_id, run_key, input, goal_item] ->
    declared = %{ticket: input, goal: goal_for.(goal_item), files: index}
    %{compiled: compiled, uncompilable: uncompilable} = Harness.Intent.Observation.compile(declared)
    predicted = MapSet.new(Enum.map(compiled, & &1.path))
    calls = tool_calls_for.(run_id)

    stats =
      for n <- [4, 8, 12], into: %{} do
        early = Enum.filter(calls, &(&1["seq"] <= n))
        obs = Enum.filter(early, &observation?.(&1["tool"]))
        hit = Enum.count(obs, &hits?.(&1, predicted))

        {n,
         %{
           obs: length(obs),
           hit: hit,
           reads: Enum.count(obs, &(&1["tool"] == "read")),
           read_hits:
             Enum.count(obs, &(&1["tool"] == "read" and MapSet.member?(predicted, &1["args"]["path"])))
         }}
      end

    %{run_id: run_id, run_key: run_key, predicted: MapSet.to_list(predicted), uncompilable: uncompilable, calls: calls, stats: stats}
  end)

IO.puts("compiler version #{Harness.Intent.Observation.version()}: index #{length(index)} files")

Enum.each([4, 8, 12], fn n ->
  obs = Enum.sum(Enum.map(results, & &1.stats[n].obs))
  hit = Enum.sum(Enum.map(results, & &1.stats[n].hit))
  reads = Enum.sum(Enum.map(results, & &1.stats[n].reads))
  read_hits = Enum.sum(Enum.map(results, & &1.stats[n].read_hits))
  rate = if obs == 0, do: "n/a", else: :erlang.float_to_binary(hit / obs, decimals: 4)
  reads_rate = if reads == 0, do: "n/a", else: :erlang.float_to_binary(read_hits / reads, decimals: 4)

  IO.puts(
    "first #{n} steps: observation calls=#{obs} predicted=#{hit} (reads #{read_hits}/#{reads}) " <>
      "hit_rate=#{rate} (reads-only #{reads_rate})"
  )
end)

# Hand-verification aid: 10 sampled predictions against the raw journal.
predicted_runs = Enum.filter(results, &(&1.predicted != []))
sample = Enum.take_every(predicted_runs, div(max(length(predicted_runs), 1), 10) + 1) |> Enum.take(10)

IO.puts("== hand-check sample (#{length(sample)} runs) — predicted paths vs the run's actual early calls:")

Enum.each(sample, fn r ->
  IO.puts("  #{r.run_key}: compiled=#{Enum.join(r.predicted, ", ")}")
  Enum.each(r.uncompilable, fn u -> IO.puts("    uncompilable: #{u.token} (#{u.source}) — #{u.reason}") end)

  Enum.each(Enum.filter(r.calls, &observation?.(&1["tool"])), fn c ->
    arg =
      case c["tool"] do
        "read" -> c["args"]["path"]
        "grep" -> c["args"]["pattern"]
        "glob" -> c["args"]["pattern"]
        _ -> ""
      end

    hit = if hits?.(c, MapSet.new(r.predicted)), do: "HIT", else: "miss"
    IO.puts("    seq #{c["seq"]} #{c["tool"]} #{inspect(arg)} -> #{hit}")
  end)
end)
EXS
mix run --no-start /tmp/observation-intent.exs "$ARM" "$LO" "$HI" "$WT" "$NAME"
