defmodule Harness.Mission.Routines do
  @moduledoc """
  The Routine engine (#180 stage 2): the ticker that starts due cycles and
  the record of the cycles themselves.

  `Harness.Mission.Routine` is the definition; this module runs it. A cycle
  is one parent mission (`Harness.Mission.Cycle` records the link) started
  through `Missions.define_and_approve_item/2` — the same path as a hand
  submission, so guards, deadlines, envelopes, park-on-:stop and person
  review all apply unchanged.

  The ticker (`tick/0`) is called by a GenServer every 60 s, mirroring the
  deadline reaper's shape. For every `active` Routine whose cadence is due
  and whose stop rule allows a cycle: render the template with the
  Routine's selector params, start the cycle, stamp `last_cycle_at`. A
  start failure holds the Routine with the reason — a Routine that cannot
  start its work must not retry forever.

  The park feed: when a cycle mission parks on `:stop` or fails, the run
  path calls `cycle_finished/4`; `max_consecutive_failures` consecutive
  failures stop the Routine (`stopped_reason` names the cycle), and a
  `:stop` park holds it (the #180 amendment: a quiet-but-wrong Routine is
  a dead end too).
  """
  use GenServer

  require Ash.Query

  alias Harness.Mission.{Routine, Cycle, Templates}

  @tick_every_ms 60_000

  ## API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Start a cycle now, outside the cadence: render the Routine's template
  with its selector params and start the mission. Returns
  `{:ok, mission_id, cycle_id}` or `{:error, reason}`. A due-cycle start
  failure holds the Routine with the reason.
  """
  def start_cycle(%Routine{} = routine) do
    # The cycle is a template instance: the same render → parse → item
    # pipeline as a hand submission, its own catalogue key, its own digest.
    case Templates.instance(
           routine.template_title,
           routine.selector_params || %{},
           cycle_key(routine)
         ) do
      {:ok, mission} ->
        {:ok, cycle} =
          Cycle
          |> Ash.Changeset.new()
          |> Ash.Changeset.for_create(:record, %{
            routine_id: routine.id,
            mission_id: mission.id,
            version: routine.version
          })
          |> Ash.create()

        touch_last_cycle(routine)
        {:ok, mission.id, cycle.id}

      {:error, reason} ->
        hold(routine, "cycle start failed: " <> render_error(reason))
        {:error, reason}
    end
  end

  @doc """
  Record how a cycle's mission ended. Called by the run path on a terminal
  mission. `verdict` is `:met`, `:failed` or `{:parked, :stop}`. Fails the
  consecutive-failure count; a `:stop` park holds the Routine.
  """
  def cycle_finished(%Routine{} = routine, cycle_id, verdict, note \\ nil) do
    outcome =
      case verdict do
        {:parked, :stop} -> "parked_stop"
        :failed -> "failed"
        _ -> "met"
      end

    # A cycle id this engine did not start is not this Routine's history:
    # the feed only marks rows it owns. The stop rule reads the marked
    # history, which is what keeps the rule honest — a caller cannot stop
    # a Routine by inventing failures it never recorded.
    with %Cycle{} = cycle <- Ash.get(Cycle, cycle_id, authorize?: false) |> unwrap() do
      cycle
      |> Ash.Changeset.for_update(:finish, %{outcome: outcome, note: note})
      |> Ash.update!(authorize?: false)

      cond do
        outcome == "parked_stop" ->
          hold(routine, "cycle #{short(cycle_id)} parked on :stop#{suffix(note)}")
          :held

        outcome == "failed" and failures_since_met(routine) >= routine.max_consecutive_failures ->
          stop(
            routine,
            "stopped after #{routine.max_consecutive_failures} consecutive failed cycles (last: #{short(cycle_id)})"
          )

          :stopped

        true ->
          :ok
      end
    else
      _ -> :ok
    end
  end

  @doc "Run one tick over every active Routine. Exposed for tests."
  def tick do
    Routine
    |> Ash.Query.filter(status == "active")
    |> Ash.read!()
    |> Enum.each(&maybe_cycle/1)

    :ok
  end

  ## GenServer

  @impl true
  def init(_opts) do
    Process.send_after(self(), :tick, @tick_every_ms)
    {:ok, %{}}
  end

  @impl true
  def handle_info(:tick, state) do
    tick()
    Process.send_after(self(), :tick, @tick_every_ms)
    {:noreply, state}
  end

  ## Internals

  defp maybe_cycle(%Routine{} = routine) do
    cond do
      not due?(routine) ->
        :ok

      window_full?(routine) ->
        :ok

      true ->
        case start_cycle(routine) do
          {:ok, _mission, _cycle} -> :ok
          {:error, _} -> :ok
        end
    end
  end

  defp due?(%Routine{} = r) do
    case last_cycle_at(r) do
      nil ->
        true

      at ->
        System.system_time(:millisecond) - DateTime.to_unix(at, :millisecond) >=
          r.cadence_seconds * 1000
    end
  end

  defp window_full?(%Routine{} = r) do
    since = DateTime.add(DateTime.utc_now(), -24, :hour)

    count =
      Cycle
      |> Ash.Query.filter(routine_id == ^r.id and inserted_at >= ^since)
      |> Ash.count!(authorize?: false)

    count >= r.max_cycles_per_day
  end

  defp failures_since_met(%Routine{} = r) do
    # Newest first, then count the unbroken failure run. Sort in memory:
    # the timestamps are not declared sortable on the resource.
    Cycle
    |> Ash.Query.filter(routine_id == ^r.id)
    |> Ash.read!(authorize?: false)
    |> Enum.sort_by(& &1.inserted_at, {:desc, DateTime})
    |> Enum.take(20)
    |> Enum.take_while(&(&1.outcome != "met"))
    |> Enum.count(&(&1.outcome == "failed"))
  end

  defp last_cycle_at(%Routine{} = r), do: r.last_cycle_at

  defp touch_last_cycle(%Routine{} = r) do
    r
    |> Ash.Changeset.for_update(:stamp_cycle, %{})
    |> Ash.update!(authorize?: false)
  end

  defp hold(%Routine{} = r, reason) do
    r
    |> Ash.Changeset.for_update(:hold, %{stopped_reason: reason})
    |> Ash.update!(authorize?: false)
  end

  defp stop(%Routine{} = r, reason) do
    r
    |> Ash.Changeset.for_update(:stop, %{stopped_reason: reason})
    |> Ash.update!(authorize?: false)
  end

  defp cycle_key(%Routine{} = r),
    do: "routine/#{r.title}/#{System.system_time(:millisecond)}"

  defp short(id), do: id |> to_string() |> String.slice(0, 8)

  defp suffix(nil), do: ""
  defp suffix(note), do: " — " <> to_string(note)

  defp render_error(reason) when is_binary(reason), do: reason

  defp render_error(reason) do
    reason
    |> case do
      %{errors: errors} when is_list(errors) ->
        Enum.map_join(errors, "; ", &render_one/1)

      other ->
        inspect(other)
    end
  end

  defp render_one(e) when is_binary(e), do: e

  defp render_one(e) do
    Exception.message(e)
  rescue
    _ -> inspect(e)
  end

  defp unwrap({:ok, record}), do: record
  defp unwrap(_), do: nil
end
