defmodule Harness.Execution.Identity do
  @moduledoc """
  Who runs as whom, in a one-person shop.

  The only actor the harness knows is the owner. Policies key off the
  `"owner"` role; a run started by the owner executes as a person principal;
  a run's tool calls are requested by the owner, so each governed
  invocation executes as the run does.

  ## The owner's id

  The owner is one person and `owner_id/0` is their id: `config :harness, :owner_id`,
  `"owner"` when nothing is set. Rows that name a person carry it (a run's executing
  principal, an invocation's requester, a mission's approval), and a run or an invocation
  whose principal has that id executes as the owner (`actor_for/1`, `requester_for/1`);
  a principal with any other id is a person the harness gives no role.

  A host that keeps such rows in columns of its own kind (a UUID, say) sets the id its
  store uses, so the decisions it writes for the owner can name them: an approval column
  that takes a UUID stays empty while the owner's id is a word.

  `owner_label/0` is how a receipt names the owner: `config :harness, :owner_label` when
  it is set, the id otherwise.

  ## Service principals per agent version

  A published agent version can name an automation authority:
  `%{"type" => "automation", "name" => "coder-service"}` (and optionally
  `requesterless`). `run_principal/3` makes such a run execute as
  `%{type: :automation, id: name, on_behalf_of: requester_id, agent: version.key}`;
  `actor_for/1` and `requester_for/1` build the same automation actor for its tool
  calls, with the roles granted to that principal in the host configuration.

  The host states the per-agent publish choice and the service principal's grants:

      config :harness, :agent_authorities, %{
        "coder" => %{"type" => "automation", "name" => "coder-service"}
      }

      config :harness, :service_principals, %{
        "coder-service" => %{roles: ["owner"]}
      }

  The authority map is used when the seeds publish a version for that agent key.
  A service principal without a `:service_principals` entry has no grant, so a run
  cannot start as it; an entry with `roles: []` is an explicit grant of no roles.
  Automation actors are distinct from people (`principal_for/2` keeps their type),
  so person-only actions still refuse them even when their roles include `"owner"`.
  """
  @behaviour AshAgent.ExecutionIdentity

  @default_owner_id "owner"

  @spec owner_id() :: String.t()
  def owner_id do
    case Application.get_env(:harness, :owner_id, @default_owner_id) do
      id when is_binary(id) and id != "" ->
        id

      other ->
        raise ArgumentError,
              "config :harness, :owner_id must be a non-empty string, got: #{inspect(other)}"
    end
  end

  @spec owner_label() :: String.t()
  def owner_label, do: Application.get_env(:harness, :owner_label) || owner_id()

  @spec owner_actor() :: %{id: binary(), roles: [binary()], type: :person}

  def owner_actor do
    %{id: owner_id(), type: :person, roles: ["owner"]}
  end

  # What a non-person session acts as: a bench driver, an agent session driving
  # Drive verbs, anything that is not the operator at their own terminal. The
  # vendor's person-only actions (`accept`, `decide`) refuse this type, so what
  # they record is a person's act by construction, not by naming. Acting as the
  # owner identity remains possible and is recorded as such: "accepted through
  # the owner identity" — that a person held it is that actor holder's own
  # discipline, not something this record can prove.
  @spec automation_actor(String.t()) :: %{id: binary(), roles: [binary()], type: :automation}

  def automation_actor(id \\ "harness-session") do
    %{id: id, type: :automation, roles: ["automation"]}
  end

  @impl true
  def principal_for(%{type: :person, id: id}, _context) do
    {:ok, %{type: :person, id: id}}
  end

  def principal_for(%{type: :automation, id: id} = actor, _context) do
    principal = %{type: :automation, id: id, on_behalf_of: Map.get(actor, :on_behalf_of)}

    {:ok,
     if(Map.has_key?(actor, :agent),
       do: Map.put(principal, :agent, Map.get(actor, :agent)),
       else: principal
     )}
  end

  def principal_for(_other, _context) do
    {:error, :no_principal}
  end

  @impl true
  def actor_for(record), do: build_actor(record.executing_principal)

  @impl true
  def principal_of(%{type: :person, id: id, roles: ["owner"]}) do
    {:ok, %{type: :person, id: id}}
  end

  def principal_of(%{type: :automation, id: id} = actor) do
    principal = %{type: :automation, id: id, on_behalf_of: Map.get(actor, :on_behalf_of)}

    {:ok,
     if(Map.has_key?(actor, :agent),
       do: Map.put(principal, :agent, Map.get(actor, :agent)),
       else: principal
     )}
  end

  def principal_of(_other) do
    :error
  end

  @impl true
  def run_principal(actor, agent_version, _context) do
    case authority(agent_version) do
      %{type: :automation, name: name} ->
        cond do
          is_nil(actor) and not requesterless?(agent_version) ->
            {:error, :no_requester}

          true ->
            with {:ok, _roles} <- service_roles(name) do
              {:ok,
               %{
                 type: :automation,
                 id: name,
                 on_behalf_of: requester_id(actor),
                 agent: agent_key(agent_version)
               }}
            end
        end

      %{type: :requester} ->
        principal_for(actor, %{})

      _other ->
        {:error, :no_principal}
    end
  end

  @impl true
  def requester_for(%{executing_principal: principal}), do: build_actor(principal)

  @doc """
  The publish fields for an agent key: the configured automation authority for that
  key, or `%{"type" => "requester"}` when the host has not named a service principal.
  The seeds pass these to `apply_publish`.
  """
  @spec publish_fields(String.t()) :: map()
  def publish_fields(key) when is_binary(key) do
    case Map.get(Application.get_env(:harness, :agent_authorities, %{}), key) do
      nil ->
        %{authority: %{"type" => "requester"}, requesterless: false}

      %{} = configured ->
        configured = Map.new(configured, fn {k, v} -> {to_string(k), v} end)

        case {Map.get(configured, "type"), Map.get(configured, "name")} do
          {type, nil} when type in ["requester", :requester] ->
            %{authority: %{"type" => "requester"}, requesterless: false}

          {type, name}
          when type in ["automation", :automation] and is_binary(name) and name != "" ->
            %{
              authority: %{"type" => "automation", "name" => name},
              requesterless: Map.get(configured, "requesterless", false) == true
            }

          other ->
            raise ArgumentError,
                  "config :harness, :agent_authorities for #{inspect(key)} must name " <>
                    ~s(%{"type" => "requester"} or %{"type" => "automation", "name" => "..."}, got: #{inspect(other)})
        end

      other ->
        raise ArgumentError,
              "config :harness, :agent_authorities for #{inspect(key)} must be a map, got: #{inspect(other)}"
    end
  end

  defp build_actor(%{type: :person, id: id}) do
    {:ok, %{id: id, type: :person, roles: roles(id)}}
  end

  defp build_actor(%{type: :automation, id: id} = principal) do
    with {:ok, service_roles} <- service_roles(id) do
      {:ok,
       %{
         id: id,
         type: :automation,
         roles: service_roles,
         on_behalf_of: Map.get(principal, :on_behalf_of),
         agent: Map.get(principal, :agent)
       }}
    end
  end

  defp build_actor(_other), do: {:error, :no_principal}

  defp service_roles(name) do
    case Map.get(Application.get_env(:harness, :service_principals, %{}), name) do
      roles when is_list(roles) ->
        {:ok, roles}

      %{} = configured ->
        case Map.get(configured, :roles) || Map.get(configured, "roles") do
          roles when is_list(roles) -> {:ok, roles}
          _ -> {:error, :no_service_principal_grant}
        end

      _other ->
        {:error, :no_service_principal_grant}
    end
  end

  defp authority(%{authority: %{} = authority}), do: normalize_authority(authority)
  defp authority(%{"authority" => %{} = authority}), do: normalize_authority(authority)
  defp authority(_other), do: %{type: :requester}

  defp normalize_authority(authority) do
    authority = Map.new(authority, fn {k, v} -> {to_string(k), v} end)

    case {Map.get(authority, "type"), Map.get(authority, "name")} do
      {type, name} when type in ["automation", :automation] and is_binary(name) ->
        %{type: :automation, name: name}

      {type, nil} when type in ["requester", :requester] ->
        %{type: :requester}

      _other ->
        %{}
    end
  end

  defp requester_id(nil), do: nil
  defp requester_id(%{type: :person, id: id}), do: id
  defp requester_id(%{"type" => type, "id" => id}) when type in ["person", :person], do: id
  defp requester_id(%{type: :automation} = actor), do: Map.get(actor, :on_behalf_of)

  defp requester_id(%{"type" => type} = actor) when type in ["automation", :automation],
    do: Map.get(actor, "on_behalf_of")

  defp requester_id(_other), do: nil

  defp requesterless?(%{requesterless: true}), do: true
  defp requesterless?(%{"requesterless" => true}), do: true
  defp requesterless?(_other), do: false

  defp agent_key(%{key: key}), do: key
  defp agent_key(%{"key" => key}), do: key
  defp agent_key(_other), do: nil

  # The owner's role follows their id; anyone else is a person with no role.
  defp roles(id), do: if(id == owner_id(), do: ["owner"], else: [])
end
