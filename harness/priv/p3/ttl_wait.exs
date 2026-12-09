# P3.5 acceptance: force the daemon's last_seen into the past and wait for
# the pool sweep to stop it (the acceptance script runs with a short
# HARNESS_DAEMON_IDLE_TTL_SECONDS so this is seconds, not minutes).
#
#   export HARNESS_WORKTREE=<worktree path>
#   mix run priv/p3/ttl_wait.exs
#
# Prints: DAEMON STOPPED

require Ash.Query
alias Harness.Mission

owner = System.get_env("HARNESS_WORKTREE") || raise "HARNESS_WORKTREE is unset"

stale = DateTime.add(DateTime.utc_now(), -60 * 60)

case Mission.DaemonRegistry
     |> Ash.Query.filter(worktree_path: owner)
     |> Ash.read!(actor: Harness.Dev.Seeds.owner()) do
  [] ->
    IO.puts("no registry row for #{owner}; assuming already stopped")

  rows ->
    for row <- rows do
      Harness.Repo.update_all(
        Mission.DaemonRegistry,
        [set: [last_seen: stale, status: "running"]],
        worktree_path: owner
      )
    end
end

wait_for_stop = fn ->
  rows =
    Mission.DaemonRegistry
    |> Ash.Query.filter(worktree_path: owner)
    |> Ash.read!(actor: Harness.Dev.Seeds.owner())

  rows != [] and Enum.all?(rows, &(&1.status in ["stopped", "failed"]))
end

# Bounded poll: every 5s, up to 60 tries (5 min covers a 120s TTL plus
# a sweep interval plus margin).
stopped? =
  Enum.reduce_while(1..60, false, fn _, _acc ->
    if wait_for_stop.() do
      {:halt, true}
    else
      Process.sleep(5_000)
      {:cont, false}
    end
  end)

if stopped? do
  IO.puts("DAEMON STOPPED")
else
  IO.puts("DAEMON STILL RUNNING after the TTL window")
  System.halt(1)
end
