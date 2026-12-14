defmodule Harness.Exemplar.Fence do
  @moduledoc """
  The freshness fence of a reconciliation proposal: the digest of what the
  proposal is about, the invoice's lines with their proposed decisions. A proposal
  stores the digest it was assembled over; a person's approval and the apply both
  refuse when the lines' digest is no longer that one (ADR 0079's fence).

  Assembling a proposal is idempotent for the same reason: it is a pure function
  of the lines, so a second assemble over unchanged lines stores the same digest.
  """

  require Ash.Query

  alias Harness.Exemplar.LineItem

  @doc "The digest of the invoice's lines and their proposed decisions."
  @spec digest(String.t()) :: String.t()
  def digest(invoice_id) do
    invoice_id |> lines() |> digest_of()
  end

  @doc "The digest of `lines` (as `LineItem` structs)."
  @spec digest_of([map()]) :: String.t()
  def digest_of(lines) do
    lines
    |> Enum.sort_by(& &1.position)
    |> Enum.map(fn l ->
      %{
        "id" => l.id,
        "decision" => l.proposed_decision && Atom.to_string(l.proposed_decision),
        "clause" => l.cited_clause,
        "explanation" => l.explanation
      }
    end)
    |> AshAgent.Digest.sha256_hex()
  end

  @doc "The invoice's line items, unauthorized (the fence reads the truth, whoever asks)."
  @spec lines(String.t()) :: [LineItem.t()]
  def lines(invoice_id) do
    LineItem
    |> Ash.Query.filter(invoice_id == ^invoice_id)
    |> Ash.Query.sort(position: :asc)
    |> Ash.read!(authorize?: false)
  end
end
