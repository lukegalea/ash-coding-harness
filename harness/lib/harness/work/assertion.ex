defmodule Harness.Work.Assertion do
  @moduledoc """
  One statement that an attribute of a `Harness.Work.Item` has a value,
  with its origin. Built by ash_mdm's `:attribute_assertion` macro.

  Rows are append-only: a correction is a new statement, a withdrawal is a
  retraction, and identical content is one row, so a retried landing writes
  nothing. `observed_at` is when the origin said it, never when it was read.

  ## The host's gate

  The macro ships no read policy and no foreign key to the golden, so this
  module scopes its one read to a single Item: `for_item` refuses unless the
  Item exists, and nothing here lists assertions across items. When Items
  gain policies of their own, that is where the gate extends.
  """

  use Ash.Resource,
    domain: Harness.Domain,
    data_layer: AshPostgres.DataLayer

  use AshMdm.Resources, {:attribute_assertion, repo: Harness.Repo, table: "work_assertions"}

  @golden "Harness.Work.Item"

  @doc "The `golden_resource` name every work assertion carries."
  def golden, do: @golden

  actions do
    read :for_item do
      argument(:item_id, :uuid, allow_nil?: false)

      filter(expr(golden_resource == "Harness.Work.Item" and golden_id == ^arg(:item_id)))

      prepare(Harness.Work.Assertion.Gate)
    end
  end
end

defmodule Harness.Work.Assertion.Gate do
  @moduledoc false
  use Ash.Resource.Preparation

  @impl true
  def prepare(query, _opts, _context) do
    Ash.Query.before_action(query, fn query ->
      item_id = Ash.Query.get_argument(query, :item_id)

      case Ash.get(Harness.Work.Item, item_id, domain: Harness.Domain, authorize?: false) do
        {:ok, _item} -> query
        {:error, error} -> Ash.Query.add_error(query, error)
      end
    end)
  end
end
