defmodule Harness.Execution.DeadlineReaper do
  @moduledoc """
  Fails runs that have outlived their deadline while parked.

  The vendor (`AshAgent.Run`) enforces the deadline at claim time. A
  `queued` run is claimed by the stepper and then failed at the check; a
  `running` run with an expired lease is recovered into `queued` by the
  `:recover` Oban trigger, and its next claim hits the same check. A run
  parked on `waiting` (blocked on a tool result the vendor cannot settle,
  e.g. an `outcome_unknown` invocation) has no live lease:
  it is never claimed and never recovered, so without this reaper its
  deadline goes unenforced and it parks forever.

  Every tick (`:interval_ms` under `:harness, :deadline_reaper`, default
  30 s) fails every parked run past its deadline via the run's
  `:reap_deadline` action, and emits the heartbeat
  `[:harness, :execution, :deadline_reaper, :tick]` (`reaped:` the count) —
  a dead reaper must be visible, not silent.

  A run held for a person is exempt (`AshAgent.Run.person_held/0`: `waiting:review`
  and a run parked on `:needs_person`): its deadline does not fail a
  person's pending decision. The vendor's `decide` owns that run; reaping it
  failed the work at the deadline because a review took longer than the work
  (`docs/design/direction-v2-remainder.md`, durability question 1).

  The `:reap_deadline` action drives the `waiting -> failed` machine
  transition declared on `Harness.Execution.Run`; the vendor's own
  transitions are bound to the vendor's same-named actions and cannot be
  invoked from a harness action (ash_state_machine filters a transition's
  visibility by the invoking action).
  """
  use GenServer

  require Logger
  require Ash.Query

  alias Harness.Execution

  ## API

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Fails every parked (non-`review`) run past its deadline and returns the
  reaped run ids. `tick/0` wraps it with the heartbeat; tests call either
  directly.
  """
  def reap(now \\ DateTime.utc_now()) do
    # The harness idiom (Ash 3.37: there is no `Ash.query/2`): build the
    # query with `Ash.Query` and read it with `Ash.read/2`.
    query =
      Execution.Run
      |> Ash.Query.new()
      |> Ash.Query.filter(
        status == :waiting and deadline_at <= ^now and
          (is_nil(blocked_on) or blocked_on not in ^AshAgent.Run.person_held())
      )
      |> Ash.Query.limit(50)

    case Ash.read(query, actor: Execution.Identity.owner_actor()) do
      {:ok, runs} ->
        runs
        |> Enum.map(fn run ->
          try do
            case Ash.update(run, %{},
                   action: :reap_deadline,
                   actor: Execution.Identity.owner_actor()
                 ) do
              {:ok, reaped} ->
                reaped.id

              {:error, _} ->
                nil
            end
          rescue
            _ ->
              nil
          catch
            _kind, _reason ->
              nil
          end
        end)
        |> Enum.reject(&is_nil/1)

      {:error, error} ->
        # A failed tick must not kill the reaper, but it must be visible:
        # a silently-skipped reaper leaves a parked run unwatched.
        Logger.error(
          "deadline reaper: run read failed, tick skipped: #{Exception.message(error)}"
        )

        IO.puts("REAPER-DEBUG error=#{Exception.message(error)}")

        []
    end
  end

  @doc """
  One GenServer tick: emits the heartbeat telemetry (always — liveness is
  the point) and returns `reap/1`'s reaped run ids. Public so tests and
  scripts can drive a tick directly.
  """
  def tick do
    reaped = reap()

    :telemetry.execute(
      [:harness, :execution, :deadline_reaper, :tick],
      %{count: 1},
      %{reaped: length(reaped)}
    )

    reaped
  end

  ## GenServer

  @impl true
  def init(_opts) do
    interval =
      Keyword.get(Application.get_env(:harness, :deadline_reaper, []), :interval_ms, 30_000)

    send(self(), :tick)
    {:ok, %{interval: interval}}
  end

  @impl true
  def handle_info(:tick, state) do
    reaped = tick()

    if reaped != [] do
      Logger.info(
        "deadline reaper failed #{length(reaped)} parked run(s) past their deadline: " <>
          Enum.join(reaped, ", ")
      )
    end

    Process.send_after(self(), :tick, state.interval)
    {:noreply, state}
  end
end
