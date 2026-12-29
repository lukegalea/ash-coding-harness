defmodule Harness.Work.Policy do
  @moduledoc """
  Who wins when two sources disagree about an item, declared as data.

  This is the survivorship policy `AshMdm.Assertions.fold/3` folds under.
  The design rule it encodes:

    * **People own title and description, in the system they edit.** These
      take the `non_null` default, under which a person's statement sorts
      first. Short of a person, the value already held stands, and a source
      corrects only itself.
    * **The harness owns state, owner and kind.** These take `source_rank`
      with the harness ranked before every source, so a run's claim or
      completion is never undone by a stale import.

  `"harness"` is the one source the harness speaks with, on every
  attribute it owns.
  """

  @harness "harness"

  @owned_by_harness ["state", "owner", "kind"]

  def harness_source, do: @harness

  @doc "Attributes whose value a person's edit outranks any import."
  def person_owned, do: ["title", "description"]

  @doc "Attributes the harness's statements win, whatever a source says."
  def harness_owned, do: @owned_by_harness

  @doc """
  The policy for a deployment whose sources are `providers` (their names
  as `source` strings). A source not in the list still folds; it ranks
  after every named one.
  """
  @spec new([String.t()]) :: map()
  def new(providers) when is_list(providers) do
    %{
      "default" => "non_null",
      "attributes" => Map.new(@owned_by_harness, &{&1, %{"strategy" => "source_rank"}}),
      "source_rank" => [@harness | Enum.map(providers, &to_string/1)]
    }
  end
end
