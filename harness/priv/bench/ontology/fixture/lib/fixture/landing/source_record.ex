defmodule Fixture.Landing.SourceRecord do
  @moduledoc """
  One landed source row: what a source sent, under the source's own key.

  A row is identified by `(source, stream, external_id, region)`, and `source_key` writes
  that identity as one string, `source=<s>;stream=<t>;external_id=<e>;region=<r>`. A
  modelled row cites the landed rows it was projected from by that string
  (`origins`, in `AshMdm.OriginRef` keys), so a citation can be checked against the
  source without reading the model.
  """
  use Fixture.Resource,
    domain: Fixture.Landing,
    ownership: :organization_owned,
    lifecycle?: false,
    audit?: false,
    archival?: false

  postgres do
    table("source_records")
    repo(Fixture.Repo)
  end

  attributes do
    uuid_primary_key(:id)
    attribute(:source, :string, allow_nil?: false, public?: true)
    attribute(:stream, :string, allow_nil?: false, public?: true)
    attribute(:external_id, :string, allow_nil?: false, public?: true)
    attribute(:region, :string, allow_nil?: false, public?: true)
    attribute(:payload, :map, allow_nil?: false, default: %{}, public?: true)
    create_timestamp(:landed_at, public?: true)
  end

  identities do
    identity(:source_identity, [:source, :stream, :external_id, :region])
  end

  calculations do
    calculate(
      :source_key,
      :string,
      expr(
        "source=" <>
          source <>
          ";stream=" <> stream <> ";external_id=" <> external_id <> ";region=" <> region
      ),
      public?: true
    )
  end

  actions do
    defaults([:read])

    create :land do
      primary?(true)
      accept([:source, :stream, :external_id, :region, :payload])
    end
  end

  effects do
    action(:read, kind: :read, read_only?: true, open_world?: false, intent: :inspect)
    action(:land, kind: :edit, destructive?: false, open_world?: false, intent: :execute)
  end
end
