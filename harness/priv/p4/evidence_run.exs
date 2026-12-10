# P4 tail: generate genuine zero-exit evidence for the dogfood seed.
#
# The seed (created in dogfood_run) is promoted only against a real step
# whose tool result recorded a zero exit code. This script runs a short
# agent run in the p4-dogfood workspace and directs the agent to execute
# the harness test suite through run_tests — a real dispatch envelope with
# exit_status 0 lands in the step journal, which dogfood's evidence search
# (Extractor.steps_digest) then finds.
#
# Idempotent: a finished run under the key that already carries a zero-exit
# step is reused; one that does not is superseded under a bumped key.
#
#   mix run priv/p4/evidence_run.exs
#
# Requires: workspace ready + daemon (priv/p3/workspace_setup.exs first),
# the OpenAI-compatible up (Local for the run).

require Ash.Query

alias Harness.Execution.{Run, Step}
alias Harness.Memory.Extractor

owner = Harness.Dev.Seeds.owner()
run_key = System.get_env("HARNESS_EVIDENCE_RUN_KEY", "p4-dogfood-evidence-2")
mission_key = System.get_env("HARNESS_MISSION_KEY", "p4-dogfood")

{:ok, missions} =
  Ash.read(
    Ash.Query.filter(Ash.Query.new(Harness.Mission.Mission), key: mission_key),
    actor: owner
  )

mission = List.first(missions)

if mission == nil do
  IO.puts("no mission #{mission_key}; run priv/p3/workspace_setup.exs first")
  exit({:shutdown, 1})
end

{:ok, workspaces} =
  Ash.read(
    Ash.Query.filter(
      Ash.Query.new(Harness.Mission.Workspace),
      mission_id: mission.id,
      status: "ready"
    ),
    actor: owner
  )

workspace = List.first(workspaces)

if workspace == nil do
  IO.puts("no ready workspace under #{mission_key}; run priv/p3/workspace_setup.exs first")
  exit({:shutdown, 1})
end

IO.puts("Workspace: #{workspace.path}")

# Has an earlier run under the key already produced zero-exit evidence?
has_zero_exit? = fn run_id ->
  case Ash.read(
         Step
         |> Ash.Query.new()
         |> Ash.Query.filter(run_id: run_id)
         |> Ash.Query.sort(seq: :asc),
         authorize?: false
       ) do
    {:ok, steps} ->
      Enum.any?(Extractor.steps_digest(steps), fn digest ->
        Enum.any?(Map.get(digest, :tools, []), &(&1.exit_code == 0))
      end)

    _ ->
      false
  end
end

existing =
  case Ash.read(
         Ash.Query.filter(Ash.Query.new(Run), run_key: run_key),
         actor: owner
       ) do
    {:ok, [run | _]} ->
      if run.status == :completed and has_zero_exit?.(run.id), do: run, else: nil

    _ ->
      nil
  end

run =
  case existing do
    nil ->
      # A finished-but-unusable run occupies the key; bump until it is free.
      run_key =
        Stream.iterate(run_key, fn key ->
          base = String.split(key, "-") |> Enum.drop_right(1) |> Enum.join("-")

          n =
            key
            |> String.split("-")
            |> List.last()
            |> Integer.parse()
            |> case do
              {n, _} -> n
              :error -> 1
            end

          base <> "-" <> to_string(n + 1)
        end)
        |> Enum.find(fn key ->
          case Ash.read(
                 Ash.Query.filter(Ash.Query.new(Run), run_key: key),
                 actor: owner
               ) do
            {:ok, []} -> true
            _ -> false
          end
        end) || raise "no free evidence run key"

      IO.puts("Using evidence run key #{run_key}")

      attrs = %{
        agent: "coder",
        run_key: run_key,
        input:
          "Run the harness test suite with the run_tests tool (it lives in the harness directory of your worktree) and report the result. Do not edit any file.",
        subject_type: "Harness.Mission.Workspace",
        subject_id: workspace.id
      }

      case Harness.Execution.Runner.start(attrs, actor: owner) do
        {:ok, started} ->
          IO.puts("== EVIDENCE RUN #{started.id} (#{run_key}) #{started.status}")
          started

        {:error, changeset} ->
          IO.puts("evidence run start failed: #{inspect(changeset.errors)}")
          exit({:shutdown, 1})
      end

    run ->
      IO.puts("Reusing existing evidence run #{run.id} (#{run.status})")
      run
  end

alias Harness.Dev.Acceptance

final = Acceptance.watch(run)

IO.puts("")
IO.puts("== RUN #{final.id} (#{run_key}) #{final.status}")

if has_zero_exit?.(final.id) do
  IO.puts("EVIDENCE-OK: a zero-exit tool step is in the journal")
else
  IO.puts("EVIDENCE-EMPTY: no zero-exit tool step; the dogfood seed will stay proposed")
  exit({:shutdown, 1})
end
