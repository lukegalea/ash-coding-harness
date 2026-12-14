defmodule Harness.Exemplar.Changes.Assemble do
  @moduledoc """
  The body of `Proposal.assemble`: the digest and counts over the invoice's lines
  as they stand, refusing a line with no proposed decision, and an invoice that is
  not open. The summary is the agent's own words; everything else is computed.
  """
  use Ash.Resource.Change

  alias Harness.Exemplar.{Fence, Invoice}

  @impl true
  def change(changeset, _opts, _context) do
    Ash.Changeset.before_action(changeset, fn changeset ->
      invoice_id = Ash.Changeset.get_attribute(changeset, :invoice_id)
      lines = Fence.lines(invoice_id)
      invoice = Ash.get!(Invoice, invoice_id, authorize?: false)
      undecided = for l <- lines, is_nil(l.proposed_decision), do: l.position

      cond do
        invoice.status != :open ->
          Ash.Changeset.add_error(changeset,
            field: :invoice_id,
            message:
              "invoice #{invoice.number} is #{invoice.status}: nothing may be proposed for it"
          )

        lines == [] ->
          Ash.Changeset.add_error(changeset,
            field: :invoice_id,
            message: "the invoice has no lines"
          )

        undecided != [] ->
          Ash.Changeset.add_error(changeset,
            field: :invoice_id,
            message:
              "line(s) #{Enum.join(undecided, ", ")} have no proposed decision yet: propose one for every line first"
          )

        true ->
          Ash.Changeset.force_change_attributes(changeset, %{
            digest: Fence.digest_of(lines),
            approve_count: Enum.count(lines, &(&1.proposed_decision == :approve)),
            reject_count: Enum.count(lines, &(&1.proposed_decision == :reject))
          })
      end
    end)
  end
end
