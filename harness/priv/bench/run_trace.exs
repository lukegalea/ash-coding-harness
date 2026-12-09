# Attribution trace (plan A2.4): journal of one bench run.
#
#   mix run priv/bench/run_trace.exs <run_key>
#
# Prints the run's counters, each journaled Step in seq order (role, tool
# names, result head), and the run's Invocations (target/status/class).
#
# Schema note (honest limit): neither Steps nor Invocations carry
# execution-window timestamps, so per-model-call and per-tool durations
# cannot be replayed from the journal. B0's overhead attribution therefore
# uses run counters (wall_ms / step_count / model_calls / tool_call_count)
# plus per-target invocation counts, and the A/B report states the limit.

require Ash.Query

alias Harness.Execution

[run_key] = System.argv()

runs =
  Execution.Run
  |> Ash.Query.filter(run_key: run_key)
  |> Ash.read!(actor: %{id: "owner", type: :person, roles: ["owner"]})

run = List.first(runs) || raise "no run with run_key #{run_key}"

IO.puts("RUN #{run.run_key} status=#{run.status} model_calls=#{run.model_calls} " <>
         "steps=#{run.step_count} tool_calls=#{run.tool_call_count} " <>
         "tokens=#{run.budget_spent} repairs=#{Map.get(run, :repair_count)}")

steps =
  Execution.Step
  |> Ash.Query.filter(run_id: run.id)
  |> Ash.read!(actor: %{id: "owner", type: :person, roles: ["owner"]})
  |> Enum.sort_by(& &1.seq)

for s <- steps do
  tools =
    (s.tool_calls || [])
    |> Enum.map_join(",", fn tc -> Map.get(tc, "name") || Map.get(tc, :name) || "?" end)

  head =
    (s.parts || [])
    |> case do
      [] ->
        ""

      [first | _] ->
        first
        |> inspect(limit: 8, printable_limit: 200, cut: :ellipsis)
        |> String.slice(0, 200)
    end

  IO.puts("STEP #{String.pad_leading(to_string(s.seq), 3)} #{s.role} #{tools} #{head}")
end

invocations =
  Execution.Invocation
  |> Ash.Query.filter(run_id: run.id)
  |> Ash.read!(actor: %{id: "owner", type: :person, roles: ["owner"]})

IO.puts("")

for inv <- invocations do
  IO.puts("INVOC #{inv.target} status=#{inv.status} class=#{inspect(Map.get(inv, :failure_class))} " <>
            "err=#{inspect(Map.get(inv, :error_code))}")
end

IO.puts("")

by_target =
  Enum.frequencies_by(invocations, & &1.target)

IO.puts("TOOLTIME na (no timestamps in journal); invocations by target: #{inspect(by_target)}")
