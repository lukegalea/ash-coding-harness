# P4 tail dogfood : a real run receives injected project memory.
#
# NOT part of acceptance — the OOM lesson (P3, 2026-11-15) forbids agent
# model calls in acceptance, so this is the separate run-level check.
# Requires: pg up, the local serves up (the coder serve for the run, 8081 for the retrieval
# embeddings, the extraction serve for extraction), and no concurrent pool agents (the
# OpenAI-compatible rule).
#
#   export HARNESS_WORKTREE=<workspace worktree path>   (from p3-ws.log)
#   export HARNESS_RUN_KEY=p4-dogfood
#   mix run priv/p3/workspace_setup.exs   (same key, first)
#   mix run priv/p4/dogfood_run.exs
#
# Proves:
#   1. A memory record (seeded with real evidence — a genuine zero-exit
#      step — then promoted by the deterministic rule) is retrieved at run
#      start and the persisted run.input carries the <project-memory>
#      section: the model's first message.
#   2. The run completes, and the extraction hook ran for it (the record
#      count is reported; extraction is best-effort by design).
#
# Prints DOGFOOD-OK; halts non-zero otherwise.

require Ash.Query

alias Harness.Execution.{Run, Step}
alias Harness.Mission.{Mission, Workspace}
alias Harness.Memory.{Embedder, Extractor, Record}

owner = Harness.Dev.Seeds.owner()
run_key = System.get_env("HARNESS_RUN_KEY", "p4-dogfood")
mission_key = System.get_env("HARNESS_MISSION_KEY", run_key)

claim = "How to run the ash_agent tests: cd into the repo and run mix test"

# -- 1. Real evidence: a step whose tool result recorded a zero exit code.

# The Step resource carries a flat `parts` list, not a `tools` map: a
# step's tool results are `tool_result` parts, and their exit codes are
# parsed through the harness's own journal parser (the same one the
# promotion gate and the checkpoint digest use).
success_step =
  Ash.read(
    Step
    |> Ash.Query.new()
    |> Ash.Query.limit(500)
    |> Ash.Query.sort(seq: :desc),
    authorize?: false
  )
  |> case do
    {:ok, steps} ->
      steps
      |> Enum.group_by(& &1.run_id)
      |> Enum.map(fn {_run_id, run_steps} ->
        run_steps = Enum.sort_by(run_steps, & &1.seq)
        Enum.zip(run_steps, Extractor.steps_digest(run_steps))
      end)
      |> List.flatten()
      |> Enum.find(fn {_step, %{tools: tools}} ->
        Enum.any?(tools, &(&1.exit_code == 0))
      end)
      |> case do
        nil -> nil
        {step, _digest} -> step
      end

    {:error, reason} ->
      raise "step read failed: #{inspect(reason)}"
  end

# .exs expansion: a top-level `var = case ... end` on one line loses the
# binding (see selfbuild_run.exs); the match form is the safe one.
case success_step do
  nil ->
    IO.puts(
      "No zero-exit step found in the step journal; the seed stays proposed (the injection proof still stands)."
    )

  step ->
    IO.puts("Evidence step: #{step.id} (run #{step.run_id})")
end

# -- 2. The record: create + embed through the real write path.

case Embedder.write(
       %{
         scope: "project",
         record_type: "command",
         claim: claim,
         source_run_id: if(success_step, do: success_step.run_id, else: nil),
         source_step_id: if(success_step, do: success_step.id, else: nil)
       },
       owner
     ) do
  {:ok, record} ->
    IO.puts("Seeded memory record: #{record.id} (#{record.verification_status})")

    if success_step != nil do
      case Ash.update(record, %{evidence: success_step.id}, action: :promote, actor: owner) do
        {:ok, promoted} ->
          IO.puts("Promotion: #{promoted.verification_status} (deterministic rule)")

        {:error, changeset} ->
          IO.puts("Promotion refused: #{inspect(changeset.errors)} — the record stays proposed")
      end
    end

    # -- 3. The workspace (the run's subject; tool dispatch needs it).

    {:ok, missions} =
      Ash.read(
        Ash.Query.filter(Ash.Query.new(Mission), key: mission_key),
        actor: owner
      )

    mission = List.first(missions)

    if mission == nil do
      IO.puts("no mission #{mission_key}; run priv/p3/workspace_setup.exs first")
      exit({:shutdown, 1})
    end

    {:ok, workspaces} =
      Ash.read(
        Ash.Query.filter(Ash.Query.new(Workspace), mission_id: mission.id, status: "ready"),
        actor: owner
      )

    workspace = List.first(workspaces)

    if workspace == nil do
      IO.puts("no ready workspace under #{mission_key}; run priv/p3/workspace_setup.exs first")
      exit({:shutdown, 1})
    end

    IO.puts("Workspace: #{workspace.path}")

    # -- 4. The run, through the seam under test (memory injected).

    run_attrs = %{
      agent: "coder",
      run_key: run_key,
      # A bounded task: the injected seed already says how the tests run,
      # so the agent confirms with one run_tests call. (An early
      # discovery-style prompt burned the 250k token budget in ~13
      # whole-tree listings before completing; the proof is the injection
      # + a completed run, not the discovery path.)
      input:
        "Confirm the harness test suite runs green: use the run_tests tool in the harness directory of your worktree and report the result. Do not edit any file.",
      subject_type: "Harness.Mission.Workspace",
      subject_id: workspace.id
    }

    run =
      case Ash.read(
             Ash.Query.filter(Ash.Query.new(Run), run_key: run_key),
             actor: owner
           ) do
        {:ok, [existing | _]} ->
          IO.puts("A finished run already exists under #{run_key}; showing it.")
          existing

        {:ok, []} ->
          case Harness.Execution.Runner.start(run_attrs, actor: owner) do
            {:ok, started} ->
              started

            {:error, changeset} ->
              IO.puts("run start failed: #{inspect(changeset.errors)}")
              exit({:shutdown, 1})
          end

        {:error, reason} ->
          IO.puts("run read failed: #{inspect(reason)}")
          exit({:shutdown, 1})
      end

    IO.puts("== RUN #{run.id} (#{run_key}) #{run.status}")

    if is_binary(run.input) and run.input =~ "<project-memory" do
      IO.puts("== MEMORY INJECTED: the run's first message carries the retrieved block")
    else
      IO.puts("P4-DOGFOOD FAIL: run.input has no <project-memory> section")
      exit({:shutdown, 1})
    end

    alias Harness.Dev.Acceptance

    final = Acceptance.watch(run)

    IO.puts("")
    IO.puts("== RUN #{final.id} #{final.status}")

    {:ok, records} =
      Ash.read(
        Ash.Query.filter(Ash.Query.new(Record), source_run_id: final.id),
        authorize?: false
      )

    verified = Enum.count(records, &(&1.verification_status == :verified))
    IO.puts("== EXTRACTION WROTE #{length(records)} record(s) for the run (#{verified} verified)")

    if length(records) == 0 do
      IO.puts(
        "WARNING: no extraction records — the extraction assist is best-effort; the injection proof stands"
      )
    end

    if final.status == :completed do
      IO.puts("DOGFOOD-OK")
    else
      IO.puts("P4-DOGFOOD FAIL: the run did not complete (#{inspect(final.status)})")
      exit({:shutdown, 1})
    end

  {:error, reason} ->
    IO.puts("P4-DOGFOOD FAIL: could not seed the memory record: #{inspect(reason)}")
    exit({:shutdown, 1})
end
