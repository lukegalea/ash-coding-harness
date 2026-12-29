defmodule Harness.OwnerIdTest do
  @moduledoc """
  The owner's id and label (`Harness.Execution.Identity`): a host names the owner in the
  id its store uses, and the rows the owner's acts write carry that id.

  Not async: it sets the owner's id in the application environment, which every read of the
  owner shares. Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Mission.Approval
  alias Harness.Execution.{AgentVersion, ApprovalAuthority, Identity, Mission, Run}
  alias Harness.Repo

  @id "6d1f0a5e-4a5e-4a3e-9a0e-0c6f2a1b7d01"

  @criterion %{
    "id" => "SYNTHETIC-1/AC-answer",
    "version" => 1,
    "wording" => "The answer names the owner's id.",
    "observe" => [%{"type" => "locator", "expected" => ["Harness.Execution.Identity"]}]
  }

  setup do
    previous =
      {Application.get_env(:harness, :owner_id), Application.get_env(:harness, :owner_label)}

    Application.put_env(:harness, :owner_id, @id)
    Application.delete_env(:harness, :owner_label)

    # An unset key is put back as unset: a key set to nil is read, and is not an id.
    on_exit(fn ->
      restore(:owner_id, elem(previous, 0))
      restore(:owner_label, elem(previous, 1))
    end)

    :ok
  end

  test "the owner acts under the configured id, and runs and requests under it are the owner's" do
    assert Identity.owner_id() == @id
    assert Identity.owner_actor() == %{id: @id, type: :person, roles: ["owner"]}
    assert {:ok, %{type: :person, id: @id}} = Identity.principal_for(Identity.owner_actor(), %{})

    principal = %{executing_principal: %{type: :person, id: @id}}

    assert {:ok, %{id: @id, type: :person, roles: ["owner"]}} = Identity.actor_for(principal)
    assert {:ok, %{id: @id, type: :person, roles: ["owner"]}} = Identity.requester_for(principal)
    assert {:ok, %{type: :person, id: @id}} = Identity.principal_of(Identity.owner_actor())
    assert [@id] = ApprovalAuthority.holders(nil, :approver)
  end

  test "a principal still named by the word is a person with no role" do
    by_word = %{executing_principal: %{type: :person, id: "owner"}}

    assert {:ok, %{roles: []}} = Identity.actor_for(by_word)
    assert {:ok, %{roles: []}} = Identity.requester_for(by_word)
  end

  test "an owner id that is not a non-empty string is refused" do
    for other <- [nil, "", 7] do
      Application.put_env(:harness, :owner_id, other)

      assert_raise ArgumentError, ~r/config :harness, :owner_id must be a non-empty string/, fn ->
        Identity.owner_id()
      end
    end
  end

  test "the rows the owner's acts write carry their id, and a receipt names them by the label" do
    Application.put_env(:harness, :owner_label, "Grace")
    version = publish!()
    on_exit(fn -> cleanup(version.id) end)

    {:ok, draft} =
      Mission
      |> Ash.Changeset.for_create(
        :define,
        %{
          mission_key: "owner-id-test-#{System.unique_integer([:positive])}",
          goal_item: "SYNTHETIC: name the module.",
          goal_version: 1,
          criteria: [@criterion],
          criteria_lock: Harness.Mission.Catalogue.criteria_lock([@criterion]),
          agent_key: version.key,
          agent_version_id: version.id
        },
        actor: Identity.owner_actor()
      )
      |> Ash.create()

    {:ok, approved} =
      draft
      |> Ash.Changeset.for_update(:approve, %{digest: Approval.digest(draft)},
        actor: Identity.owner_actor()
      )
      |> Ash.update()

    assert approved.status == :approved
    assert approved.approved_by == %{"id" => @id, "type" => "person"}

    {:ok, run} =
      Ash.create(
        Run,
        %{agent: version.key, input: "SYNTHETIC: which module?", mission_id: approved.id},
        action: :start,
        actor: Identity.owner_actor()
      )

    assert %{executing_principal: %{type: :person, id: @id}} =
             Ash.get!(Run, run.id, actor: Identity.owner_actor())

    assert {:ok, %{approved_by: "Grace"}} = Harness.Mission.Explainer.run_map(run.id)
  end

  defp restore(key, nil), do: Application.delete_env(:harness, key)
  defp restore(key, value), do: Application.put_env(:harness, key, value)

  defp publish! do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: "owner-id-test-#{System.unique_integer([:positive])}",
          instructions: "SYNTHETIC: answer the question.",
          model_profile: "default",
          toolset: [],
          limits: %{
            max_steps: 2,
            max_tool_calls: 1,
            deadline: 60,
            token_budget: 1_000,
            max_repairs: 0
          },
          output_type: "string"
        },
        action: :create_draft,
        actor: Identity.owner_actor()
      )

    {:ok, published} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: Identity.owner_actor()
      )

    published
  end

  defp cleanup(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM evidence WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_missions WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
