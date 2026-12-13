defmodule Harness.Induction.SuccessPatterns.Facts do
  @moduledoc """
  The journal facts of one run: the apply_edit
  mechanism tags and the touched files, projected from the journaled
  `tool_calls` rows through the Intent surface's own replay
  (`Harness.Intent.Record.from_tool_call/1`) — the same projection the S1
  ratio reads, so past corpora replay without a fire. Pure: the same rows
  yield the same facts, every time.

  Only DECIDED routes count: an ok `apply_edit.route` row carries the
  mechanism tag; a rejected or failed call decided nothing and enters
  neither the mechanism distribution nor the touched-file profile.
  """

  alias Harness.Intent.Record

  @type facts :: %{mechanisms: %{String.t() => non_neg_integer()}, files: [String.t()]}

  @doc """
  The apply_edit facts of one run's journaled tool_calls rows. The
  mechanism counts cover EVERY apply_edit call: an ok route's tag counts
  under the mechanism (`text`, `symbol`, ...); a call the route rejected or
  that errored (the contract violations that come back as tool errors —
  draw 5: 10 of 54 calls, 19%) counts as `rejected`, as does an
  `apply_edit_route:` discretion fallback (the model re-decided). That
  denominator is what makes the templates' distributions comparable to the
  live router bands (text 74-82%, symbol ~7% are shares of ALL calls, not
  of the decided ones). Files: the paths the OK routes edited.
  """
  @spec of([map()]) :: facts()
  def of(rows) when is_list(rows) do
    records =
      rows
      |> Enum.map(&Record.from_tool_call/1)
      |> Enum.reject(&is_nil/1)

    mechanisms =
      records
      |> Enum.map(&mechanism_tag/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.frequencies()

    files =
      records
      |> Enum.filter(&(&1.decision_point == "apply_edit.route" and &1.outcome == :ok))
      |> Enum.map(& &1.subject)
      |> Enum.filter(&is_binary/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    %{mechanisms: mechanisms, files: files}
  end

  # The denominator is every apply_edit call: a decided route's tag, an ok
  # route without a tag (`unset`), and a call the route declined or that
  # errored (`rejected` — the contract violations that come back as tool
  # errors, and the `apply_edit_route:` fallbacks the model re-decided).
  defp mechanism_tag(%Record{decision_point: "apply_edit.route", outcome: :ok, mechanism: m}) do
    if is_binary(m) and m != "", do: m, else: "unset"
  end

  defp mechanism_tag(%Record{decision_point: point, mechanism: nil})
       when point in ["apply_edit.route", "discretion.fallback"] do
    "rejected"
  end

  defp mechanism_tag(_record), do: nil
end
