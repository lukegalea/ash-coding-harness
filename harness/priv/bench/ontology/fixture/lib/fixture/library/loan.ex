defmodule Fixture.Library.Loan do
  @moduledoc "One loan of one tool to one member. Projected from one landed row of stream `loans`."
  use Fixture.Resource,
    domain: Fixture.Library,
    ownership: :organization_owned,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("loans")
    repo(Fixture.Repo)

    references do
      reference(:tool, on_delete: :restrict)
    end
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:loan_ref, :string, allow_nil?: false, public?: true)
    attribute(:member_code, :string, allow_nil?: false, public?: true)
    attribute(:loaned_on, :date, allow_nil?: false, public?: true)
    attribute(:due_on, :date, allow_nil?: false, public?: true)
    attribute(:returned_on, :date, public?: true)
    attribute(:fee, :decimal, allow_nil?: false, public?: true)

    attribute(:origins, {:array, :map},
      allow_nil?: false,
      default: [],
      public?: true,
      description: "The landed rows this row was projected from, in `AshMdm.OriginRef` keys."
    )
  end

  identities do
    identity(:loan_ref, [:loan_ref])
  end

  relationships do
    belongs_to(:tool, Fixture.Library.Tool, allow_nil?: false, public?: true)
  end

  actions do
    defaults([:read])

    create :project do
      primary?(true)

      accept([
        :loan_ref,
        :member_code,
        :loaned_on,
        :due_on,
        :returned_on,
        :fee,
        :tool_id,
        :origins
      ])
    end
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)
    action(:project, kind: :edit, destructive?: false, open_world?: false, intent: :execute)
  end
end
