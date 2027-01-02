defmodule Harness.Execution.ServicePrincipalTest do
  @moduledoc """
  Host support for per-agent-version service principals (`Harness.Execution.Identity`):
  publish fields from host config, run start as an automation principal, and the actor
  callbacks that run its tool calls with only its configured roles. SYNTHETIC rows only.
  """
  use ExUnit.Case, async: false

  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Repo

  setup do
    previous =
      for key <- [:agent_authorities, :service_principals],
          do: {key, Application.get_env(:harness, key)}

    service = "service-principal-#{System.unique_integer([:positive])}"
    key = "service-agent-#{System.unique_integer([:positive])}"

    Application.put_env(:harness, :agent_authorities, %{
      key => %{"type" => "automation", "name" => service}
    })

    Application.put_env(:harness, :service_principals, %{service => %{roles: ["owner"]}})

    on_exit(fn ->
      for {name, value} <- previous do
        if is_nil(value),
          do: Application.delete_env(:harness, name),
          else: Application.put_env(:harness, name, value)
      end
    end)

    %{service: service, key: key}
  end

  test "publish_fields reads the host authority for the agent key and defaults to requester",
       %{service: service, key: key} do
    assert %{
             authority: %{"type" => "automation", "name" => ^service},
             requesterless: false
           } = Identity.publish_fields(key)

    Application.delete_env(:harness, :agent_authorities)

    assert %{authority: %{"type" => "requester"}, requesterless: false} =
             Identity.publish_fields(key)

    Application.put_env(:harness, :agent_authorities, %{key => %{"type" => "automation"}})

    assert_raise ArgumentError, ~r/agent_authorities/, fn ->
      Identity.publish_fields(key)
    end
  end

  test "a version published with automation authority runs as its service principal and callbacks build that actor",
       %{service: service, key: key} do
    version = publish!(key)

    assert {:ok, run} =
             Ash.create(Run, %{agent: key, input: "SYNTHETIC: answer the question."},
               action: :start,
               actor: Identity.owner_actor()
             )

    principal = %{
      type: :automation,
      id: service,
      on_behalf_of: Identity.owner_id(),
      agent: key
    }

    assert run.agent_version_id == version.id
    assert run.executing_principal == principal

    {:ok, actor} = Identity.actor_for(run)

    assert actor == %{
             id: service,
             type: :automation,
             roles: ["owner"],
             on_behalf_of: Identity.owner_id(),
             agent: key
           }

    assert Identity.requester_for(run) == {:ok, actor}
    assert Identity.principal_of(actor) == {:ok, principal}
    assert Identity.principal_for(actor, %{}) == {:ok, principal}
  end

  test "a service principal with no grant cannot start or act, and explicit empty roles are refused at use",
       %{service: service, key: key} do
    version = publish!(key)
    Application.delete_env(:harness, :service_principals)

    assert {:error, :no_service_principal_grant} =
             Identity.run_principal(Identity.owner_actor(), version, %{mode: :live})

    assert {:error,
            %Ash.Error.Forbidden{
              errors: [%AshAgent.Invocation.NoPrincipal{reason: :no_service_principal_grant}]
            }} =
             Ash.create(Run, %{agent: key, input: "SYNTHETIC: answer."},
               action: :start,
               actor: Identity.owner_actor()
             )

    principal = %{type: :automation, id: service, on_behalf_of: Identity.owner_id(), agent: key}

    assert {:error, :no_service_principal_grant} =
             Identity.actor_for(%{executing_principal: principal})

    assert {:error, :no_service_principal_grant} =
             Identity.requester_for(%{executing_principal: principal})

    Application.put_env(:harness, :service_principals, %{service => %{roles: []}})

    assert {:ok, %{roles: []}} = Identity.actor_for(%{executing_principal: principal})
  end

  test "requesterless automation authority can start without a person; requester authority cannot",
       %{service: service, key: key} do
    version = %{
      key: key,
      authority: %{type: :automation, name: service},
      requesterless: true
    }

    assert {:ok, %{type: :automation, id: ^service, on_behalf_of: nil, agent: ^key}} =
             Identity.run_principal(nil, version, %{mode: :live})

    assert {:error, :no_requester} =
             Identity.run_principal(nil, Map.put(version, :requesterless, false), %{mode: :live})
  end

  test "owner runs still execute as the requester person" do
    Application.delete_env(:harness, :agent_authorities)
    version = publish!("requester-agent-#{System.unique_integer([:positive])}")

    assert {:ok, %{type: :person, id: id}} =
             Identity.run_principal(Identity.owner_actor(), version, %{mode: :live})

    assert id == Identity.owner_id()
  end

  defp publish!(key) do
    fields = Identity.publish_fields(key)

    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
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
      Ash.update(draft, fields, action: :apply_publish, actor: Identity.owner_actor())

    on_exit(fn -> cleanup(published.id) end)
    published
  end

  defp cleanup(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
