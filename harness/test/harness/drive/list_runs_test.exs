defmodule Harness.Drive.ListRunsTest do
  @moduledoc """
  Run discovery (#215): `Drive.list_runs/1` returns the same plain-data
  shape as `status/1` rows, filtered by status, newest first, paginated by
  the `:before` cursor.
  """
  use ExUnit.Case, async: false

  alias Harness.Drive
  alias Harness.Execution.{AgentVersion, Identity, Mission}
  alias Harness.Repo

  require Ash.Query

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)

    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM invocations", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM agent_steps", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM runs", [])
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM agent_missions", [])

    owner = Identity.owner_actor()
    version_id = seed_version(owner)

    # The item shape to_item builds; define_and_approve_item adds the agent
    # version and the digest.
    criteria = [
      %{
        "id" => "adhoc/listruns",
        "AC-check" => %{
          "wording" => "The task's test command exits 0 on the result.",
          "observe" => [%{"type" => "probe", "check" => "task-test", "command" => "true"}]
        }
      }
    ]

    item = %{
      goal_item: "adhoc/listruns",
      goal_version: 1,
      criteria: criteria,
      criteria_lock: Harness.Mission.Catalogue.criteria_lock(criteria),
      write_scope: %{"paths" => ["lib/"]}
    }

    {:ok, mission} = Harness.Mission.Missions.define_and_approve_item(item)

    # Seeded rows, not started runs: discovery is a read over history, and
    # a state machine's transitions are not what this test exercises.
    runs =
      for status <- [:completed, :failed, :running] do
        Ash.Seed.seed!(%Harness.Execution.Run{
          mission_id: mission.id,
          input: "SYNTHETIC: list-runs probe.",
          origin: :eval,
          run_key:
            "listruns-" <> to_string(System.system_time(:millisecond)) <> "-" <> to_string(status),
          agent_key: "coder",
          agent_version_id: version_id,
          status: status
        })
      end

    on_exit(fn ->
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM runs", [])
      Ecto.Adapters.SQL.query!(Repo, "DELETE FROM agent_missions", [])
    end)

    {:ok, mission: mission, runs: runs}
  end

  test "list_runs returns all runs newest first in the status row shape" do
    assert {:ok, %{runs: runs, next_before: next_before}} = Drive.list_runs([])
    assert length(runs) == 3

    %{} = next_before

    for row <- runs do
      assert MapSet.subset?(
               MapSet.new(Map.keys(row)),
               MapSet.new([
                 :run_id,
                 :mission_id,
                 :status,
                 :blocked_on,
                 :step,
                 :tool_calls,
                 :repairs,
                 :parks,
                 :error_code,
                 :park_kind,
                 :park_evidence,
                 :needed,
                 :child_isolation,
                 :starting_check,
                 :created_at,
                 :agent_key,
                 :agent_role,
                 :parent_run_id,
                 :root_run_id,
                 :delegated_by_id
               ])
             )

      assert is_binary(row.run_id)
      assert row.agent_key == "coder"
      assert row.agent_role == :coder
      assert row.parent_run_id == nil
      assert %{available: available} = row.child_isolation
      assert is_boolean(available)
      assert %{result: "not_known"} = row.starting_check
    end

    # Newest first: the last row is the oldest run.
    inserted = Enum.map(runs, & &1.created_at)
    assert inserted == Enum.sort(inserted, {:desc, DateTime})
  end

  test "the status filter selects one or a list" do
    assert {:ok, %{runs: runs}} = Drive.list_runs(status: :running)
    assert Enum.all?(runs, &(&1.status == :running))

    assert {:ok, %{runs: both}} = Drive.list_runs(status: [:completed, :failed])
    assert Enum.all?(both, &(&1.status in [:completed, :failed]))
    assert length(both) == 2
  end

  test "the before cursor pages back" do
    {:ok, %{runs: [newest | rest], next_before: cursor}} = Drive.list_runs([])
    assert length(rest) == 2 and cursor

    assert {:ok, %{runs: older}} = Drive.list_runs(before: cursor)
    refute newest.run_id in Enum.map(older, & &1.run_id)

    assert MapSet.subset?(
             MapSet.new(Enum.map(older, & &1.run_id)),
             MapSet.new(Enum.map(rest, & &1.run_id))
           )
  end

  test "an empty filter result is an empty page" do
    assert {:ok, %{runs: [], next_before: nil}} = Drive.list_runs(status: :waiting)
  end

  test "rows carry the agent's key and role and the delegation links", %{
    mission: mission,
    runs: [coder_run | _]
  } do
    planner =
      Ash.Seed.seed!(%Harness.Execution.Run{
        mission_id: mission.id,
        input: "SYNTHETIC: planner role row.",
        origin: :eval,
        run_key: "listruns-role-planner",
        agent_key: "harness.role.planner",
        agent_version_id: coder_run.agent_version_id,
        status: :running
      })

    child =
      Ash.Seed.seed!(%Harness.Execution.Run{
        mission_id: mission.id,
        input: "SYNTHETIC: coder child row.",
        origin: :eval,
        run_key: "listruns-role-child",
        agent_key: "harness.role.coder",
        agent_version_id: coder_run.agent_version_id,
        status: :queued,
        parent_run_id: planner.id,
        root_run_id: planner.id,
        delegated_by_id: planner.id
      })

    assert {:ok, %{runs: rows}} = Drive.list_runs(limit: 500)
    planner_row = Enum.find(rows, &(&1.run_id == planner.id))
    child_row = Enum.find(rows, &(&1.run_id == child.id))

    assert planner_row.agent_key == "harness.role.planner"
    assert planner_row.agent_role == :planner
    assert planner_row.parent_run_id == nil

    assert child_row.agent_key == "harness.role.coder"
    assert child_row.agent_role == :coder
    assert child_row.parent_run_id == planner.id
    assert child_row.root_run_id == planner.id
    assert child_row.delegated_by_id == planner.id

    # the single-run read carries the same fields as the list row
    assert {:ok, status} = Drive.status(child.id)
    assert status.agent_key == "harness.role.coder"
    assert status.agent_role == :coder
    assert status.parent_run_id == planner.id
    assert status.root_run_id == planner.id
    assert status.delegated_by_id == planner.id
  end

  defp seed_version(actor) do
    existing = AgentVersion |> Ash.Query.filter(key == "coder") |> Ash.read!(authorize?: false)

    published = Enum.find(existing, &(&1.status == :published or &1.published_at))

    if published do
      published.id
    else
      {:ok, draft} =
        Ash.create(
          AgentVersion,
          %{
            key: "coder",
            instructions: "SYNTHETIC: list-runs test agent.",
            model_profile: "default",
            toolset: [],
            limits: %{
              max_steps: 10,
              max_tool_calls: 10,
              deadline: 300,
              token_budget: 50_000,
              max_repairs: 1
            },
            output_type: "string"
          },
          action: :create_draft,
          actor: actor
        )

      {:ok, v} =
        Ash.update(draft, %{authority: %{"type" => "requester"}},
          action: :apply_publish,
          actor: actor
        )

      v.id
    end
  end
end
