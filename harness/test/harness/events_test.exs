defmodule Harness.EventsTest do
  @moduledoc """
  What a run does is published on the topics of `Harness.Events`, after the write has committed
  and as small facts only. SYNTHETIC data only.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Mission.Approval
  alias Harness.Events
  alias Harness.Events.Event
  alias Harness.Execution.{AgentVersion, Identity, Mission, Run}
  alias Harness.Mission.Catalogue
  alias Harness.Repo
  alias Harness.ToolCall.Journal

  @owner Identity.owner_actor()

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  setup do
    key = "events-#{System.unique_integer([:positive])}"
    version = publish!(key)
    workspace = Ecto.UUID.generate()

    Repo.query!("INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)", [
      Ecto.UUID.dump!(workspace),
      Harness.TestTmp.dir("events"),
      "ready"
    ])

    on_exit(fn -> cleanup(version.id, workspace) end)
    %{key: key, version: version, workspace: workspace}
  end

  describe "a run" do
    test "its first row and its status changes reach the runs, its own and its mission's topic",
         ctx do
      mission = mission!(ctx)

      Events.subscribe(Events.runs_topic())
      Events.subscribe(Events.mission_topic(mission.id))

      run = start!(ctx, mission)
      Events.subscribe(Events.run_topic(run.id))

      # on the runs topic and the mission's, each once
      assert_receive %Event{kind: :run, run_id: id, mission_id: mid, data: %{status: :queued}}
      assert {id, mid} == {run.id, mission.id}
      assert_receive %Event{kind: :run, run_id: ^id, data: %{status: :queued}}

      Ash.update!(run, %{}, action: :request_cancel, actor: @owner)

      assert_receive %Event{
        kind: :run,
        run_id: ^id,
        data: %{status: :cancelled, previous: :queued}
      }
    end

    test "a subscriber to another run hears nothing of it", ctx do
      other = Ecto.UUID.generate()
      Events.subscribe(Events.run_topic(other))
      start!(ctx, nil)
      refute_receive %Event{}, 200
    end
  end

  describe "a journaled call" do
    test "reaches the run's topic with its facts and none of its arguments or result", ctx do
      run = start!(ctx, nil)
      Events.subscribe(Events.run_topic(run.id))
      Events.subscribe(Events.workspace_topic(ctx.workspace))
      flush()

      id =
        Journal.record(
          %{
            run_id: run.id,
            workspace_id: ctx.workspace,
            tool: "read",
            args: %{"path" => "secret.ex"},
            result: "the file's text",
            exit_code: 0,
            duration_ms: 12,
            paths: ["secret.ex"]
          },
          actor: @owner
        )

      # once on the run's topic and once on the workspace's: one subscriber, two topics
      for _ <- 1..2 do
        assert_receive %Event{
          kind: :tool_call,
          id: ^id,
          run_id: run_id,
          workspace_id: workspace_id,
          data: %{seq: 1, tool: "read", status: :ok, exit_code: 0, paths: ["secret.ex"]} = data
        }

        assert run_id == run.id
        assert workspace_id == ctx.workspace
        refute Map.has_key?(data, :args)
        refute Map.has_key?(data, :result)
      end
    end

    test "a write that rolls back publishes nothing", ctx do
      run = start!(ctx, nil)
      Events.subscribe(Events.run_topic(run.id))
      flush()

      assert {:error, :rolled_back} =
               Repo.transaction(fn ->
                 assert is_binary(Journal.record(%{run_id: run.id, tool: "read"}, actor: @owner))
                 Repo.rollback(:rolled_back)
               end)

      refute_receive %Event{kind: :tool_call}, 300
    end
  end

  describe "a workspace" do
    test "each step of its lifecycle is published, to the run that has it", ctx do
      run = start!(ctx, nil)
      Events.subscribe(Events.run_topic(run.id))
      flush()

      workspace =
        Ash.create!(
          Harness.Mission.Workspace,
          %{path: Harness.TestTmp.dir("events_ws"), run_id: run.id},
          action: :provision,
          actor: @owner
        )

      on_exit(fn ->
        Repo.query!("DELETE FROM workspaces WHERE id = $1", [Ecto.UUID.dump!(workspace.id)])
      end)

      id = workspace.id
      assert_receive %Event{kind: :workspace, id: ^id, data: %{status: :creating}}

      Ash.update!(workspace, %{}, action: :mark_ready, actor: @owner)
      assert_receive %Event{kind: :workspace, id: ^id, data: %{status: :ready}}
    end
  end

  describe "an objection and a checkpoint" do
    test "are published when written, and an objection again when it is resolved", ctx do
      run = start!(ctx, nil)
      Events.subscribe(Events.run_topic(run.id))
      flush()

      {:ok, objection} =
        Harness.Loop.Objections.record(
          %Harness.Loop.ObjectionDecision{action: :block, path: "lib/a.ex", reason: "no"},
          %{run_id: run.id, gate: "g"},
          actor: @owner
        )

      assert_receive %Event{
        kind: :objection,
        id: id,
        data: %{gate: "g", severity: :block, status: :open, path: "lib/a.ex"}
      }

      assert id == objection.id

      Ash.update!(objection, %{}, action: :heed, actor: @owner)
      assert_receive %Event{kind: :objection, data: %{status: :heeded}}

      Ash.create!(Harness.Checkpoint, %{run_id: run.id, seq: 1, kind: :restart},
        action: :record,
        actor: @owner
      )

      assert_receive %Event{kind: :checkpoint, data: %{seq: 1, kind: :restart}}
    end
  end

  describe "topics" do
    test "an event goes to the topics it names, and only a run or step event to a mission's" do
      event = %Event{
        kind: :tool_call,
        id: "c",
        run_id: "r",
        mission_id: "m",
        workspace_id: "w"
      }

      assert Events.topics(event) == ["harness:run:r", "harness:workspace:w"]

      assert Events.topics(%{event | kind: :run, workspace_id: nil}) ==
               ["harness:runs", "harness:run:r", "harness:mission:m"]

      assert Events.topics(%{event | kind: :step, workspace_id: nil}) ==
               ["harness:run:r", "harness:mission:m"]
    end

    test "publishing never fails: a bus that is not there drops the event" do
      assert :ok = Events.broadcast(%Event{kind: :run, id: "x", run_id: "x"})

      pid = Process.whereis(Harness.PubSub)
      assert is_pid(pid)
    end
  end

  # --- helpers -----------------------------------------------------------------------------

  # Events of the setup (the run's own first row) the test does not mean to read.
  defp flush do
    receive do
      %Event{} -> flush()
    after
      100 -> :ok
    end
  end

  defp start!(ctx, mission) do
    Ash.create!(
      Run,
      %{
        agent: ctx.key,
        input: "SYNTHETIC",
        subject_type: "Harness.Mission.Workspace",
        subject_id: ctx.workspace,
        mission_id: mission && mission.id
      },
      action: :start,
      actor: @owner
    )
  end

  defp mission!(ctx) do
    criteria = [
      %{
        "id" => "SYNTHETIC-1/AC-scope",
        "version" => 1,
        "wording" => "Only application code changed.",
        "observe" => [%{"type" => "footprint", "within" => ["lib/**"]}]
      }
    ]

    Mission
    |> Ash.create!(
      %{
        goal_item: "SYNTHETIC-1",
        goal_version: 1,
        criteria: criteria,
        criteria_lock: Catalogue.criteria_lock(criteria),
        agent_key: ctx.key,
        agent_version_id: ctx.version.id,
        write_scope: %{"paths" => ["lib/**"], "actions" => []}
      },
      action: :define,
      actor: @owner
    )
    |> then(&Ash.update!(&1, %{digest: Approval.digest(&1)}, action: :approve, actor: @owner))
  end

  defp publish!(key) do
    AgentVersion
    |> Ash.create!(
      %{
        key: key,
        instructions: "SYNTHETIC",
        model_profile: "default",
        toolset: [],
        limits: %{
          max_steps: 20,
          max_tool_calls: 20,
          deadline: 600,
          token_budget: 100_000,
          max_repairs: 1
        },
        output_type: "string"
      },
      action: :create_draft,
      actor: @owner
    )
    |> Ash.update!(%{authority: %{"type" => "requester"}}, action: :apply_publish, actor: @owner)
  end

  defp cleanup(version_id, workspace_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM objections WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM checkpoints WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM tool_calls WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_missions WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ],
        do: Repo.query!(sql, [id])

    Repo.query!("DELETE FROM workspaces WHERE id = $1", [Ecto.UUID.dump!(workspace_id)])
  end
end
