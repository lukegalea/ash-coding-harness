defmodule Harness.Mission.Fanout do
  @moduledoc """
  Script-level fan-out over child missions (Direction v2, delegation option A: a driver
  owns the spawn, this module owns the aggregation; `docs/design/direction-v2-remainder.md`).

  A driver defines and starts N child missions — subsets of a parent mission's criteria,
  each approved over its own digest — and polls each run to a settled state the way
  `Harness.Exemplar.Runner` awaits one. Whatever the driver holds once the children settle
  (one child map per run), it hands to `aggregate/1`, which folds the children's verdicts
  into one parent verdict with the vendor's own lattice (`AshAgent.Mission.Verdict.fold/1`):
  each child is one entry, its key the entry's id, so `not_met` beats `insufficient` beats
  `review` beats `met`; `attested` counts as `met`; a verdict the vocabulary does not know —
  or no verdict at all, a child still waiting — reads `insufficient` (unknown never passes);
  and no children at all is `insufficient`, never `met`.

  Pure over its arguments: no database, no clock, no process state. A driver that dies
  between polling and aggregating loses nothing a re-run cannot read back from the rows.
  """

  @terminal ~w(completed failed cancelled)a

  @doc """
  Whether a run is one a driver can aggregate: terminal, or parked on something that is not
  the engine's own progress. A run `waiting` on `:tools` is mid-step (its tool calls'
  invocations are still being worked) and will move without anyone; waiting on a person, an
  approval or a budget it will not.
  """
  @spec settled?(term(), term()) :: boolean()
  def settled?(status, _blocked_on) when status in @terminal, do: true
  def settled?(:waiting, blocked_on), do: blocked_on != :tools
  def settled?(_other, _blocked_on), do: false

  @doc """
  The parent's verdict over settled children. Each child is `%{key: String.t(),
  status: term(), blocked_on: term(), verdict: map() | nil}` — the run's recorded verdict as
  `AshAgent.Run` keeps it, or nil when it has none. Children are echoed in the
  result in the order given, their verdict normalised to the lattice's string.
  """
  @spec aggregate([%{required(:key) => String.t(), optional(term()) => term()}]) :: %{
          String.t() => term()
        }
  def aggregate(children) when is_list(children) do
    rows = Enum.map(children, &child_row/1)
    entries = Enum.map(rows, &%{"id" => &1["key"], "verdict" => &1["verdict"]})

    %{
      "verdict" => AshAgent.Mission.Verdict.fold(entries),
      "children" => rows,
      "counts" => %{
        "total" => length(rows),
        "passing" => Enum.count(rows, &AshAgent.Mission.Verdict.passing?(&1["verdict"]))
      }
    }
  end

  defp child_row(%{key: key} = child) do
    %{
      "key" => key,
      "status" => child |> Map.get(:status) |> to_string(),
      "verdict" => verdict_of(child),
      "settled" => settled?(Map.get(child, :status), Map.get(child, :blocked_on))
    }
  end

  @doc false
  def verdict_of(%{verdict: %{"verdict" => verdict}}),
    do: AshAgent.Mission.Verdict.normal(verdict)

  def verdict_of(_none), do: "insufficient"
end
