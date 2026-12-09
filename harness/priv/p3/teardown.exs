# P3.6 acceptance: tear the p3-selfbuild workspace down — stop the daemon,
# remove the worktree, drop its database, mark the registry stopped.
#
#   export HARNESS_WORKTREE=<worktree path>   (optional; fallback: by mission)
#   mix run priv/p3/teardown.exs
#
# Prints: TORN DOWN

require Ash.Query
alias Harness.Mission

owner = Harness.Dev.Seeds.owner()
mission_key = System.get_env("HARNESS_MISSION_KEY", "p3-selfbuild")

# This VM's pool has no memory of daemons spawned by a VM that died
# mid-run (a killed acceptance); kill the orphans before we stop ours.
Harness.Daemons.Pool.sweep_orphans()

workspaces =
  case System.get_env("HARNESS_WORKTREE") do
    nil ->
      {:ok, missions} =
        Ash.read(
          Ash.Query.filter(Ash.Query.new(Mission.Mission), [key: mission_key]),
          actor: owner
        )

      case missions do
        [] ->
          []

        [m | _] ->
          Mission.Workspace
          |> Ash.Query.filter(mission_id: m.id)
          |> Ash.read!(actor: owner)
      end

    path ->
      Mission.Workspace
      |> Ash.Query.filter(path: path)
      |> Ash.read!(actor: owner)
  end

for ws <- workspaces, ws.status != "torn_down" do
  IO.puts("Tearing down #{ws.path}")

  Harness.Daemons.Pool.stop_for(ws.path)

  case Ash.update(ws, %{}, action: :tear_down, actor: owner) do
    {:ok, _ws} ->
      IO.puts("TORN DOWN")

    {:error, reason} ->
      IO.puts("TEARDOWN FAILED: #{inspect(reason)}")
      System.halt(1)
  end
end

IO.puts("TORN DOWN")
