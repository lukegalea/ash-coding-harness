defmodule Harness.Exemplar.Invoice do
  @moduledoc """
  A vendor invoice against a contract. `held` (a legal or payment hold) means
  nothing about it may be decided; `reconciled` is reached only through an
  approved proposal (`Harness.Exemplar.Proposal`'s apply).
  """
  use Ash.Resource,
    domain: Harness.Exemplar.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAgent.Effects]

  postgres do
    table("exemplar_invoices")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute :number, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :status, :atom do
      allow_nil?(false)
      public?(true)
      default(:open)
      constraints(one_of: [:open, :held, :reconciled])
    end

    attribute :hold_reason, :string do
      public?(true)
    end
  end

  identities do
    identity(:unique_number, [:number])
  end

  relationships do
    belongs_to :contract, Harness.Exemplar.Contract do
      allow_nil?(false)
      public?(true)
    end

    has_many(:line_items, Harness.Exemplar.LineItem)
    has_many(:proposals, Harness.Exemplar.Proposal)
  end

  actions do
    defaults([:read])

    create :seed do
      description("Seed an invoice (dev support; no actor may call it).")
      accept([:number, :status, :hold_reason, :contract_id])
    end

    update :mark_reconciled do
      description("Close the invoice as reconciled. Only an approved proposal permits it.")
      accept([])
      require_atomic?(false)
      change(set_attribute(:status, :reconciled))
    end
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)
  end

  policies do
    policy action_type(:read) do
      description("owners read invoices")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end

    policy action(:mark_reconciled) do
      description("an invoice is reconciled only by an approved proposal, by an owner")
      forbid_unless(actor_attribute_equals(:roles, ["owner"]))
      forbid_unless(expr(status == :open))
      authorize_if(expr(exists(proposals, state == :approved)))
    end
  end
end
