defmodule Harness.Exemplar.Changes.Apply do
  @moduledoc """
  A person applies an approved proposal: each line's proposed decision becomes its
  status and the invoice is reconciled, all under the actor's own policies (a line
  or an invoice permits it only while a proposal of the invoice is approved), behind
  the freshness fence. The writes and the state change are one transaction.
  """
  use Ash.Resource.Change

  alias AshAgent.Mission.Person
  alias Harness.Exemplar.{Fence, Invoice}

  @impl true
  def change(changeset, _opts, context) do
    changeset
    |> AshStateMachine.transition_state(:applied)
    |> Person.require(Harness.Execution.Identity, context, "apply a proposal", fn changeset,
                                                                                  principal ->
      changeset
      |> Ash.Changeset.force_change_attribute(:decided_by, AshAgent.Digest.canonical(principal))
      |> Ash.Changeset.before_action(&apply_decisions(&1, context))
    end)
  end

  defp apply_decisions(changeset, context) do
    data = changeset.data

    if Fence.digest(data.invoice_id) != data.digest do
      Ash.Changeset.add_error(changeset,
        message: "the lines changed since the proposal was approved: nothing was applied"
      )
    else
      opts = [actor: context.actor]

      for line <- Fence.lines(data.invoice_id) do
        Ash.update!(line, %{}, [action: :apply_decision] ++ opts)
      end

      Invoice
      |> Ash.get!(data.invoice_id, authorize?: false)
      |> Ash.update!(%{}, [action: :mark_reconciled] ++ opts)

      changeset
    end
  end
end
