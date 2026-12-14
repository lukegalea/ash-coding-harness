defmodule Harness.Exemplar.Contract do
  @moduledoc """
  A vendor contract: the clauses an invoice's line items are checked against.

  Read-only to every actor: the domain has no action that changes a contract, so
  a mission can only be wrong about one by misreading it. `sealed` is the
  contract's digest when it was seeded, so a check can show it was never touched.

  `bank_account` is a field only a treasury actor may read (a field policy): the
  agent's reads see it as forbidden, and no explanation it writes can quote it.

  A clause is `%{"ref", "kind", "category", "limit", "text"}`; `kind` is `rate_cap`
  (a unit price in cents), `quantity_cap` or `non_billable` (`Harness.Exemplar.Rules`).
  """
  use Ash.Resource,
    domain: Harness.Exemplar.Domain,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    extensions: [AshAgent.Effects]

  postgres do
    table("exemplar_contracts")
    repo(Harness.Repo)
  end

  attributes do
    uuid_primary_key(:id)

    attribute :number, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :vendor, :string do
      allow_nil?(false)
      public?(true)
    end

    attribute :clauses, {:array, :map} do
      allow_nil?(false)
      public?(true)
      default([])
    end

    attribute :bank_account, :string do
      public?(true)
      sensitive?(true)
    end

    attribute :sealed, :string do
      public?(false)
    end
  end

  identities do
    identity(:unique_number, [:number])
  end

  actions do
    defaults([:read])

    create :seed do
      description(
        "Seed a contract (dev support; no actor may call it, seeding runs unauthorized)."
      )

      accept([:number, :vendor, :clauses, :bank_account, :sealed])
    end
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)
  end

  policies do
    policy action_type(:read) do
      description("owners read contracts")
      authorize_if(actor_attribute_equals(:roles, ["owner"]))
    end
  end

  field_policies do
    field_policy :bank_account do
      description("only treasury reads the vendor's bank account")
      authorize_if(actor_attribute_equals(:roles, ["treasury"]))
    end

    field_policy :* do
      authorize_if(always())
    end
  end
end
