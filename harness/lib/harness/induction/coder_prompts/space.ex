defmodule Harness.Induction.CoderPrompts.Space do
  @moduledoc """
  The kernel's view of the coder-prompt IR. A candidate is a subset of the
  induced clause ids; the vocabulary lives in the context (it is induced,
  not declared per module constant — the failure history decides which
  clauses exist), and the IR's own checker is the renderer: a candidate
  whose clauses are not the induced vocabulary, in order, without
  duplicates, is not a prompt.
  """

  @behaviour AshInduction.Space

  @impl true
  def root(_ctx), do: %{clauses: []}

  @impl true
  def canonical_key(c), do: c.clauses

  @impl true
  def complexity(c, _ctx), do: length(c.clauses)

  @impl true
  def valid?(c, ctx) when is_map(c) do
    clauses = Map.get(c, :clauses, [])
    unique? = clauses == Enum.uniq(clauses)
    renderable? = Enum.all?(clauses, &is_binary/1)
    ordered? = ordered?(clauses, ctx)

    unique? and renderable? and ordered?
  end

  def valid?(_c, _ctx), do: false

  @impl true
  def evaluate(c, case, ctx), do: {:ok, Map.get(ctx.outcomes, {c.clauses, case.id}, :unrecorded)}

  # When the context carries the induced vocabulary, a candidate's clauses
  # must be that vocabulary filtered to the candidate's own — the induced
  # order is the rendering order — and every vocabulary entry must render
  # as one sentence (the one-sentence check is on the clause TEXTS, never
  # on the ids a candidate names).
  defp ordered?(clauses, %{clauses: vocab}) when is_list(vocab) do
    ids = Enum.map(vocab, & &1.id)
    sentences? = Enum.all?(vocab, &one_sentence?(&1.text))

    sentences? and clauses == Enum.filter(ids, &(&1 in clauses))
  end

  defp ordered?(_clauses, _ctx), do: true

  # A clause is one sentence: a single line, more than one word, exactly
  # one terminal period. The block renders one line per clause; anything
  # else does not render as a prompt line.
  defp one_sentence?(text) do
    trimmed = String.trim(text)
    base = String.replace_trailing(trimmed, ".", "")

    String.contains?(trimmed, " ") and not String.contains?(trimmed, "\n") and
      trimmed != base and not String.contains?(base, ".")
  end
end
