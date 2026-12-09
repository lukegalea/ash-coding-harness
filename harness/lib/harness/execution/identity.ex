defmodule Harness.Execution.Identity do
  @moduledoc """
  Who runs as whom, in a one-person shop.

  The only actor the harness knows is the owner. Policies key off the
  `"owner"` role; a run started by the owner executes as a person principal;
  a run's tool calls are requested by the owner, so each governed
  invocation executes as the run does.
  """
  @behaviour AshAgent.ExecutionIdentity

  @owner_id "owner"

  @spec owner_id() :: String.t()

  def owner_id, do: @owner_id

  @spec owner_actor() :: %{id: binary(), roles: [binary()], type: :person}

  def owner_actor do
    %{id: @owner_id, type: :person, roles: ["owner"]}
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
        {:ok,
         %{
           id: id,
           type: :person,
           roles: if(id == @owner_id, do: ["owner"], else: [])
         }}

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
    {:ok,
     %{
       id: id,
       type: :person,
       roles: if(id == @owner_id, do: ["owner"], else: [])
     }}
  end

  def requester_for(_other) do
    {:error, :no_requester}
  end
end
