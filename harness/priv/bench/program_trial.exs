# ONT-237: a read-only trial of `AshAgent.Program` over the harness tool
# surface. A model never runs here: the programs are fixed documents, and the
# tools they call are the harness's own observation verbs (`fs.ls`, `fs.grep`)
# dispatched through the same seam the run loop uses
# (`Harness.ToolCall.Actions.dispatch`), against a real submitted run's
# workspace.
#
# What the trial measures, per the decision in direction-v2-remainder.md:
#   1. preflight: what the verdict reports (unknown outputs, unverified refs)
#      for tools that carry no `:actions` declaration of their own;
#   2. wall time and journaled calls for the whole program vs the same calls
#      made one model turn at a time;
#   3. the journal replay: running the program again returns the recorded
#      results and acts no more.
#
# Run from the repo root:  devenv shell -- mix run priv/bench/program_trial.exs
# Needs the work database (PGPORT/PGDATABASE as usual). Writes only bench rows.

sep = String.duplicate("=", 72)

repo =
  Path.join(System.tmp_dir!(), "harness-program-trial-repo-#{System.unique_integer([:positive])}")

File.rm_rf!(repo)
File.mkdir_p!(Path.join(repo, "lib"))
File.write!(Path.join(repo, "lib/alpha.ex"), "defmodule Alpha do\n  def one, do: 1\nend\n")
File.write!(Path.join(repo, "lib/beta.ex"), "defmodule Beta do\n  def two, do: 2\nend\n")
File.write!(Path.join(repo, "NOTES.md"), "# notes\nthe word gadget appears here\n")

for args <- [
      ["init", "-q", "-b", "main"],
      ["add", "."],
      ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "base"]
    ] do
  {_, 0} = System.cmd("git", ["-C", repo | args], stderr_to_stdout: true)
end

worktrees =
  Path.join(
    System.tmp_dir!(),
    "harness-program-trial-worktrees-#{System.unique_integer([:positive])}"
  )

File.rm_rf!(worktrees)
File.mkdir_p!(worktrees)
System.put_env("HARNESS_DRIVE_WORKTREES", worktrees)
key = "program-trial-#{System.unique_integer([:positive])}"

owner = Harness.Execution.Identity.owner_actor()

{:ok, draft} =
  Ash.create(
    Harness.Execution.AgentVersion,
    %{
      key: key,
      instructions: "SYNTHETIC: do the task.",
      model_profile: "default",
      toolset: [],
      limits: %{
        max_steps: 20,
        max_tool_calls: 20,
        deadline: 600,
        token_budget: 100_000,
        max_repairs: 2
      },
      output_type: "string"
    },
    action: :create_draft,
    actor: owner
  )

{:ok, version} =
  Ash.update(draft, %{authority: %{"type" => "requester"}}, action: :apply_publish, actor: owner)

task = """
---
title: Survey the library
read_only: true
---

Which modules define a function? Answer with the file names.
"""

{:ok, %{run_id: run_id}} = Harness.Drive.submit(task, repo: repo, agent: key, key: key)
IO.puts("run #{run_id}\n#{sep}")

# The host: dispatch through the run loop's own seam, bound to this run.
defmodule ProgramTrial.Host do
  @moduledoc false
  @behaviour AshAgent.Program.Host

  @impl true
  def call_tool(tool, args, call) do
    run_id = :persistent_term.get({__MODULE__, :run_id})
    input = %{arguments: args, context: [ash_agent: %{run_id: run_id}]}

    case Harness.ToolCall.Actions.dispatch(input, [], %{}, tool) do
      {:ok, body} when is_binary(body) ->
        decoded = JSON.decode!(body)
        IO.puts("  [call] #{tool} #{inspect(args, limit: 6)} -> #{inspect(decoded, limit: 12)}")
        {:ok, decoded}

      other ->
        IO.puts(
          "  [call] #{tool} #{inspect(args, limit: 6)} -> non-json: #{inspect(other, limit: 8)}"
        )

        other
    end
  end

  @impl true
  def gate(_verdict, _context), do: :allow
