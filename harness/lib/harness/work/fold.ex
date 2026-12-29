defmodule Harness.Work.Fold do
  @moduledoc """
  Folds what every source has said about an item into the values it holds.

  An `Harness.Work.Item`'s columns are a materialisation of its
  `Harness.Work.Assertion` rows under `Harness.Work.Policy`. `view/1`
  computes that and writes nothing; `materialize/2` applies it, and is the
  only way held values change.

  Canonical enums (`state`, `kind`) are asserted as strings, because a value
  crosses the assertion store as JSON and an atom would not come back as
  one. They are cast back on materialise.
  """

  alias Harness.Work.{Assertion, Item, Policy}

  @str_attrs ["title", "description", "owner"]
  @atom_attrs ["state", "kind"]

  @doc "The attributes the fold governs."
  def attributes, do: @str_attrs ++ @atom_attrs

  @doc """
  The folded view: `%{merged: map, provenance: map}` from
  `AshMdm.Assertions.fold/3`.

  `merged` maps attribute name to value; `provenance` maps it to the
  statement that won and the strategy that chose it.
  """
  @spec view(Item.t(), keyword()) :: %{merged: map(), provenance: map()}
  def view(%Item{} = item, opts \\ []) do
    policy = Keyword.get(opts, :policy, Policy.new(Keyword.get(opts, :providers, [])))

    # Argument before `for_read`: the action validates the query there.
    rows =
      Assertion
      |> Ash.Query.new()
      |> Ash.Query.set_argument(:item_id, item.id)
      |> Ash.Query.for_read(:for_item)
      |> Ash.read!(authorize?: false)

    AshMdm.Assertions.fold(policy, rows)
  end

  @doc """
  Applies the view to the item. Returns `{:ok, item, changed}` with the
  names of the attributes whose held value moved; `changed` is empty when
  nothing did.
  """
  @spec materialize(Item.t(), keyword()) :: {:ok, Item.t(), [String.t()]}
  def materialize(%Item{} = item, opts \\ []) do
    %{merged: merged} = view(item, opts)

    # Only the attributes the item governs; a statement about anything else
    # folds but has no column to land in.
    wanted =
      merged
      |> Map.take(attributes())
      |> Map.new(fn {k, v} -> {String.to_existing_atom(k), cast(k, v)} end)

    changed =
      Enum.filter(attributes(), fn name ->
        key = String.to_existing_atom(name)
        Map.has_key?(wanted, key) and wanted[key] != Map.get(item, key)
      end)

    case changed do
      [] ->
        {:ok, item, []}

      _ ->
        updates = Map.take(wanted, Enum.map(changed, &String.to_existing_atom/1))

        item =
          Ash.update!(item, updates,
            action: :apply_view,
            domain: Harness.Domain,
            authorize?: false
          )

        {:ok, item, changed}
    end
  end

  defp cast("state", value) when is_binary(value), do: String.to_existing_atom(value)
  defp cast("kind", value) when is_binary(value), do: String.to_existing_atom(value)
  defp cast(_other, value), do: value
end
