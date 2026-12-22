defmodule Fixture.Execution.Identity do
  @moduledoc """
  Who an asker run executes as (`AshAgent.ExecutionIdentity`).

  A person runs as themselves. The actor is never carried over from the caller: it is
  rebuilt from the principal's id in the row's tenant, with its actor context read
  afresh from the grant rows (`Fixture.Grants.attach/2`), so a tool runs with exactly
  the grants the person holds now.

  Only the asker agent (`Fixture.Ask.agent_key/0`) may be started, and only by a
  person.
  """
  @behaviour AshAgent.ExecutionIdentity

  alias Fixture.Person

  @impl true
  def principal_for(%Person{id: id}, _context) when is_binary(id),
    do: {:ok, %{type: :person, id: id}}

  def principal_for(_actor, _context), do: {:error, :not_a_person}

  @impl true
  def actor_for(%{executing_principal: principal, organization_id: tenant})
      when is_binary(tenant) do
    case AshAgent.ExecutionIdentity.identity(principal) do
      {"person", id, _on_behalf_of, _agent} when is_binary(id) ->
        {:ok, Fixture.Grants.attach(%Person{id: id, organization_id: tenant}, tenant)}

      _other ->
        {:error, :not_a_person}
    end
  end

  def actor_for(_row), do: {:error, :no_tenant}

  @impl true
  def principal_of(%Person{id: id}) when is_binary(id), do: {:ok, %{type: :person, id: id}}
  def principal_of(_actor), do: :error

  @impl true
  def run_principal(%Person{id: id}, %{key: key}, _context) when is_binary(id) do
    if key == Fixture.Ask.agent_key(),
      do: {:ok, %{type: :person, id: id}},
      else: {:error, :no_start_grant}
  end

  def run_principal(_actor, _version, _context), do: {:error, :not_a_person}

  @impl true
  def requester_for(run), do: actor_for(run)
end
