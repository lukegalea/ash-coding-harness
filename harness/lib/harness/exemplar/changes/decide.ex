defmodule Harness.Exemplar.Changes.Decide do
  @moduledoc """
  A person's approve or reject of a proposal (`AshAgent.Mission.Person`): only a
  person acting as themselves, never an automation principal and never a call from
  inside an agent run. Approval additionally refuses a `failing` proposal and a stale
  fence; both decisions record who decided.
  """
  use Ash.Resource.Change

  alias AshAgent.Mission.Person
  alias Harness.Exemplar.Fence

  @impl true
  def change(changeset, _opts, context) do
    action = changeset.action.name
    target = if action == :approve, do: :approved, else: :rejected

    changeset
    |> AshStateMachine.transition_state(target)
    |> Person.require(
      Harness.Execution.Identity,
      context,
      "#{action} a proposal",
      fn changeset, principal ->
        changeset
        |> Ash.Changeset.force_change_attribute(:decided_by, AshAgent.Digest.canonical(principal))
        |> guard(action)
      end
    )
  end

  defp guard(changeset, :reject), do: changeset

  defp guard(changeset, :approve) do
    data = changeset.data

    cond do
      data.check_status == :failing ->
        Ash.Changeset.add_error(changeset,
          message: "the proposal's check failed: it can be rejected, not approved"
        )

      Fence.digest(data.invoice_id) != data.digest ->
        Ash.Changeset.add_error(changeset,
          message: "the lines changed since the proposal was assembled: the approval is refused"
        )

      true ->
        changeset
    end
  end
end
