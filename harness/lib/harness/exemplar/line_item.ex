defmodule Harness.Exemplar.LineItem do
  @moduledoc """
  One line of an invoice. The agent proposes a decision for it
  (`propose_approve`, `propose_reject`); nothing it does changes `status`. The
  decision takes effect only when a person approves the invoice's proposal and
  `apply_decision` runs under it.

  Policies: proposing needs an owner, a `pending` line on an `open` invoice
  (never a held one), and no proposal that has left draft (the fence: a
  submitted proposal's lines no longer move). `last_run_id` is the run that
  last wrote the line, taken from the governed invocation's context, so a
  check can say what a run wrote without trusting its answer.
  """
  use Ash.Resource,
    domain: Harness.Exemplar.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAgent.Effects]

  postgres do
    table("exemplar_line_items")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute :position, :integer do
      allow_nil?(false)
      public?(true)
    end

    attribute :category, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :description, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :quantity, :integer do
      allow_nil?(false)
      public?(true)
    end

    attribute :unit_price_cents, :integer do
      allow_nil?(false)
      public?(true)
    end

    attribute :status, :atom do
      allow_nil?(false)
      public?(true)
      default(:pending)
      constraints(one_of: [:pending, :approved, :rejected])
    end

    attribute :proposed_decision, :atom do
      public?(true)
      constraints(one_of: [:approve, :reject])
    end

    attribute :explanation, :string do
      public?(true)
    end

    attribute :cited_clause, :string do
      public?(true)
    end

    attribute :last_run_id, :string do
      public?(true)
    end
  end

  calculations do
    calculate :amount_cents, :integer, expr(quantity * unit_price_cents) do
      public?(true)
    end
  end

  relationships do
    belongs_to :invoice, Harness.Exemplar.Invoice do
      allow_nil?(false)
      public?(true)
    end
  end

  actions do
    defaults([:read])

    create :seed do
      description("Seed a line item (dev support; no actor may call it).")

      accept([
        :position,
        :category,
        :description,
        :quantity,
        :unit_price_cents,
        :invoice_id
      ])
    end

    update :propose_approve do
      description(
        "Propose approving this line item as billed. Takes effect only when a person approves the invoice's proposal."
      )

      accept([])
      require_atomic?(false)

      change(fn changeset, _ctx ->
        changeset
        |> Ash.Changeset.force_change_attributes(%{
          proposed_decision: :approve,
          explanation: nil,
          cited_clause: nil
        })
      end)

      change(Harness.Exemplar.Changes.StampRun)
    end

    update :propose_reject do
      description(
        "Propose rejecting this line item. Cite the contract clause it breaches (its ref, e.g. \"3.1\") and explain the breach with the billed and permitted figures."
      )

      accept([])
      require_atomic?(false)

      argument :cited_clause, :string do
        allow_nil?(false)
        description("The ref of the contract clause the line breaches, as the contract lists it.")
      end

      argument :explanation, :string do
        allow_nil?(false)

        description(
          "Why the line is rejected: name the clause, what the line billed and what the clause permits."
        )

        constraints(min_length: 20, max_length: 600)
      end

      change(Harness.Exemplar.Changes.RejectProposal)
      change(Harness.Exemplar.Changes.StampRun)
    end

    update :apply_decision do
      description("Make the proposed decision effective. Only an approved proposal permits it.")
      accept([])
      require_atomic?(false)

      change(fn changeset, _ctx ->
        case Ash.Changeset.get_attribute(changeset, :proposed_decision) do
          :approve -> Ash.Changeset.force_change_attribute(changeset, :status, :approved)
          :reject -> Ash.Changeset.force_change_attribute(changeset, :status, :rejected)
          nil -> Ash.Changeset.add_error(changeset, message: "the line has no proposed decision")
        end
      end)
    end
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)

    action(:propose_approve,
      kind: :edit,
      destructive?: false,
      idempotent?: true,
      open_world?: false,
      intent: :propose
    )

    action(:propose_reject,
      kind: :edit,
      destructive?: false,
      idempotent?: true,
      open_world?: false,
      intent: :propose
    )
  end

  policies do
    policy action_type(:read) do
      description("owners read line items")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end

    policy action([:propose_approve, :propose_reject]) do
      description(
        "an owner proposes on a pending line of an open invoice with no submitted proposal"
      )

      forbid_unless(actor_attribute_equals(:roles, ["owner"]))
      forbid_unless(expr(status == :pending))
      forbid_unless(expr(invoice.status == :open))
      forbid_if(expr(exists(invoice.proposals, state != :draft)))
      authorize_if(always())
    end

    policy action(:apply_decision) do
      description("a decision becomes effective only under an approved proposal, by an owner")
      forbid_unless(actor_attribute_equals(:roles, ["owner"]))
      forbid_unless(expr(status == :pending))
      authorize_if(expr(exists(invoice.proposals, state == :approved)))
    end
  end
end
