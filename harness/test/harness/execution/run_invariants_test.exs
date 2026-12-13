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
