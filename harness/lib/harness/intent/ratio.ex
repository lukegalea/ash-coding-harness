defmodule Harness.Intent.Ratio do
  @moduledoc """
  The left-shift standing query over the intent surface.

  The denominator is **pinned to every tool call the model makes** (the
  design doc, `docs/design/2026-12-11-intent-record.md`): tool calls are
  the unit the journals already count, so the ratio is computable over
  every existing corpus. The numerator counts the intents resolved at a
  deterministic point at the tool-call-unit points (`apply_edit.route`
  with a mechanism; a `discretion.fallback` resolved by nothing). The
  surface's other points (`self_check.clause`, `edit_policy.note`) decide
  no tool call: they appear per-point, not in the overall sum.

      ratio = (intents resolved at a deterministic point) / (all tool calls)
  """

  alias Harness.Intent.Record

  @doc """
  The ratio over the intent surface `records` against a pinned denominator
  of `total_tool_calls`: per decision_point
  `%{deterministic: n, total: m, ratio: n / m}` and an overall
  `%{deterministic: n, total: m, ratio: n / m}` whose `total` is the
  pinned denominator.
  """
  @spec query([Record.t() | map()], pos_integer()) :: %{
          overall: %{deterministic: non_neg_integer(), total: pos_integer(), ratio: float()},
          decision_points: %{
            String.t() => %{
              deterministic: non_neg_integer(),
              total: non_neg_integer(),
              ratio: float() | nil
            }
          }
        }
  def query(records, total_tool_calls)
      when is_integer(total_tool_calls) and total_tool_calls > 0 do
    records = Enum.map(records, &as_record/1)

    per_point =
      records
      |> Enum.group_by(& &1.decision_point)
      |> Map.new(fn {point, rows} ->
        deterministic = count_resolved(rows)

        {point,
         %{
           deterministic: deterministic,
           total: length(rows),
           ratio: safe_ratio(deterministic, length(rows))
         }}
      end)

    tool_units =
      records
      |> Enum.filter(&(&1.decision_point in Record.tool_points()))

    deterministic = count_resolved(tool_units)

    %{
      overall: %{
        deterministic: deterministic,
        total: total_tool_calls,
        ratio: safe_ratio(deterministic, total_tool_calls)
      },
      decision_points: per_point
    }
  end

  # A decision is resolved when a deterministic point decided it: any row
  # that is not the discretion fallback — including a routed call that
  # then failed (a stale digest): the *route* was deterministic. Old
  # journals do not record a failed call's mechanism, so the test is the
  # decision point, not the mechanism's presence.
  defp count_resolved(rows),
    do: Enum.count(rows, &(&1.decision_point != "discretion.fallback"))

  defp safe_ratio(n, m) when m > 0, do: n / m
  defp safe_ratio(_n, _m), do: nil

  defp as_record(%Record{} = r), do: r
  defp as_record(%{} = line), do: Record.from_line(line)
end
