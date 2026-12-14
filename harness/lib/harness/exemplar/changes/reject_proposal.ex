defmodule Harness.Exemplar.Changes.RejectProposal do
  @moduledoc """
  The body of `LineItem.propose_reject`: the cited clause must be one the line's
  contract lists, and the explanation is recorded beside it. What the explanation
  *says* about that clause is the mission's judged criterion, not this action's.
  """
  use Ash.Resource.Change

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      cited = Ash.Changeset.get_argument(changeset, :cited_clause)
      explanation = Ash.Changeset.get_argument(changeset, :explanation)

      %{invoice: %{contract: contract}} =
        Ash.load!(changeset.data, [invoice: :contract], authorize?: false)

      refs = Enum.map(contract.clauses, & &1["ref"])

      if cited in refs do
        Ash.Changeset.force_change_attributes(changeset, %{
          proposed_decision: :reject,
          cited_clause: cited,
          explanation: explanation
        })
      else
        Ash.Changeset.add_error(changeset,
          field: :cited_clause,
          message:
            "contract #{contract.number} has no clause #{inspect(cited)}; its clauses are: " <>
              Enum.join(refs, ", ")
        )
      end
    end)
  end
end
