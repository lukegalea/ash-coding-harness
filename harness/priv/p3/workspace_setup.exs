# P3.1 acceptance: create the p3-selfbuild workspace (a git worktree of
# the project) and bring its daemon up on a registry port.
#
#   mix run priv/p3/workspace_setup.exs   (from harness/, in the devenv shell)
#
# Prints:
#   WORKSPACE READY <worktree path>
#   DAEMON READY port=<port>
#
# Re-runnable: an existing ready workspace for the mission is reused.

require Ash.Query
alias Harness.Mission

# __DIR__ is <root>/harness/priv/p3; three dirname() up is the project root.
# (Path.expand("../../", __DIR__) only climbs two — it yields <root>/harness.)
project_root = Path.dirname(Path.dirname(Path.dirname(__DIR__)))

# Workspace creation derives the project root from the worktree path by
# default; when worktrees live outside the checkout (HARNESS_WORKTREES_DIR),
# tell it the real root explicitly.
System.put_env("HARNESS_PROJECT_ROOT", project_root)

mission_key = System.get_env("HARNESS_MISSION_KEY", "p3-selfbuild")
owner = Harness.Dev.Seeds.owner()

# Re-seed so the "coder" agent version carries the current toolset and
# limits: the seed rotates (retire published + publish fresh), and runs
# always start on the latest published version. Without this, a DB seeded
# under an earlier toolset keeps serving its stale tools (P3.2 parked
# 2026-11-16: the P2 3-tool version has no ash_* tools, so the model
# burned its call budget re-reading files instead of describing+editing).
Harness.Dev.Seeds.run(project_root, owner)

# Reap orphan daemons from a previously killed VM (its pool died with it,
# so its idle-TTL reaper never ran); healthy daemons of ready workspaces
# are adopted, never killed.
Harness.Daemons.Pool.sweep_orphans()

{:ok, missions} =
  Ash.read(
    Ash.Query.filter(Ash.Query.new(Mission.Mission), key: mission_key),
    actor: owner
  )

mission =
  case missions do
    [m | _] ->
      m

    [] ->
      # A2 (A/B bench): the bench driver pins the goal and base ref per
      # mission via env; defaults keep the original P3 selfbuild behaviour.
      mission_goal =
        System.get_env(
          "HARNESS_MISSION_GOAL",
          "Add a priority attribute to Harness.Note and verify it"
        )

      {:ok, m} =
        Ash.create(
          Mission.Mission,
          %{
            key: mission_key,
            spec: %{goal: mission_goal},
            plan: %{},
            state: "active"
          },
          action: :declare,
          actor: owner,
          upsert?: true,
          upsert_identity: :unique_key
        )

      m
  end

# Worktrees live on disk under <root>/worktrees (a pool of them in P3.4+
# needs the real disk, not the 8G tmpfs). Set HARNESS_WORKTREES_DIR to
# override (e.g. /tmp for a single light run).
worktrees_dir =
  System.get_env("HARNESS_WORKTREES_DIR") || Path.join(project_root, "worktrees")

File.mkdir_p!(worktrees_dir)

existing =
  Mission.Workspace
  |> Ash.Query.filter(mission_id: mission.id)
  |> Ash.Query.filter(status: "ready")
  |> Ash.read!(actor: owner)

# A ready workspace whose worktree has vanished (teardown removed the
# directory but left the record — an inherited mission key parked
# the P3 redraw on such a ghost) must not be reused: the pool would hand
# the run a dead path. Drop the record (raw SQL: the pool's touch/3 sets
# the precedent — owner policy is not a path in a priv script) and let the
# create branch below build a fresh worktree. The record is only dropped,
# never a process: a single stat flake at most skips a reuse.
existing =
  Enum.reject(existing, fn ws ->
    gone? =
      is_binary(ws.path) and
        case File.stat(ws.path) do
          {:ok, _} -> false
          {:error, _} -> true
        end

    if gone? do
      IO.puts("workspace ghost: #{ws.path} (ready record, directory gone); dropping it")

      try do
        Harness.Repo.query("UPDATE workspaces SET status = 'torn_down' WHERE id = $1", [ws.id])
      rescue
        _ -> :ok
      end

      true
    else
      false
    end
  end)

workspace =
  case existing do
    [] ->
      # Next free worktree number for this mission key.
      n =
        case File.ls(worktrees_dir) do
          {:ok, names} ->
            Enum.count(names, &String.starts_with?(&1, "#{mission_key}-")) + 1

          {:error, _} ->
            1
        end

      path = Path.join(worktrees_dir, "#{mission_key}-#{n}")

      {:ok, ws} =
        Ash.create(
          Mission.Workspace,
          %{
            path: path,
            mission_id: mission.id,
            base: System.get_env("HARNESS_MISSION_BASE", "main"),
            db_name: "harness_ws_#{mission_key}"
          },
          action: :create,
          actor: owner
        )

      ws

    [ws | _] ->
      ws
  end

IO.puts("WORKSPACE READY #{workspace.path}")

case Harness.Daemons.Pool.ensure_running(workspace.path) do
  {:ok, port} ->
    IO.puts("DAEMON READY port=#{port}")

  {:error, reason} ->
    IO.puts("DAEMON FAILED: #{inspect(reason)}")
    System.halt(1)
end
