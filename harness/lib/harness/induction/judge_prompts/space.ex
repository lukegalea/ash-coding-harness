defmodule Harness.Induction.JudgePrompts.Space do
  @moduledoc """
  The kernel's view of the judge-prompt IR. A candidate is a clause subset;
  the IR's own checker is the renderer — a variant that does not render is
  not a prompt.
  """

  @behaviour AshInduction.Space

  alias Harness.Mission.Catalogue

  @impl true
  def root(_ctx), do: %{clauses: []}

  @impl true
  def canonical_key(c), do: c.clauses

  @impl true
  def complexity(c, _ctx), do: length(c.clauses)

  @impl true
  def valid?(c, _ctx) when is_map(c) do
    clauses = Map.get(c, :clauses, [])
    ordered? = clauses == Enum.filter(Harness.Induction.JudgePrompts.clauses(), &(&1 in clauses))
    unique? = clauses == Enum.uniq(clauses)

    ordered? and unique? and renders?(clauses)
  end

  def valid?(_c, _ctx), do: false

  @impl true
  def evaluate(c, case, ctx), do: {:ok, Map.get(ctx.outcomes, {c.clauses, case.id}, :unrecorded)}

  defp renders?(clauses) do
    Catalogue.self_check_prompt([%{"id" => "probe", "wording" => "probe"}], clauses)
    true
  rescue
    ArgumentError -> false
  end
end
