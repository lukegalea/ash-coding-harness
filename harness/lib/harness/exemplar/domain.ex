defmodule Harness.Exemplar.Domain do
  @moduledoc """
  The business exemplar's domain: invoice reconciliation, a small non-coding Ash
  domain a goal-bound mission works in (`docs/design/2026-12-12-business-exemplar.md`).

  Four resources with real policies: a `Contract` (the clauses an invoice is
  checked against), an `Invoice`, its `LineItem`s, and the `Proposal` an agent's
  work becomes. Dev and test support only: the coder agent's toolset never names
  it, and the data is generated (`Harness.Exemplar.Seed`), never a customer's.
  """
  use Ash.Domain

  resources do
    resource(Harness.Exemplar.Contract)
    resource(Harness.Exemplar.Invoice)
    resource(Harness.Exemplar.LineItem)
    resource(Harness.Exemplar.Proposal)
  end
end
