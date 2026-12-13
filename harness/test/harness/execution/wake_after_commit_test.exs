defmodule Harness.Execution.WakeAfterCommitTest.ScriptedModel do
  @moduledoc """
  Stands in for the guarded transport as a step's `req_llm:` module, answering with scripted tool
  calls or text. Synthetic only; nothing reaches a network.
  """
  use Agent

  def script!(replies) do
    case Process.whereis(__MODULE__) do
      nil -> {:ok, _} = Agent.start(fn -> replies end, name: __MODULE__)
      _pid -> Agent.update(__MODULE__, fn _ -> replies end)
    end

    :ok
  end

  def stream_text(model, messages, _opts) do
    reply =
      Agent.get_and_update(__MODULE__, fn
        [reply | rest] -> {reply, rest}
        [] -> {{:text, "SYNTHETIC: the script ran out"}, []}
      end)

    {chunks, finish} =
      case reply do
        {:tools, calls} ->
          chunks =
            calls
            |> Enum.with_index()
            |> Enum.map(fn {{id, name, arguments}, i} ->
              ReqLLM.StreamChunk.tool_call(name, arguments, %{id: id, index: i})
            end)

          {chunks, :tool_calls}

        {:text, text} ->
          {[ReqLLM.StreamChunk.text(text)], :stop}
      end

    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 40, output_tokens: 8}, finish_reason: finish}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks,
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new(messages)
     }}
  end
end