end

:persistent_term.put({ProgramTrial.Host, :run_id}, run_id)

IO.puts("\n#{sep}\nPROBE: the raw dispatch results for the two observation verbs\n#{sep}")

probe_input = fn tool, args ->
  ProgramTrial.Host.call_tool(tool, args, nil)
end

glob = probe_input.("glob", %{"pattern" => "lib/*.ex"})
grep = probe_input.("grep", %{"pattern" => "def ", "path" => "lib"})
read = probe_input.("read", %{"path" => "lib/alpha.ex"})

IO.puts("\nglob keys: #{inspect(Map.keys(elem(glob, 1)), limit: 10)}")
IO.puts("grep keys: #{inspect(Map.keys(elem(grep, 1)), limit: 10)}")
IO.puts("read keys: #{inspect(Map.keys(elem(read, 1)), limit: 10)}")

IO.puts("\n#{sep}\nPHASE 2: two programs, preflight, run, replay\n#{sep}")

options = [host: ProgramTrial.Host, tools: ["glob", "grep", "read"], max_tool_calls: 50]

locate = %{
  "inputs" => %{"pattern" => %{"type" => "string"}, "dir" => %{"type" => "string"}},
  "steps" => [
    %{
      "id" => "hits",
      "kind" => "tool",
      "tool" => "grep",
      "args" => %{"pattern" => "pattern", "path" => "dir"}
    },
    %{"kind" => "return", "value" => "for f in hits.result.files return f.path"}
  ]
}

survey = %{
  "inputs" => %{"dir" => %{"type" => "string"}, "word" => %{"type" => "string"}},
  "steps" => [
    %{
      "id" => "listing",
      "kind" => "tool",
      "tool" => "glob",
      "args" => %{"pattern" => "\"lib/*.ex\""}
    },
    %{
      "id" => "bodies",
      "kind" => "map",
      "over" => "listing.result.files",
      "as" => "path",
      "max" => 20,
      "steps" => [
        %{"id" => "body", "kind" => "tool", "tool" => "read", "args" => %{"path" => "path"}}
      ]
    },
    %{
      "id" => "matching",
      "kind" => "filter",
      "over" => "bodies",
      "where" => "contains(item.result.content, word)"
    },
    %{"id" => "paths", "kind" => "return", "value" => "for b in matching return b.result.path"}
  ]
}

for {name, doc, inputs} <- [
      {"locate", locate, %{"pattern" => "def ", "dir" => "lib"}},
      # JSON literals in `inputs` are literals: no FEEL quoting here.
      {"survey", survey, %{"dir" => "lib", "word" => "defmodule"}}
    ] do
  IO.puts("\n--- #{name} ---")

  case AshAgent.Program.parse(doc) do
    {:ok, spec} ->
      verdict = AshAgent.Program.preflight(spec, options)

      IO.puts(
        "preflight ok? #{verdict.ok?}  unknown_outputs: #{inspect(verdict.unknown_outputs)}  problems: #{inspect(verdict.problems, limit: 6)}"
      )

      if verdict.ok? do
        inv = Ecto.UUID.generate()
        t0 = System.monotonic_time(:millisecond)
        run_result = AshAgent.Program.run(spec, inputs, [invocation_id: inv] ++ options)
        wall = System.monotonic_time(:millisecond) - t0
        IO.puts("run: #{inspect(run_result, limit: 20)}  wall=#{wall}ms")

        t1 = System.monotonic_time(:millisecond)
        replay = AshAgent.Program.run(spec, inputs, [invocation_id: inv] ++ options)
        wall2 = System.monotonic_time(:millisecond) - t1
        IO.puts("replay: #{inspect(replay, limit: 20)}  wall=#{wall2}ms")
      end

    {:error, problems} ->
      IO.puts("parse refused: #{inspect(problems, limit: 8)}")
  end
end

IO.puts("\n#{sep}\nTRIAL DONE")
System.delete_env("HARNESS_DRIVE_WORKTREES")
