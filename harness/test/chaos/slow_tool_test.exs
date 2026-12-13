Code.require_file("support/chaos.exs", __DIR__)

defmodule Harness.Chaos.SlowToolTest do
  @moduledoc """
  What `Oban.Lifeline` does to a tool call that is still running (docs/design/test-suite/chaos.md, the safety side of
  the Lifeline fix).

  Lifeline judges a job by its age alone. A live `Worker.Execute` job whose tool outlasts
  `rescue_after` is put back to `available` and runs the `:execute` action a second time. These tests
  use the real slow tool: a `test` call (`kit_test`, open-world and not idempotent, the class of
  every tool that can run for tens of minutes) whose `mix test` is a stand-in that appends a line to a
  marker file and sleeps `@tool_s` seconds, in a child BEAM on the production Oban configuration.

    * inside the window (`rescue_after` 12 times the tool): the job runs once, the marker has one line;
    * **control**, the window shorter than the tool (3 s against `@tool_s`): Lifeline does rescue the
      live job (it runs again, `attempt` 2), and the tool still starts **once**: the vendor's claim does
      not take over a row whose first worker holds its lease (and, past the lease, not at all for a tool
      that is not repeatable: `Harness.Contracts.AshAgentTest`), so the second run is a no-op and the
      first worker's result is the one recorded.

  Neither can show a rescue of a tool longer than production's window: that is impossible by
  construction (`Harness.Lint.ToolCeilingTest`: 1810 s of tool, 3600 s of window).

  Run: `mix test --only chaos test/chaos/slow_tool_test.exs` (scripts/chaos.sh).
  """
  use ExUnit.Case, async: true

  @moduletag :chaos
  @moduletag timeout: 600_000

  alias Harness.Chaos.{Check, Database, Fixture, Node, Scenario}

  @tool_s 10
  @bound_ms 120_000

  setup do
    db = Database.create!()
    on_exit(fn -> Database.drop!(db) end)

    dir = Harness.TestTmp.setup_dir("chaos-slow")
    bin = Path.join(dir, "bin")
    ws = Path.join(dir, "ws")
    marker = Path.join(dir, "marker")
    File.mkdir_p!(bin)
    File.mkdir_p!(Path.join(ws, "harness"))

    File.write!(Path.join(bin, "mix"), """
    #!/bin/sh
    echo started >> #{marker}
    sleep #{@tool_s}
    echo "1 test, 0 failures"
    """)

    File.chmod!(Path.join(bin, "mix"), 0o755)

    %{db: db, bin: bin, ws: ws, marker: marker}
  end

  # Seeds a run whose one tool call is the slow `test`, boots a child with the given Lifeline window and
  # lets it finish the run. Returns the run's terminal result and what the database holds afterwards.
  defp live(ctx, lifeline_after) do
    seeder = Scenario.start!(:seeder, ctx.db, idle: true)
    run_id = Node.call(seeder, Fixture, :start_run!, [ctx.ws, [slow_tool: true]])
    Node.stop(seeder)

    path = ctx.bin <> ":" <> System.get_env("PATH")

    child =
      Scenario.start!(:live, ctx.db,
        lifeline_after: lifeline_after,
        slow_turn: true,
        env: [{"PATH", path}]
      )

    result = Node.call(child, Fixture, :await_terminal, [run_id, @bound_ms], @bound_ms + 10_000)
    journal = Node.call(child, Fixture, :journal, [run_id])

    starts =
      case File.read(ctx.marker) do
        {:ok, text} -> text |> String.split("\n", trim: true) |> length()
        {:error, :enoent} -> 0
      end

    Check.that(
      result == {:ok, :completed} and journal.invocations == %{"succeeded" => 1} and starts >= 1,
      fn ->
        "the slow-tool run did not complete with its call succeeded and the tool started: #{inspect(result)} " <>
          "#{inspect(journal)}, #{starts} start(s) of the tool; its result: " <>
          "#{inspect(Database.query!(ctx.db, "SELECT result::text FROM invocations", []))}\n" <>
          "#{Database.describe(ctx.db)}\nchild log:\n#{Node.log_tail(child)}"
      end
    )

    [[attempt_count]] = Database.query!(ctx.db, "SELECT attempt_count FROM invocations", [])

    jobs =
      Database.query!(
        ctx.db,
        "SELECT id, state, attempt FROM oban_jobs WHERE worker LIKE '%AshOban.Worker.Execute' ORDER BY id",
        []
      )

    %{
      starts: starts,
      claims: attempt_count,
      jobs: jobs,
      describe: fn -> Database.describe(ctx.db) end
    }
  end

  test "inside the window the tool call runs once and its job is never rescued", ctx do
    %{starts: starts, claims: claims, jobs: jobs} = live(ctx, @tool_s * 12 * 1_000)

    assert starts == 1
    assert claims == 1

    assert Enum.all?(jobs, fn [_id, state, attempt] -> state == "completed" and attempt == 1 end),
           inspect(jobs)
  end

  test "control: a window shorter than the tool rescues the live job, and the tool still starts once",
       ctx do
    %{starts: starts, claims: claims, jobs: jobs, describe: describe} = live(ctx, 3_000)

    Check.that(Enum.any?(jobs, fn [_id, _state, attempt] -> attempt > 1 end), fn ->
      "Lifeline did not rescue the live job (the control has no teeth): #{inspect(jobs)}\n#{describe.()}"
    end)

    Check.that(starts == 1 and claims == 1, fn ->
      "a rescued live tool call was started again: #{starts} starts of the tool, #{claims} claims, jobs #{inspect(jobs)}\n#{describe.()}"
    end)
  end
end
