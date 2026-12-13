# Check for h7-seq-owner: the intent record's per-run sequence counter must outlive the process that first used it.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

alias Harness.Intent.Record

row = fn run_id ->
  %{
    "run_id" => run_id,
    "tool" => "apply_edit",
    "args" => "{}",
    "result" => Jason.encode!(%{"ok" => true, "result" => %{"mechanism" => "text"}}),
    "exit_code" => 0
  }
end

seq = fn run_id -> Record.from_tool_call(row.(run_id)).seq end

# Whatever state the VM booted with, start from "no counter exists yet": the first caller is then a short-lived process.
for t <- :ets.all(), is_atom(t), String.contains?(Atom.to_string(t), "intent_seq") do
  try do
    :ets.delete(t)
  rescue
    _ -> :ok
  end
end

run = "h7-#{System.unique_integer([:positive])}"
other = "h7-other-#{System.unique_integer([:positive])}"

first = Task.async(fn -> seq.(run) end) |> Task.await()
second = seq.(run)
third = Task.async(fn -> seq.(run) end) |> Task.await()
fresh_other = Task.async(fn -> seq.(other) end) |> Task.await()
back = seq.(run)

# Many short-lived callers, all first: the counter must neither restart nor skip.
burst_run = "h7-burst-#{System.unique_integer([:positive])}"

for t <- :ets.all(), is_atom(t), String.contains?(Atom.to_string(t), "intent_seq") do
  try do
    :ets.delete(t)
  rescue
    _ -> :ok
  end
end

burst =
  1..30
  |> Enum.map(fn _ -> Task.async(fn -> seq.(burst_run) end) end)
  |> Task.await_many()
  |> Enum.sort()

after_burst = seq.(burst_run)

Check2.report("h7-seq-owner", [
  {"the first record of a run is 1", fn -> first == 1 end},
  {"the next record, from another process after the first one ended, is 2 (got #{inspect(second)})", fn -> second == 2 end},
  {"and a third, from a short-lived process, is 3 (got #{inspect(third)})", fn -> third == 3 end},
  {"another run's counter starts at 1 and does not disturb the first (got #{inspect(fresh_other)})", fn -> fresh_other == 1 end},
  {"the first run's counter is intact afterwards (got #{inspect(back)})", fn -> back == 4 end},
  {"30 concurrent short-lived first callers get exactly 1..30 (got #{inspect(burst)})", fn -> burst == Enum.to_list(1..30) end},
  {"and the next one after they have all exited is 31 (got #{inspect(after_burst)})", fn -> after_burst == 31 end}
])
