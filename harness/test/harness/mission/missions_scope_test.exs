defmodule Harness.Mission.MissionsScopeTest do
  @moduledoc """
  What a mission defined from an item is approved to call. A run may call only the targets
  its mission's write scope names, so `Harness.Mission.Missions` approves an item that names
  none for the agent version's own tool targets, and keeps the list of one that names any.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias Harness.Execution.{AgentVersion, Identity}
  alias Harness.Mission.{Catalogue, Missions}
  alias Harness.Repo

  @owner Identity.owner_actor()
  @targets ["Harness.ToolCall.kit_read", "Harness.Note.record"]

  @criterion %{
    "id" => "SYNTHETIC-SCOPE/AC-answer",
    "version" => 1,
    "wording" => "The answer names 4100.",
    "observe" => [%{"type" => "locator", "expected" => ["4100"]}]
  }

  @item %{
    goal_item: "SYNTHETIC-SCOPE",
    goal_version: 1,
    criteria: [@criterion],
    criteria_lock: Catalogue.criteria_lock([@criterion]),
    max_tool_calls: 5,
    deadline: 600
  }

  setup do
    key = "scope-test-#{System.unique_integer([:positive])}"

    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: answer the question.",
          model_profile: "default",
          toolset: Enum.map(@targets, &%{"target" => &1}),
          limits: %{
            max_steps: 5,
            max_tool_calls: 5,
            deadline: 600,
            token_budget: 10_000,
            max_repairs: 1
          },
          output_type: "string"
        },
        action: :create_draft,
        actor: @owner
      )

    {:ok, version} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: @owner
      )

    on_exit(fn ->
      id = Ecto.UUID.dump!(version.id)

      Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_missions WHERE agent_version_id = $1", [id])

      Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [id])
    end)

    %{key: key}
  end

  test "an item that names no actions is approved for the version's tools", %{key: key} do
    item = Map.put(@item, :write_scope, %{"paths" => ["harness/lib/**"]})

    assert {:ok, mission} = Missions.define_and_approve_item(item, agent: key)

    assert mission.status == :approved
    assert mission.write_scope["paths"] == ["harness/lib/**"]
    assert Enum.sort(mission.write_scope["actions"]) == Enum.sort(@targets)
  end

  test "an item that names actions keeps them", %{key: key} do
    item = Map.put(@item, :write_scope, %{"paths" => [], "actions" => ["Harness.Note.record"]})

    assert {:ok, mission} = Missions.define_and_approve_item(item, agent: key)

    assert mission.write_scope["actions"] == ["Harness.Note.record"]
  end
end
