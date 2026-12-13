defmodule Harness.Execution.RunInvariantsTest do
  @moduledoc """
  `Harness.RunInvariants` (docs/design/run-invariants.md): the checks every full-run test now ends with must be able to
  FAIL. A real run is driven with a scripted model and the real stepper and executor, then its
  rows are damaged by hand in the way each historical defect damaged them, and each damage must
  be named. The counter-cases pin that the checks do not cry wolf on a state that is legitimately
  waiting. Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias Harness.Execution.{AgentVersion, Identity, Invocation, Run}
  alias Harness.RunInvariants
  alias Harness.Repo
  alias Harness.TestSupport.ScriptedModel

  require Ash.Query

  @owner Identity.owner_actor()

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('invocations')::text", []) do
      {:ok, %{rows: [[found]]}} when found != nil ->
        :ok

      _ ->
        raise "harness test database is not migrated (invocations missing): run `mix ecto.migrate`"
    end

    :ok
  end

  setup do
    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    on_exit(fn -> Application.put_env(:harness, Harness.AgentRuntime, runtime) end)

    root = Harness.TestTmp.dir("run-invariants")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "a.txt"), "a\n")
    File.write!(Path.join(root, "b.txt"), "b\n")
    workspace_id = Ecto.UUID.generate()

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)",
      [
        Ecto.UUID.dump!(workspace_id),
        root,
        "ready"
      ]
    )

    version = publish!("run-invariants-#{System.unique_integer([:positive])}")

    on_exit(fn ->
      cleanup(version.id, workspace_id)
      Repo.query!("DELETE FROM oban_jobs WHERE worker = $1", [scheduler_worker()])
      File.rm_rf!(root)
    end)

    glob = fn id, pattern -> {id, "glob", %{"input" => %{"pattern" => pattern}}} end

    ScriptedModel.script!([
      {:tools, [glob.("call_a", "a.txt"), glob.("call_b", "b.txt")]},
      {:text, "SYNTHETIC: done"}
    ])

    run =
      Run
      |> Ash.create!(
        %{
          agent: version.key,
          input: "SYNTHETIC: which files are there?",
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace_id
        },
        action: :start,
        actor: @owner
      )

    %{run: run}
  end

  test "a healthy run holds every invariant at each point it can rest", %{run: run} do
    assert [] == RunInvariants.violations(run)

    {:ok, _} = Stepper.step(Run, run.id, actor: @owner)
    assert [] == RunInvariants.violations(run)

    execute_all!(run)
    assert %{status: :waiting} = Ash.get!(Run, run.id, actor: @owner)
    assert [] == RunInvariants.violations(run)

    {:ok, _} = Stepper.step(Run, run.id, actor: @owner)

    assert %{status: :completed, step_count: 2, tool_call_count: 2} =
             Ash.get!(Run, run.id, actor: @owner)

    assert [] == RunInvariants.violations(run)
  end

  test "parked: every invocation final, a step to take, no job left for it (the section-82 state)",
       %{run: run} do
    mid!(run)
    assert [] == codes(run)

    # What a step job that read the run too early did to the waiting job: it ended, nothing replaced it.
    set_step_jobs!(run, "completed")
    assert :parked in codes(run)

    assert_raise ExUnit.AssertionError, ~r/parked: the run is waiting on tools/, fn ->
      RunInvariants.assert!(run)
    end

    # A cancelled or discarded job is not a wake-up either.
    set_step_jobs!(run, "discarded")
    assert :parked in codes(run)

    set_step_jobs!(run, "scheduled")
    assert [] == codes(run)
  end

  test "a run waiting on an invocation that is still open is not parked, whatever its jobs", %{
    run: run
  } do
    {:ok, _} = Stepper.step(Run, run.id, actor: @owner)
    set_step_jobs!(run, "completed")

    assert Enum.all?(invocations(run), &(&1.status == :ready))
    assert [] == codes(run)
  end

  test "lease: a running run with none, and a finished run still holding one", %{run: run} do
    done!(run)
    sql!("UPDATE runs SET lease_expires_at = now() + interval '5 minutes' WHERE id = $1", run)
    assert :lease in codes(run)

    sql!("UPDATE runs SET lease_expires_at = NULL, status = 'running' WHERE id = $1", run)
    assert :lease in codes(run)
  end

  test "lease_epoch: a model call recorded without a claim", %{run: run} do
    done!(run)
    sql!("UPDATE runs SET lease_epoch = 1 WHERE id = $1", run)
    assert :lease_epoch in codes(run)

    sql!("UPDATE runs SET lease_epoch = 0 WHERE id = $1", run)
    assert :lease_epoch in codes(run)
  end

  test "journal: a lost step row, and counters that disagree with the journal", %{run: run} do
    done!(run)
    sql!("DELETE FROM agent_steps WHERE run_id = $1 AND seq = 2", run)
    assert :step_seq in codes(run)

    sql!("UPDATE runs SET tool_call_count = 7, step_count = 3 WHERE id = $1", run)
    assert [:step_count, :tool_call_count] -- codes(run) == []
  end

  test "turn: an invocation under another key, and a tool result that is missing", %{run: run} do
    done!(run)

    sql!(
      "UPDATE invocations SET invocation_key = 'run:x:1:call_a' WHERE run_id = $1 AND tool_call_id = 'call_a'",
      run
    )

    assert :turn in codes(run)

    sql!(
      "UPDATE invocations SET invocation_key = 'run:' || run_id::text || ':' || step_seq::text || ':' || tool_call_id WHERE run_id = $1",
      run
    )

    assert [] == codes(run)

    sql!(
      "UPDATE agent_steps SET role = 'user' WHERE run_id = $1 AND role = 'tool' AND seq = 3",
      run
    )

    assert :turn in codes(run)
  end

  test "terminal_open: a completed run that still has an invocation open", %{run: run} do
    done!(run)

    sql!(
      "UPDATE invocations SET status = 'ready' WHERE run_id = $1 AND tool_call_id = 'call_b'",
      run
    )

    assert :terminal_open in codes(run)
  end

  describe "wake_gap (the engine's strict check; needs the run's model-call times)" do
    test "a turn whose next model call followed within the limit, with no sweep in between, holds",
         %{run: run} do
      mid!(run)
      t0 = shape_turn!(run, step_jobs: [{:completed, 10, 55}])
      {:ok, _} = Stepper.step(Run, run.id, actor: @owner)
      assert %{status: :completed} = Ash.get!(Run, run.id, actor: @owner)

      assert [] == gap_codes(run, [at(t0, 60)])
    end

    test "a model call that began far after the turn closed is a gap, and says how far", %{
      run: run
    } do
      done!(run)
      t0 = shape_turn!(run, step_jobs: [])

      assert [{:wake_gap, message}] =
               RunInvariants.violations(run, wake_gap: true, model_calls: [at(t0, 12_000)])

      assert message =~ ~r/next model call began 11\d{3} ms later \(limit 3000 ms\)/
      assert [] == gap_codes(run, [at(t0, 12_000)], max_ms: 20_000)
    end

    test "a next step job inserted by the :step sweep is a lost wake-up the backstop healed, however soon",
         %{run: run} do
      done!(run)
      t0 = shape_turn!(run, step_jobs: [{:completed, 900, 905}], sweep: {890, 910})

      assert [{:wake_gap, message}] =
               RunInvariants.violations(run, wake_gap: true, model_calls: [at(t0, 920)])

      assert message =~ "inserted by the :step sweep"

      # the same job outside any sweep's execution is an ordinary wake-up
      Repo.query!("DELETE FROM oban_jobs WHERE worker = $1", [scheduler_worker()])
      assert [] == gap_codes(run, [at(t0, 920)])
    end

    test "a waiting run whose only job predates the turn is not woken; one inserted after its last call started is",
         %{run: run} do
      mid!(run)
      assert %{status: :waiting} = Ash.get!(Run, run.id, actor: @owner)
      t0 = shape_turn!(run, step_jobs: [{:available, -500, nil}])

      assert [{:wake_gap, message}] =
               RunInvariants.violations(run, wake_gap: true, model_calls: [])

      assert message =~ "inserted before its last call started"

      shape_turn!(run, step_jobs: [{:available, 120, nil}], t0: t0)
      assert [] == gap_codes(run, [])
    end

    test "without the run's model-call times the check refuses to guess", %{run: run} do
      mid!(run)

      assert_raise ArgumentError, ~r/model-call times/, fn ->
        RunInvariants.violations(run, wake_gap: true)
      end
    end
  end

  defp gap_codes(run, model_calls, extra \\ []) do
    run
    |> RunInvariants.violations(wake_gap: extra == [] || extra, model_calls: model_calls)
    |> Keyword.keys()
  end

  defp at(t0, ms), do: DateTime.add(t0, ms, :millisecond)
  defp naive(at), do: DateTime.to_naive(at)

  defp scheduler_worker, do: Oban.Worker.to_string(Harness.Execution.Run.AshOban.Scheduler.Step)

  # Rewrites the run's job rows to a timeline anchored at t0 (a minute ago; milliseconds from t0): the turn's
  # execute jobs ran 0..50, and each `{state, inserted, attempted}` step job is inserted/attempted at those
  # offsets (attempted nil: never ran; completed 5 ms after it ran). `sweep: {from, to}` adds a finished
  # `:step` scheduler job over that window. Returns t0.
  defp shape_turn!(run, opts) do
    t0 = Keyword.get_lazy(opts, :t0, fn -> DateTime.add(DateTime.utc_now(), -60, :second) end)
    step = Oban.Worker.to_string(Harness.Execution.Run.AshOban.Worker.Step)
    execute = Oban.Worker.to_string(Harness.Execution.Invocation.AshOban.Worker.Execute)
    ids = Enum.map(invocations(run), & &1.id)

    Repo.query!(
      "DELETE FROM oban_jobs WHERE worker = ANY($1) AND (args->'primary_key'->>'id' = $2 OR args->'primary_key'->>'id' = ANY($3))",
      [[step, execute], run.id, ids]
    )

    Repo.query!("DELETE FROM oban_jobs WHERE worker = $1", [scheduler_worker()])

    insert_job = fn worker, id, state, inserted, attempted, completed ->
      Repo.query!(
        """
        INSERT INTO oban_jobs (state, queue, worker, args, inserted_at, scheduled_at, attempted_at, completed_at, attempt, max_attempts)
        VALUES ($1::oban_job_state, 'default', $2, $3, $4, $4, $5, $6, 1, 3)
        """,
        [
          state,
          worker,
          %{"primary_key" => %{"id" => id}},
          naive(inserted),
          attempted && naive(attempted),
          completed && naive(completed)
        ]
      )
    end

    for id <- ids, do: insert_job.(execute, id, "completed", at(t0, -5), at(t0, 0), at(t0, 50))

    for {state, inserted, attempted} <- Keyword.get(opts, :step_jobs, []) do
      state = to_string(state)
      ran = attempted && at(t0, attempted)

      insert_job.(
        step,
        run.id,
        state,
        at(t0, inserted),
        ran,
        if(state == "completed" and ran, do: at(t0, attempted + 5))
      )
    end

    with {from, to} <- opts[:sweep] do
      insert_job.(
        scheduler_worker(),
        "scheduler",
        "completed",
        at(t0, from),
        at(t0, from),
        at(t0, to)
      )
    end

    t0
  end

  defp codes(run), do: run |> RunInvariants.violations() |> Keyword.keys() |> Enum.uniq()

  defp mid!(run) do
    {:ok, _} = Stepper.step(Run, run.id, actor: @owner)
    execute_all!(run)
  end

  defp done!(run) do
    mid!(run)
    {:ok, _} = Stepper.step(Run, run.id, actor: @owner)
    assert %{status: :completed} = Ash.get!(Run, run.id, actor: @owner)
    assert [] == codes(run)
  end

  defp execute_all!(run) do
    for inv <- invocations(run) do
      assert {:ok, :succeeded} = Executor.execute(Invocation, inv.id, actor: @owner)
    end
  end

  defp invocations(run) do
    run_id = run.id

    Invocation
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(invocation_key: :asc)
    |> Ash.read!(actor: @owner)
  end

  defp set_step_jobs!(run, state) do
    # `state` is an Oban enum column: a literal, not a bound text parameter (the states are ours).
    Repo.query!(
      "UPDATE oban_jobs SET state = '#{state}', scheduled_at = now() " <>
        "WHERE worker = $2 AND args->'primary_key'->>'id' = $1",
      [run.id, Oban.Worker.to_string(Harness.Execution.Run.AshOban.Worker.Step)]
    )
  end

  defp sql!(sql, run), do: Repo.query!(sql, [Ecto.UUID.dump!(run.id)])

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: look for files.",
          model_profile: "default",
          toolset: [%{"target" => "Harness.ToolCall.kit_glob"}],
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
        actor: @owner
      )

    {:ok, published} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: @owner
      )

    published
  end

  defp cleanup(version_id, workspace_id) do
    id = Ecto.UUID.dump!(version_id)

    for {sql, param} <- [
          {"DELETE FROM oban_jobs WHERE args->'primary_key'->>'id' IN " <>
             "(SELECT id::text FROM runs WHERE agent_version_id = $1 " <>
             "UNION SELECT id::text FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1))",
           id},
          {"DELETE FROM tool_calls WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM runs WHERE agent_version_id = $1", id},
          {"DELETE FROM agent_versions WHERE id = $1", id},
          {"DELETE FROM workspaces WHERE id = $1", Ecto.UUID.dump!(workspace_id)}
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [param])
    end
  end
end
