defmodule Fixture.Library.Tool do
  @moduledoc """
  A tool the library lends. Projected from one landed row of stream `tools`.

  `service_note` is deliberately not public: a read tool cannot filter, sort or
  aggregate on it, which the read-path tests rely on.
  """
  use Fixture.Resource,
    domain: Fixture.Library,
    ownership: :organization_owned,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("tools")
    repo(Fixture.Repo)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:code, :string, allow_nil?: false, public?: true)
    attribute(:name, :string, allow_nil?: false, public?: true)
    attribute(:category, :string, allow_nil?: false, public?: true)
    attribute(:branch_code, :string, allow_nil?: false, public?: true)
    attribute(:acquired_on, :date, allow_nil?: false, public?: true)
    attribute(:replacement_value, :decimal, allow_nil?: false, public?: true)
    attribute(:service_note, :string)

    attribute(:origins, {:array, :map},
      allow_nil?: false,
      default: [],
      public?: true,
      description: "The landed rows this row was projected from, in `AshMdm.OriginRef` keys."
    )
  end

  identities do
    identity(:code, [:code])
  end

  relationships do
    has_many(:loans, Fixture.Library.Loan, public?: true)
  end

  actions do
    defaults([:read])

    create :project do
      primary?(true)

      accept([
        :code,
        :name,
        :category,
        :branch_code,
        :acquired_on,
        :replacement_value,
        :service_note,
        :origins
      ])
    end
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)
    action(:project, kind: :edit, destructive?: false, open_world?: false, intent: :execute)
  end
end
