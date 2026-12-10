# P3.2 acceptance: a Run in the p3-selfbuild workspace that describes and
# then edits the harness's own Note resource (the self-build proof).
#
#   export HARNESS_WORKTREE=<workspace worktree path>  (from p3-ws.log)
#   export HARNESS_RUN_KEY=p3-selfbuild
#   mix run priv/p3/selfbuild_run.exs
#
# Proves: the agent answers via ash_describe (daemon), then ash_edit writes
# the attribute through the digest handshake; the journal shows both.

require Ash.Query
alias Harness.{Execution, Mission, ToolCall}

owner = Harness.Dev.Seeds.owner()
run_key = System.get_env("HARNESS_RUN_KEY", "p3-selfbuild")

input =
  System.get_env("HARNESS_INPUT") ||
    "Add a `priority` attribute to the Harness.Note resource: an integer, " <>
      "default 0, with a docstring 'Scheduling priority; lower runs first.' " <>
      "First describe the resource (ash_describe), then make the edit (ash_edit), " <>
      "then confirm the edit applied cleanly. Report the digest handshake result."

{:ok, runs} =
  Ash.read(
    Ash.Query.filter(Ash.Query.new(Execution.Run), run_key: run_key),
    actor: owner
  )

# The dispatch resolves the worktree through the run's subject
# (run -> Harness.Mission.Workspace -> path). The acceptance script ran
# workspace_setup.exs under the same key first; without a ready workspace
# every tool call would degrade to workspace_unavailable, so fail loudly.
mission_key = System.get_env("HARNESS_MISSION_KEY", run_key)

# NOTE: a top-level `var = case ... end` loses the binding under Elixir's
# script-form (.exs) case expansion — reproduced: a call condition
# (`Ash.read`), a parenthesised case, and a case wrapped in an fn all
# leave the LHS unbound, so the next reference compiles as a call.
# Plain top-level matches and call assignments are safe, so the
# resolution is written as matches.
{:ok, missions} =
  Ash.read(Ash.Query.filter(Ash.Query.new(Mission.Mission), key: mission_key), actor: owner)

mission =
  List.first(missions) ||
    raise "no mission #{mission_key}; run priv/p3/workspace_setup.exs first"

{:ok, workspaces} =
  Ash.read(
    Ash.Query.filter(Ash.Query.new(Mission.Workspace), mission_id: mission.id, status: "ready"),
    actor: owner
  )

workspace = List.first(workspaces)

# `is nil` does not work on script-level bindings under Elixir's .exs
# expansion (the is/2 macro re-expands the variable and loses the
# top-level assignment); == nil is the safe form.
if workspace == nil do
  IO.puts(
    "No ready workspace under mission #{mission_key}; run priv/p3/workspace_setup.exs first."
  )

  System.halt(1)
end

# A ready workspace whose worktree has vanished (a ghost) would park every
# tool call on the daemon boot timeout — one incident burned 15 minutes of connection-refused per
# call parked the P3 acceptance run. Fail loudly instead: a false "gone"
# at most costs a redraw, while a 15-minute park costs the run.
case File.stat(workspace.path) do
  {:error, _} ->
    IO.puts(
      "workspace #{workspace.path} is a ghost (directory gone); run priv/p3/workspace_setup.exs or start a fresh mission key"
    )

    System.halt(1)

  {:ok, _} ->
    IO.puts("Workspace: #{workspace.path}")
end

run =
  case runs do
    [existing | _] when existing.status in [:completed, :failed, :cancelled] ->
      IO.puts("A finished run already exists under #{run_key}; showing it.")
      existing

    [running | _] ->
      IO.puts("Resuming run #{running.id} (status #{running.status}).")
      running

    [] ->
      IO.puts("Starting a fresh run under #{run_key}.")

      {:ok, started} =
        Ash.create(
          Execution.Run,
          %{
            # The acceptance script selects the version.
            agent: System.get_env("HARNESS_AGENT", "coder"),
            run_key: run_key,
            input: input,
            subject_type: "Harness.Mission.Workspace",
            subject_id: workspace.id
          },
          action: :start,
          actor: owner
        )

      started
  end

IO.puts("== RUN #{run.id} (#{run_key}) #{run.status}")

alias Harness.Dev.Acceptance

final = Harness.Dev.Acceptance.watch(run)

IO.puts("")
IO.puts("== RUN #{final.id} #{final.status}")

IO.puts(inspect(Map.take(final, [:status, :failure_class, :step_count, :tokens])))

if final.status == :completed do
  IO.puts("== OUTPUT (the sealed run output)")
  IO.puts("#{final.output[:value] || final.output["value"] || "(empty)"}")

  {:ok, steps} =
    Ash.read(
      Ash.Query.filter(Ash.Query.new(Execution.Step), run_id: final.id),
      actor: owner
    )

  IO.puts("== JOURNAL: #{length(steps)} steps")

  Enum.each(steps, fn step ->
    IO.puts("  #{step.seq} #{step.role} (#{Harness.Dev.Acceptance.part_bytes(step.parts)} bytes)")
  end)

  {:ok, calls} =
    Ash.read(
      Ash.Query.filter(Ash.Query.new(ToolCall), run_id: final.id),
      actor: owner
    )

  IO.puts("== TOOL CALLS: #{length(calls)}")

  Enum.each(calls, fn call ->
    IO.puts("  #{call.tool} (exit #{inspect(call.exit_code)})")
  end)

  tools = Enum.map(calls, & &1.tool)

  if Enum.any?(tools, &(&1 == "ash_describe")) do
    IO.puts("P3.2: describe answered")
  else
    IO.puts("P3.2: WARNING: no ash_describe call in the tool journal")
  end

  if Enum.any?(tools, &(&1 == "ash_edit")) do
    IO.puts("P3.2: edit journaled")
  else
    IO.puts("P3.2: WARNING: no ash_edit call in the tool journal")
  end
else
  IO.puts("== RUN ENDED #{final.status} (#{inspect(final.failure_class)})")
end
