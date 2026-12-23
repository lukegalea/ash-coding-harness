defmodule Harness.Loop.DeadEnd do
  @moduledoc """
  A dead end: the run keeps trying and the same thing keeps coming back.

  `AshAgent.Loop.Guards` count a call by its name and arguments (`loop_repeat`, `rerun_failing`)
  or by its class (`no_progress_reading`). A model that changes one argument on every call, or
  calls a tool outside the three classes (`run`, `shell`), is invisible to all three. A run that
  could not run its task's tests made 22 `test` calls with a different `target` each time, got
  the same empty failure back 21 times, and was ended by the token envelope after 83 calls.

  This reads what came back, not what was sent. Pure, like the guards: the input is the message
  list, the output is a reading and the notes and verdict the run's strategy makes of it.

  ## The two signals

  | Signal | Counts | Steer at | Stop at |
  |---|---|---|---|
  | `repeat` | failing results of one action tool with the same outcome, whatever the arguments, since the last successful edit | 3 | 6 |
  | `refused` | write-scope refusals (`out_of_scope`) in the whole run | 2 | 3 |

  An *outcome* is the tool's name and its error text (or, for a test, its exit status and tail)
  with digits and digests removed. Reading tools never count: an empty search is ordinary. A
  refusal is counted over the whole run and a lower stop line: no other argument changes what the
  run is allowed to do, so a repeated refusal asks for someone with authority, not another try.

  ## The census behind the numbers

  Over 19,595 journaled calls in 416 runs, `repeat` at 6 fires on 3 of 362 completed runs and on
  none of the 51 failed ones; at 4 it fires on 5 and 1, and two of those five were recoverable
  `stale_file` and `apply_edit_route` errors the model fixed on its own, which is why 6 stops
  and 3 only steers. A sliding window with no reset at edits fired on 7 of 362 and 8 of 51 and
  was dropped. `refused` at 3 fires on no completed or failed run and on the one casualty.

  ## Strategy

  What is done with a reading is the run's strategy (`config :harness, :supervision`,
  `HARNESS_SUPERVISION`):

  | Strategy | Notes to the model | Ends the run |
  |---|---|---|
  | `:observe` (default) | none | never: telemetry only, so a measurement is not altered |
  | `:steer` | at the steer line | never |
  | `:stop` | at the steer line | at the stop line: the run is parked on `:needs_person` (`AshAgent.Run`, "A parked run"); `Harness.Drive` reports it as `stuck` |

  A parked run holds no lease and claims no step; its deadline does not run while it waits, and the
  deadline reaper leaves it alone. A person who has fixed the cause lets it go on with `resume`,
  with a note that says what changed; the note is the run's next user turn. A run that comes back
  to the same place parks again, and the package fails it as `park_limit` past its `max_parks`
  (3), and as `park_in_child` when another run started it. A run that failed that way, or
  completed, is carried on with `continue`, which starts a new run from its conversation.

  The reading counts only what the run has done since the last user turn: the task, or the
  person's note. Without that a resumed run would meet the same count it was parked on, and park
  again before it had taken a step.
  """

  alias Harness.Loop.ResultShape

  @repeat_steer 3
  @repeat_stop 6
  @refused_steer 2
  @refused_stop 3

  @default_reads ~w(read read_file grep glob list_files search memory_search handle_peek handle_grep
                    ash_describe ash_search ash_context ash_validate ash_can ash_forbidden ash_rules
                    ash_transitions ash_processes ash_process_instance ash_decisions trace_query
                    trace_summary repo_file_read_file repo_file_list_files)

  @type strategy :: :observe | :steer | :stop

  @type reading :: %{
          repeat: non_neg_integer(),
          repeat_outcome: String.t() | nil,
          refused: non_neg_integer()
        }

  @doc "The strategies, in the order of what they do."
  @spec strategies() :: [strategy()]
  def strategies, do: [:observe, :steer, :stop]

  @doc """
  The reading of `messages`. Options: `:edits` (tool names that change workspace files, each
  resets the repeat count), `:reads` (more reading tools, added to the defaults).
  """
  @spec read([map()], keyword()) :: reading()
  def read(messages, opts \\ []) when is_list(messages) do
    edits = Keyword.get(opts, :edits, [])
    reads = @default_reads ++ Keyword.get(opts, :reads, [])
    calls = messages |> since_person_turn() |> calls()

    {repeat, outcome} = repeat(calls, edits, reads)

    %{
      repeat: repeat,
      repeat_outcome: outcome,
      refused: Enum.count(calls, &refused?/1)
    }
  end

  @doc """
  What `strategy` makes of a `reading`: `%{notes: [...], stop: nil | {code, reason}}`.
  `:observe` makes nothing of it.
  """
  @spec verdict(reading(), strategy()) :: %{
          notes: [String.t()],
          stop: nil | {String.t(), String.t()}
        }
  def verdict(_reading, :observe), do: %{notes: [], stop: nil}

  def verdict(reading, strategy) when strategy in [:steer, :stop] do
    stop = if strategy == :stop, do: stop(reading)

    notes =
      if stop do
        []
      else
        refused_note(reading) ++ repeat_note(reading)
      end

    %{notes: notes, stop: stop}
  end

  defp stop(%{refused: n}) when n >= @refused_stop do
    {"dead_end",
     "the run was refused #{n} times for writing outside its scope; it cannot change what it " <>
       "is allowed to change, so it needs someone with authority"}
  end

  defp stop(%{repeat: n, repeat_outcome: outcome}) when n >= @repeat_stop do
    {"dead_end",
     "the same failing result came back #{n} times whatever the arguments (#{outcome}); " <>
       "the run is not getting anywhere"}
  end

  defp stop(_reading), do: nil

  defp refused_note(%{refused: n}) when n >= @refused_steer do
    [
      "You have been refused #{n} times for changing files outside your write scope. Trying " <>
        "other paths will not change that. Stop trying to change them; say what is blocking " <>
        "you and finish with what you can do inside your scope."
    ]
  end

  defp refused_note(_reading), do: []

  defp repeat_note(%{repeat: n, repeat_outcome: outcome}) when n >= @repeat_steer do
    [
      "The same failing result has come back #{n} times, whatever you changed in the call " <>
        "(#{outcome}). Another variation of this call will not work. Look at why it fails, or " <>
        "use a different approach, or say what is missing."
    ]
  end

  defp repeat_note(_reading), do: []

  # --- the calls ----------------------------------------------------------------------------

  # The messages after the last user turn. The first user turn is the task, so a run nobody has
  # spoken to since reads whole; one a person has resumed or repaired starts counting again.
  defp since_person_turn(messages) do
    messages
    |> Enum.reverse()
    |> Enum.take_while(&(Map.get(&1, :role) != :user))
    |> Enum.reverse()
  end

  defp calls(messages) do
    results =
      for %{role: :tool} = m <- messages, into: %{} do
        {Map.get(m, :tool_call_id), text(m)}
      end

    for %{role: :assistant} = m <- messages,
        call <- List.wrap(Map.get(m, :tool_calls)),
        {id, name} = call_parts(call) do
      result = Map.get(results, id)
      base = name |> to_string() |> String.split("__") |> List.last()

      %{
        name: base,
        result: result,
        failed?: is_binary(result) and ResultShape.failed?(name, result)
      }
    end
  end

  defp call_parts(%{id: id, function: %{name: name}}), do: {id, name}
  defp call_parts(%{"id" => id, "function" => %{"name" => name}}), do: {id, name}
  defp call_parts(%{id: id, name: name}), do: {id, name}
  defp call_parts(_call), do: {nil, "unknown"}

  defp text(%{content: content}) when is_binary(content), do: content

  defp text(%{content: parts}) when is_list(parts) do
    Enum.map_join(parts, fn
      %{text: t} when is_binary(t) -> t
      t when is_binary(t) -> t
      _ -> ""
    end)
  end

  defp text(_message), do: ""

  # --- repeat -------------------------------------------------------------------------------

  # The highest count of one outcome among the failing action calls since the last successful edit.
  defp repeat(calls, edits, reads) do
    since_edit =
      calls
      |> Enum.reverse()
      |> Enum.take_while(&(not (&1.name in edits and not &1.failed?)))

    since_edit
    |> Enum.filter(&(&1.failed? and &1.name not in reads))
    |> Enum.frequencies_by(&{&1.name, outcome(&1)})
    |> Enum.max_by(fn {_key, count} -> count end, fn -> nil end)
    |> case do
      nil -> {0, nil}
      {{name, outcome}, count} -> {count, "#{name}: #{String.slice(outcome, 0, 60)}"}
    end
  end

  # The tool's own account of the failure, with what varies between calls taken out.
  defp outcome(%{result: result}) do
    body = ResultShape.body(result) || %{}

    text =
      case body do
        %{"error" => error} when is_binary(error) -> error
        %{"result" => %{"exit_status" => status} = r} -> "exit #{status} #{r["tail"]}"
        _ -> result
      end

    text
    |> String.replace(~r/sha256:[0-9a-f]+/, "H")
    |> String.replace(~r/\d+/, "#")
    |> String.slice(0, 120)
  end

  # --- refused ------------------------------------------------------------------------------

  defp refused?(%{failed?: true, result: result}),
    do:
      String.contains?(result, "out_of_scope") or
        String.contains?(result, "outside the mission's write scope")

  defp refused?(_call), do: false
end
