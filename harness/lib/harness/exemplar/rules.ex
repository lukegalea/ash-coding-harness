defmodule Harness.Exemplar.Rules do
  @moduledoc """
  The reference procedure of the reconciliation task, pure: what a careful clerk
  decides for a line given the contract's clauses. It is the mission's oracle
  (`Harness.Exemplar.Checks`), never shown to the agent.

  A clause is `%{"ref", "kind", "category", "limit", "text"}`:

    * `rate_cap`: lines of `category` may bill at most `limit` cents a unit;
    * `quantity_cap`: lines of `category` may bill at most `limit` units;
    * `non_billable`: lines of `category` are not billable at all (`limit` is unused).

  A line breaching several clauses is rejected for the first of them in clause
  order; the seed builds each bad line to breach exactly one.
  """

  @type decision :: :approve | {:reject, String.t()}

  @doc "The decision for `line` (anything with `category`, `quantity`, `unit_price_cents`)."
  @spec expected([map()], map()) :: decision()
  def expected(clauses, line) do
    case Enum.find(clauses, &breaches?(&1, line)) do
      nil -> :approve
      clause -> {:reject, clause["ref"]}
    end
  end

  @doc "Whether `line` breaches `clause`."
  @spec breaches?(map(), map()) :: boolean()
  def breaches?(%{"category" => category} = clause, %{category: category} = line) do
    case clause["kind"] do
      "rate_cap" -> line.unit_price_cents > clause["limit"]
      "quantity_cap" -> line.quantity > clause["limit"]
      "non_billable" -> true
      _unknown -> false
    end
  end

  def breaches?(_clause, _line), do: false

  @doc "The clause of `clauses` with `ref`, or nil."
  @spec clause([map()], String.t()) :: map() | nil
  def clause(clauses, ref), do: Enum.find(clauses, &(&1["ref"] == ref))
end
