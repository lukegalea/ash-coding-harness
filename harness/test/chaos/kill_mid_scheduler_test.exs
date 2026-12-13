Code.require_file("support/chaos.exs", __DIR__)

defmodule Harness.Chaos.KillMidSchedulerTest do
  @moduledoc """
  The dead sweep (docs/design/parked-runs.md): a BEAM stopped inside a trigger's scheduler job leaves its row
  `executing`; the scheduler worker is `unique: [states: :incomplete]`, so that sweep is never
  scheduled again by any BEAM on the database, and nothing in a plain Oban config moves the row.

  A victim child boots with the production Oban configuration (cron, queues and the plugin list
  read from `config/config.exs`) and dies inside the first scheduler job a cron tick starts, the
  exact shape of a bench draw's incident. A successor boots on the same database and must

    1. cancel the orphaned rows (`Harness.Oban.SchedulerRescue`) within the peer's lease, its
       election, its own interval and `rescue_after`; and
    2. run the sweeps again: every orphaned worker gets a younger scheduler job that completes.

  Red when the plugin is missing from `config/config.exs` or `rescue_orphans/4` stops working.
  Run: `mix test --only chaos test/chaos/kill_mid_scheduler_test.exs` (scripts/chaos.sh).
  """
  use ExUnit.Case, async: true

  @moduletag :chaos
  @moduletag timeout: 900_000

  alias Harness.Chaos.{Check, Database, Fixture, Node, Scenario}

  # Slack on top of the configured timings, for a loaded host: the successor's election,
  # the first plugin tick and one query. Not a retry: the wait is event-driven.
  @slack_ms 15_000

  setup do
    db = Database.create!()
    on_exit(fn -> Database.drop!(db) end)

    victim = Scenario.start!(:victim, db, faults: [:inside_scheduler_job])

    Check.that(match?({:down, _}, Node.await_down(victim, Scenario.bound_ms())), fn ->
      "the victim never reached a scheduler job.\n#{Database.describe(db)}\n#{Node.log_tail(victim)}"
    end)

    orphans = Database.orphaned_schedulers(db)

    Check.that(orphans != [], fn ->
      "no scheduler job was left executing by the kill.\n#{Database.describe(db)}"
    end)

    %{db: db, orphans: orphans}
  end

  test "the next BEAM cancels the scheduler rows a kill orphaned, within the rescue bound",
       %{db: db, orphans: orphans} do
    ids = Enum.map(orphans, &hd/1)
    # Only `SchedulerRescue` may free these rows here: the orphans are already older than both
    # plugins' windows when the successor leads, so a Lifeline window inside the bound would race it
    # (and discard them instead of cancelling). In production the windows are minutes against an hour.
    successor = Scenario.start!(:successor, db, lifeline_after: 3_600_000)
    t = Node.timings()
    t0 = System.monotonic_time(:millisecond)

    result =
      Node.call(
        successor,
        Fixture,
        :await_rescue,
        [ids, Scenario.bound_ms()],
        Scenario.bound_ms() + 10_000
      )

    elapsed = System.monotonic_time(:millisecond) - t0
    # The dead leader's lease (one peer interval), the successor's election (one more), the
    # plugin's own tick, and `rescue_after` (the orphans are older than it by then).
    bound = 2 * t.peer_interval + t.rescue_interval + t.rescue_after + @slack_ms

    Check.that(match?({:ok, _}, result), fn ->
      "orphaned scheduler rows were never cancelled: the sweep is dead for every later BEAM " <>
        "(#{inspect(result)}).\n#{Database.describe(db)}\nsuccessor log:\n#{Node.log_tail(successor)}"
    end)

    {:ok, states} = result

    IO.puts(
      "CHAOS point=inside_scheduler_job rescue_ms=#{elapsed} bound_ms=#{bound} orphans=#{length(ids)}"
    )

    assert Enum.all?(states, fn {_id, state} -> state == "cancelled" end), inspect(states)
    assert elapsed <= bound, "rescue took #{elapsed} ms, bound #{bound} ms"
  end

  test "the sweeps run again: every orphaned worker gets a younger scheduler job that completes",
       %{db: db, orphans: orphans} do
    successor = Scenario.start!(:successor, db, lifeline_after: 3_600_000)
    t0 = System.monotonic_time(:millisecond)
    workers = for [id, worker] <- orphans, do: {id, worker}

    # The next minutely cron tick, on the new leader: up to 60 s plus the election.
    result =
      Node.call(
        successor,
        Fixture,
        :await_resumed,
        [workers, Scenario.bound_ms()],
        Scenario.bound_ms() + 10_000
      )

    Check.that(result == :ok, fn ->
      "no scheduler job ran after the kill for #{inspect(result)}: the sweep never resumed.\n" <>
        "#{Database.describe(db)}\nsuccessor log:\n#{Node.log_tail(successor)}"
    end)

    IO.puts(
      "CHAOS point=inside_scheduler_job sweep_resumed_ms=#{System.monotonic_time(:millisecond) - t0}"
    )
  end
end
