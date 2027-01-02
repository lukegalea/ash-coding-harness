defmodule Harness.Execution.ServicePrincipalTest do
  @moduledoc """
  A version published with an automation authority has its runs act as that service
  principal, not as the person who started them (`Harness.Execution.Identity`).

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Repo

  test "a version published with an automation authority runs as its service principal" do
    version = publish!(%{"type" => "automation", "name" => "invoice-ap"})
    on_exit(fn -> cleanup(version.id) end)

    {:ok, run} =
      Ash.create(Run, %{agent: version.key, input: "SYNTHETIC: check."},
        action: :start,
        actor: Identity.owner_actor()
      )

    run = Ash.get!(Run, run.id, actor: Identity.owner_actor())

    assert run.executing_principal == %{
             type: :automation,
             id: "invoice-ap",
             on_behalf_of: Identity.owner_id(),
             agent: version.key
           }

    # The actor the run's calls are requested as: an automation principal named by the
    # version, carrying the principal it runs as back unchanged.
    assert {:ok, actor} = Identity.actor_for(run)

    assert actor == %{
             id: "invoice-ap",
             type: :automation,
             roles: ["owner"],
             on_behalf_of: Identity.owner_id(),
             agent: version.key
           }

    assert Identity.principal_of(actor) == {:ok, run.executing_principal}

    assert {:ok, requester} = Identity.requester_for(run)
    assert Identity.principal_for(requester, %{}) == {:ok, run.executing_principal}
  end

  test "a version with a requester authority keeps running as the person who started it" do
    version = publish!(%{"type" => "requester"})
    on_exit(fn -> cleanup(version.id) end)

    {:ok, run} =
      Ash.create(Run, %{agent: version.key, input: "SYNTHETIC: check."},
        action: :start,
        actor: Identity.owner_actor()
      )

    run = Ash.get!(Run, run.id, actor: Identity.owner_actor())
    assert run.executing_principal == %{type: :person, id: Identity.owner_id()}
  end

  defp publish!(authority) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: "service-principal-test-#{System.unique_integer([:positive])}",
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
      Ash.update(draft, %{authority: authority},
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
