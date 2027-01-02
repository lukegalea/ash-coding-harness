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

  ## The service principal

  A version published with an automation authority (`AshAgent.AgentVersion`,
  `authority: %{"type" => "automation", "name" => name}`) has its runs act as that
  service principal: `%{type: :automation, id: name, on_behalf_of: <starter>, agent: <key>}`,
  not as the person who started them. Its actor is an automation principal with the
  harness's one role (`"owner"`), named in every row it writes, and the person-only acts
  (`accept`, `decide`, `approve`) refuse it by its type.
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

  def principal_for(%{type: :automation, id: id} = actor, _context) when is_binary(id) do
    principal = %{type: :automation, id: id}

    principal =
      case Map.get(actor, :on_behalf_of) do
        person when is_binary(person) -> Map.put(principal, :on_behalf_of, person)
        _none -> principal
      end

    {:ok,
     case Map.get(actor, :agent) do
       agent when is_binary(agent) -> Map.put(principal, :agent, agent)
       _none -> principal
     end}
  end

  def principal_for(_other, _context) do
    {:error, :no_principal}
  end

  @impl true
  def actor_for(record) do
    case record.executing_principal do
      %{type: :person, id: id} ->
        {:ok, %{id: id, type: :person, roles: roles(id)}}

      %{type: :automation, id: id} = principal when is_binary(id) ->
        {:ok, automation_actor(principal)}

      _other ->
        {:error, :no_principal}
    end
  end

  # A service principal: the automation actor the harness's one-role policies let act
  # (`roles: ["owner"]`) and the person-only acts still refuse (`type: :automation`),
  # built from the stored principal so `principal_of/1` reads it back unchanged.
  defp automation_actor(principal) do
    actor = %{id: principal.id, type: :automation, roles: ["owner"]}

    actor =
      case Map.get(principal, :on_behalf_of) do
        person when is_binary(person) -> Map.put(actor, :on_behalf_of, person)
        _none -> actor
      end

    case Map.get(principal, :agent) do
      agent when is_binary(agent) -> Map.put(actor, :agent, agent)
      _none -> actor
    end
  end

  @impl true
  def principal_of(%{type: :person, id: id, roles: ["owner"]}) do
    {:ok, %{type: :person, id: id}}
  end

  def principal_of(%{type: :automation, id: id} = actor) when is_binary(id) do
    principal = %{type: :automation, id: id}

    principal =
      case Map.get(actor, :on_behalf_of) do
        person when is_binary(person) -> Map.put(principal, :on_behalf_of, person)
        _none -> principal
      end

    {:ok,
     case Map.get(actor, :agent) do
       agent when is_binary(agent) -> Map.put(principal, :agent, agent)
       _none -> principal
     end}
  end

  def principal_of(_other) do
    :error
  end

  # A run acts as the person who started it, unless the version was published with an
  # automation authority (`authority: %{"type" => "automation", "name" => name}`): then
  # it acts as that service principal, named by the version and carrying the agent key,
  # on behalf of the person who started it when a person did.
  @impl true
  def run_principal(actor, agent_version, _context) do
    case authority(agent_version) do
      {:automation, name} -> service_principal(actor, name, Map.get(agent_version, :key))
      :requester -> principal_for(actor, %{})
    end
  end

  defp authority(%{authority: %{type: :automation, name: name}}) when is_binary(name),
    do: {:automation, name}

  defp authority(%{authority: %{"type" => "automation", "name" => name}}) when is_binary(name),
    do: {:automation, name}

  defp authority(_version), do: :requester

  defp service_principal(actor, name, key) do
    principal = %{type: :automation, id: name}
    principal = if is_binary(key), do: Map.put(principal, :agent, key), else: principal

    case actor do
      %{type: :person, id: id} when is_binary(id) ->
        {:ok, Map.put(principal, :on_behalf_of, id)}

      %{type: :automation} = automation ->
        case Map.get(automation, :on_behalf_of) do
          person when is_binary(person) -> {:ok, Map.put(principal, :on_behalf_of, person)}
          _none -> {:ok, principal}
        end

      nil ->
        {:ok, principal}

      _other ->
        {:error, :no_principal}
    end
  end

  @impl true
  def requester_for(%{executing_principal: %{type: :person, id: id}}) do
    {:ok, %{id: id, type: :person, roles: roles(id)}}
  end

  def requester_for(%{executing_principal: %{type: :automation, id: id} = principal})
      when is_binary(id) do
    {:ok, automation_actor(principal)}
  end

  def requester_for(_other) do
    {:error, :no_requester}
  end

  # The owner's role follows their id; anyone else is a person with no role.
  defp roles(id), do: if(id == owner_id(), do: ["owner"], else: [])
end
