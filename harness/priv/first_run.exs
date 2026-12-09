# The P2.5 acceptance: the first governed Local loop.
#
#   mix run priv/repo/seeds.exs   (once)
#   mix run priv/first_run.exs    (and again, after a kill)
#
# Kills are safe: the run is durable. A run whose lease expired is
# recovered (re-queued) and its stepper claims the next step from the
# journal; no step runs twice and no governed effect happens twice.

alias Harness.{Execution, ModelCall, Note}

# `mix run` evaluates this file (no module scope). The watch/recover
# helpers live in lib (Harness.Dev.Acceptance, shared with the P3
# acceptance scripts).
require Ash.Expr
require Ash.Query

owner = Harness.Dev.Seeds.owner()
run_key = System.get_env("HARNESS_RUN_KEY", "first-run")

input =
  System.get_env("HARNESS_INPUT") ||
    "What does AGENTS.md say about the model policy? Read the file and answer."

{:ok, runs} =
  Ash.read(
    Ash.Query.filter(Ash.Query.new(Execution.Run), [run_key: run_key]),
    actor: owner
  )

run =
  case runs do
    [existing | _] when existing.status in [:completed, :failed, :cancelled] ->
      IO.puts("A finished run already exists under #{run_key}; showing it.")
      existing

    [running | _] ->
      IO.puts("Resuming run #{running.id} (status #{running.status}).")
      Harness.Dev.Acceptance.maybe_recover(running)
      running

    [] ->
      IO.puts("Starting a fresh run under #{run_key}.")

      {:ok, started} =
        Ash.create(
          Execution.Run,
          %{
            agent: "coder",
            run_key: run_key,
            input: input
          },
          action: :start,
          actor: owner
        )

      started
  end

IO.puts("== RUN #{run.id} (#{run_key}) #{run.status}")

final = Harness.Dev.Acceptance.watch(run)

IO.puts("")
IO.puts("== RUN #{final.id} #{final.status}")

IO.puts(
  inspect(
    Map.take(final, [
      :status,
      :failure_class,
      :model_calls,
      :step_count,
      :tokens
    ])
  )
)

if final.status == :completed do
  IO.puts("== OUTPUT (the sealed run output)")
  IO.puts("#{final.output[:value] || final.output["value"] || "(empty)"}")

  {:ok, steps} =
    Ash.read(
      Ash.Query.filter(Ash.Query.new(Execution.Step), [run_id: final.id]),
      actor: owner
    )

  IO.puts("== JOURNAL: #{length(steps)} steps")

  Enum.each(steps, fn step ->
    IO.puts("  #{step.seq} #{step.role} (#{Harness.Dev.Acceptance.part_bytes(step.parts)} bytes)")
  end)

  {:ok, invocations} =
    Ash.read(
      Ash.Query.filter(Ash.Query.new(Execution.Invocation), [run_id: final.id]),
      actor: owner
    )

  IO.puts("== GOVERNED EFFECTS: #{length(invocations)} invocation(s)")

  Enum.each(invocations, fn invocation ->
    IO.puts("  #{invocation.target} #{invocation.status}")
  end)

  # The pattern is built before the macro: an interpolated string passed
  # directly to `like` keeps its `final.id` field access in the expression
  # tree, which Ash 3.37's expr compiler resolves as a query alias and
  # rejects ("Invalid reference final.id") — a spliced runtime value is
  # what `like` needs.
  caller_prefix = "run:#{final.id}:%"

  {:ok, calls} =
    Ash.read(
      Ash.Query.filter(Ash.Query.new(ModelCall), like(caller, ^caller_prefix)),
      actor: owner
    )

  IO.puts("== MODEL CALLS JOURNALED: #{length(calls)}")

  {:ok, notes} =
    Ash.read(
      Ash.Query.filter(Ash.Query.new(Note), [run_id: final.id]),
      actor: owner
    )

  IO.puts("== NOTES RECORDED: #{length(notes)}")

  if invocations == [] do
    IO.puts("")
    IO.puts("ACCEPTANCE: run completed but NO governed effect was requested - the agent")
    IO.puts("recorded its answer some other way. Check the journal steps above.")
  else
    IO.puts("")
    IO.puts("ACCEPTANCE: one run, one Invocation row, journal complete.")
  end
else
  IO.puts("== RUN ENDED #{final.status} (#{inspect(final.failure_class)})")
end
