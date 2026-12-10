# What the mission arm's done-check records for a ticket on a worktree, without a run:
#
#   HARNESS_CATALOGUE_ROOT=<pristine>/harness/missions mix run priv/bench/mission_checks.exs <worktree> <ticket id>
#
# Runs the item's checks (`Harness.Mission.Catalogue.item/1`, then `Harness.Mission.Checks.run/2`),
# as the done-condition does, and prints one line per check:
#   MISSION <id> <check> exit=<n> [tests=<n> failures=<n>]
# then, from the same checks, the worktree's changes and tree, one line per criterion of the item,
# as `AshAcceptance.AgentRun.Criterion.verdict/2` decides it (what the done-condition decides):
#   MISSION <id> criterion <AC-...> verdict=<met|not_met|insufficient|...> [first reason]
#   MISSION <id> changes <n> files [<paths>]
# scripts/bench-checks-proof.sh sets it beside the evaluator's verdict for the same worktree, to show
# the mission arm and the evaluator score a ticket by the same checks.
[worktree, id] = System.argv()

case System.get_env("HARNESS_CATALOGUE_ROOT") do
  nil -> :ok
  root -> Application.put_env(:harness, :catalogue_root, root)
end

{:ok, item} = Harness.Mission.Catalogue.item("m1-ash-bench/#{id}")

for r <- Harness.Mission.Checks.run(worktree, item.checks) do
  counts =
    case r["counts"] do
      %{"tests" => t, "failures" => f} -> " tests=#{t} failures=#{f}"
      _ -> ""
    end

  IO.puts("MISSION #{id} #{r["id"]} exit=#{r["exit"]}#{counts}")
end

# The criteria's verdicts over a run built from the same evidence the done-condition collects.
# The baseline is the worktree's HEAD (the bench commits the hidden baseline as the only commit).
{head, 0} = System.cmd("git", ["-C", worktree, "rev-parse", "HEAD"])
base = String.trim(head)
checks = Harness.Mission.Checks.run(worktree, item.checks)
changes = Harness.Mission.Checks.changes(worktree, base)

run =
  AshAcceptance.AgentRun.new!(%{
    "id" => "proof",
    "agent" => "proof",
    "status" => "completed",
    "checks" => checks,
    "changes" => changes || [],
    "tree" => Harness.Mission.Checks.tree(worktree)
  })

for c <- item.criteria do
  v = AshAcceptance.AgentRun.Criterion.verdict(c, [run])
  reason = v["reasons"] |> List.wrap() |> List.first() |> to_string() |> String.slice(0, 120)

  IO.puts(
    "MISSION #{id} criterion #{String.replace(c["id"], ~r{^.*/}, "")} verdict=#{v["verdict"]} #{reason}"
  )
end

paths = for %{"path" => p} <- changes || [], do: p
IO.puts("MISSION #{id} changes #{length(paths)} files #{paths |> Enum.take(6) |> Enum.join(",")}")
