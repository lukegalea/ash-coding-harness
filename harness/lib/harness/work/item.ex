defmodule Harness.Work.Item do
  @moduledoc """
  One piece of backlog, whatever system it was first written in.

  An Item is the golden record of the work-item sync: the one thing that a
  Plane issue, a Linear issue and a Jira issue can each be a view of. The
  attributes here are the values held; what each source has said about them
  are `Harness.Work.Assertion` rows, folded into a view by `Harness.Work.Fold`.

  ## Who owns what

  The design rule is survivorship per attribute, declared as data in
  `Harness.Work.Policy`: a person's title and description beat any import,
  and the harness owns `state` and `owner` (its statements outrank every
  source's). Nothing here enforces that; the fold does, when a caller
  materialises a view onto the item.

  ## State

  `state` is a small canonical set (`Harness.Work.States`). Each source's
  workflow maps onto it through a decode table with a declared default, so
  "In Review", "In Progress" and "Peer review" can all mean `:review`.
  """

  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  postgres do
    table("work_items")
    repo(Harness.Repo)

    custom_indexes do
      index([:state])
      index([:parent_id])
    end
  end

  attributes do
    uuid_primary_key(:id)

    attribute(:kind, :atom,
      allow_nil?: false,
      public?: true,
      constraints: [one_of: Harness.Work.States.kinds()]
    )

    # The held values. A title is required: an item that no source has titled
    # is not yet an item.
    attribute(:title, :string, allow_nil?: false, public?: true)
    attribute(:description, :string, public?: true)

    attribute(:state, :atom,
      allow_nil?: false,
      default: :open,
      public?: true,
      constraints: [one_of: Harness.Work.States.all()]
    )

    # Who is working it. Free-form on purpose: a person's id in the system
    # they live in, or `harness` when a run holds it.
    attribute(:owner, :string, public?: true)

    attribute(:parent_id, :uuid, public?: true)

    # The Drive run working this item, when one is. The harness owns this
    # link and no source's statement can move it.
    attribute(:regarding_id, :uuid, public?: true)

    create_timestamp(:inserted_at, public?: true)
    update_timestamp(:updated_at, public?: true)
  end

  actions do
    defaults([:read])

    # Only for an item a landing race opened and lost: its reference went to
    # another item, and this one was never seen by any source.
    destroy(:discard)

    create :open do
      accept([:kind, :title, :description, :state, :owner, :parent_id])
    end

    # The only write path for held values: the fold's decision, applied.
    # There is no generic update on purpose, so nothing bypasses the
    # assertions and writes a held value a source would win back.
    update :apply_view do
      accept([:title, :description, :state, :owner, :kind])
    end

    update :regard do
      accept([:regarding_id])
    end
  end
end