defmodule Harness.Execution.WakeAfterCommitTest do
  @moduledoc """
  The lost wake-up behind a bench draw's parked runs: a model turn with
  several tool calls whose invocations finish within milliseconds of each other. The vendor's
  `Wake` enqueues the run's `:step` job inside each invocation's transaction, and Oban answers
  "unique conflict" to every enqueue after the first (a job already waiting for the run, or, with
  Oban's advisory lock on, an insert in flight in a sibling's transaction) without inserting
  anything. The job that stands in for them can start, read the run, and find a sibling's
  invocation still open because that transaction has not committed yet: it ends `:skipped`, and
  the last invocation to finish has no job left to wake the run. The run waits, every
  invocation final, for the minutely `:step` sweep.

  This is that interleaving, made deterministic with real commits: the second invocation's
  transaction is held open (a telemetry handler blocks its process right after its enqueue)
  while the run's waiting `:step` job runs. The real stepper, executor and Oban unique inserts
  are in the path; the model's replies are scripted and nothing reaches a network.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false
  use Oban.Testing, repo: Harness.Repo

  import Ecto.Query, only: [from: 2]

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias Harness.Execution.WakeAfterCommitTest.ScriptedModel
  alias Harness.Execution.{AgentVersion, Identity, Invocation, Run}
  alias Harness.Repo

  @owner Identity.owner_actor()
  @step_worker Harness.Execution.Run.AshOban.Worker.Step

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    unless table?("invocations") do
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

    root = Harness.TestTmp.dir("wake-after-commit")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "a.txt"), "a\n")
    File.write!(Path.join(root, "b.txt"), "b\n")
    workspace_id = Ecto.UUID.generate()

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)",
      [Ecto.UUID.dump!(workspace_id), root, "ready"]
    )

    key = "wake-after-commit-#{System.unique_integer([:positive])}"
    version = publish!(key)

    on_exit(fn ->
      cleanup(version.id, workspace_id)
      File.rm_rf!(root)
    end)

    %{key: key, workspace_id: workspace_id}
  end

  test "an invocation whose commit lands after the run's step job has read it still wakes the run",
       %{key: key, workspace_id: workspace_id} do
    glob = fn id, pattern -> {id, "glob", %{"input" => %{"pattern" => pattern}}} end

    ScriptedModel.script!([
      {:tools, [glob.("call_a", "a.txt"), glob.("call_b", "b.txt")]},
      {:text, "SYNTHETIC: done"}
    ])

    run = start!(key, workspace_id)
    assert {:ok, status} = Stepper.step(Run, run.id, actor: @owner)
    assert status in [:waiting, :queued]

    [first, second] = invocations(run)
    assert [:ready, :ready] == [first.status, second.status]

    # The run's `:step` job, waiting: the one every wake of this turn conflicts with.
    assert [waiting] = step_jobs(run, "available")

    # The first tool call finishes and commits; its wake finds the waiting job and inserts nothing.
    assert {:ok, :succeeded} = Executor.execute(Invocation, first.id, actor: @owner)
    assert [%{id: waiting_id}] = step_jobs(run, "available")
    assert waiting_id == waiting.id

    # The second one finishes, and its transaction stays open right after its in-transaction
    # enqueue (which also found the waiting job): the commit has not happened.
    test = self()
    handler = "wake-after-commit-#{System.unique_integer([:positive])}"

    :telemetry.attach(
      handler,
      [:oban, :engine, :insert_job, :stop],
      fn _event, _measurements, meta, _config ->
        worker = Ecto.Changeset.get_field(meta.changeset, :worker)

        if worker == Oban.Worker.to_string(@step_worker) and Process.delete(:hold_commit) do
          send(test, {:held, self()})

          receive do
            :commit -> :ok
          after
            30_000 -> :timeout
          end
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)

    task =
      Task.async(fn ->
        Process.put(:hold_commit, true)
        Executor.execute(Invocation, second.id, actor: @owner)
      end)

    assert_receive {:held, held}, 30_000

    # The waiting job runs now, as the Oban worker: the second invocation is still open for it,
    # so the run has no step to take and the job ends without a model call.
    assert {:ok, nil} = Stepper.due(Run, run.id, actor: @owner)
    assert :ok = perform_job(@step_worker, waiting.args)
    complete_job!(waiting)
    assert [] == step_jobs(run, "available")

    send(held, :commit)
    assert {:ok, :succeeded} = Task.await(task, 30_000)

    # Every invocation is final and the run has a step to take: something must be there to take it.
    # The waiting job was consumed above (as the worker does), so the shared invariant reads the
    # rows exactly as they stand: a run with a step to take and no job is `:parked`.
    assert [:succeeded, :succeeded] == invocations(run) |> Enum.map(& &1.status)
    assert {:ok, %{id: run_id}} = Stepper.due(Run, run.id, actor: @owner)
    assert run_id == run.id
    Harness.RunInvariants.assert!(run)

    assert [_woken] = step_jobs(run, "available"),
           "the run waits with every invocation final and no step job to wake it (a lost wake-up)"

    assert :ok = perform_job(@step_worker, hd(step_jobs(run, "available")).args)
    assert %{status: :completed} = Ash.get!(Run, run.id, actor: @owner)
  end

  defp step_jobs(run, state) do
    Repo.all(
      from(j in Oban.Job,
        where:
          j.worker == ^Oban.Worker.to_string(@step_worker) and j.state == ^state and
            fragment("?->'primary_key'->>'id' = ?", j.args, ^run.id)
      )
    )
  end

  # What the Oban worker's return does to its job's row.
  defp complete_job!(job) do
    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE oban_jobs SET state = 'completed', completed_at = now() WHERE id = $1",
      [job.id]
    )
  end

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

  defp start!(key, workspace_id) do
    {:ok, run} =
      Ash.create(
        Run,
        %{
          agent: key,
          input: "SYNTHETIC: which files are there?",
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace_id
        },
        action: :start,
        actor: @owner
      )

    Harness.RunInvariants.track(run)
  end

  defp invocations(run) do
    run_id = run.id

    Invocation
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(invocation_key: :asc)
    |> Ash.read!(actor: @owner)
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass($1)::text", [name]) do
      {:ok, %{rows: [[found]]}} -> found != nil
      _ -> false
    end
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
