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
    {:ok, Map.put(%{type: :automation, id: id}, :on_behalf_of, Map.get(actor, :on_behalf_of))}
  end

  def principal_for(_other, _context) do
    {:error, :no_principal}
  end

  @impl true
  def actor_for(record) do
    case record.executing_principal do
      %{type: :person, id: id} ->
        {:ok, %{id: id, type: :person, roles: roles(id)}}

      _other ->
        {:error, :no_principal}
    end
  end

  @impl true
  def principal_of(%{type: :person, id: id, roles: ["owner"]}) do
    {:ok, %{type: :person, id: id}}
  end

  def principal_of(_other) do
    :error
  end

  @impl true
  def run_principal(actor, _agent_version, _context) do
    # P2: the owner starts anything; the run executes as the requester.
    principal_for(actor, %{})
  end

  @impl true
  def requester_for(%{executing_principal: %{type: :person, id: id}}) do
    {:ok, %{id: id, type: :person, roles: roles(id)}}
  end

  def requester_for(_other) do
    {:error, :no_requester}
  end

  # The owner's role follows their id; anyone else is a person with no role.
  defp roles(id), do: if(id == owner_id(), do: ["owner"], else: [])
end
