Code.require_file("support/chaos.exs", __DIR__)

defmodule Harness.Chaos.SettlementKillTest do
  @moduledoc """
  The late settlement (the race the acceptance tours recorded): a tool call whose invocation the
  `:reconcile` sweep has already declared `outcome_unknown` — and asked a person about — comes
  back clean, and the BEAM is stopped at `:after_tool_result_before_settlement`. At that location
  the result is already in the tool journal and the vendor's `complete_external` has not
  committed: the effect ran, the row says unknown. A successor BEAM on the same database must
  make a final state of that, with the engine's own machinery and one honest nudge:

    1. the victim's own minutely `:reconcile` sweep declares the row `outcome_unknown` while the
       call still runs and asks the person (`resolution_requested_at`) — the reconciler's
       decision for a target that is not repeatable (`kit_test`, open-world, not idempotent);
    2. the parked state is legitimate: the run waits on the person-facing unknown, nothing steps
       it (`needs_step` derives from open invocations, and `outcome_unknown` is open);
    3. the successor's `Oban.Lifeline` frees the `Worker.Execute` job the kill left `executing`,
       within the plugin's window — and the tool is never started a second time (a
       non-repeatable target is not claimed again);
    4. re-driving the late settlement — the same `complete_external` update
       `Harness.ToolCall.Actions.complete_invocation` would have committed, with the result the
       victim had journaled — finalizes the row (`succeeded`), the vendor's wake enqueues the
       run's `:step` job in the same transaction, and the engine carries the run to `completed`
       within a bound, the journal exactly-once and every `Harness.RunInvariants` property
       intact.

  The tool is the real slow one: a `test` call whose `mix test` is a stand-in that sleeps
  `@tool_s`, so the victim's minutely tick always lands inside the call. The only thing the test
  nudges is the clock: the invocation's lease is time-travelled past the vendor's 300 s the
  moment the call is claimed (`Database.expire_invocation_leases!/1`, the same stand-in
  `:mid_execute` uses), standing in for a heavy tool against a cold daemon outlasting its lease.

  What this does not prove: a person's resolution (`apply_resolution`) is not exercised — the
  settlement is re-driven through the vendor's public callback action instead, which is the
  harmlessness half of the point's contract ("a callback for a row that is already final only
  appends evidence"); and the kill is proved to land inside the settlement window (result
  journaled, row still unknown), not that the victim's own commit was one byte from done — that
  window has no observable outside the kill itself.

  Run: `mix test --only chaos test/chaos/settlement_kill_test.exs` (scripts/chaos.sh).
  """
  use ExUnit.Case, async: false

  @moduletag :chaos
  @moduletag timeout: 1_200_000

  alias Harness.Chaos.{Check, Database, Fixture, Node, Scenario}

  @point :after_tool_result_before_settlement

  # The stand-in `mix test`: longer than one cron interval (a tick is at most 60 s away), so the
  # victim's `:reconcile` sweep always declares the row unknown inside the call.
  @tool_s 75

  # Production's `Oban.Lifeline` window outlives any tool (`Harness.Lint.ToolCeilingTest`): the
  # victim must not rescue its own live call. The successor keeps the suite's shortened window,
  # so it is the one that frees the dead BEAM's job.
  @victim_lifeline_ms @tool_s * 12 * 1_000

  # Slack on top of the configured timings, for a loaded host: the successor's election, the
  # first plugin tick and one query. Not a retry: the waits are event-driven.
  @slack_ms 15_000

  setup do
    db = Database.create!()
    on_exit(fn -> Database.drop!(db) end)

    dir = Harness.TestTmp.setup_dir("chaos-settlement")
    bin = Path.join(dir, "bin")
    ws = Path.join(dir, "ws")
    marker = Path.join(dir, "marker")
    File.mkdir_p!(bin)
    File.mkdir_p!(Path.join(ws, "harness"))

    File.write!(Path.join(bin, "mix"), """
    #!/bin/sh
    echo started >> #{marker}
    sleep #{@tool_s}
    echo "1 test, 0 failures"
    """)

    File.chmod!(Path.join(bin, "mix"), 0o755)

    %{db: db, bin: bin, ws: ws, marker: marker}
  end

  test "a kill between the late tool result and its settlement is settled by a successor BEAM",
       %{db: db, bin: bin, ws: ws, marker: marker} do
    seeder = Scenario.start!(:seeder, db, idle: true)
    run_id = Node.call(seeder, Fixture, :start_run!, [ws, [slow_tool: true]])
    Node.stop(seeder)

    path = bin <> ":" <> System.get_env("PATH")

    victim =
      Scenario.start!(:victim, db,
        faults: [@point],
        slow_turn: true,
        env: [{"PATH", path}],
        lifeline_after: @victim_lifeline_ms
      )

    # The call is claimed, then its lease time-travels past the vendor's 300 s: the victim's
    # own `:reconcile` sweep now has what a heavy tool against a cold daemon gives it.
    Check.that(wait_until(db, &claimed_invocation/1, 120_000) != nil, fn ->
      "the slow call was never claimed.\n#{Database.describe(db)}\nvictim log:\n#{Node.log_tail(victim)}"
    end)

    Check.that(Database.expire_invocation_leases!(db) >= 1, fn ->
      "no invocation was executing to time-travel.\n#{Database.describe(db)}"
    end)

    # Declared unknown, and the person asked, before the result arrives.
    Check.that(wait_until(db, &person_faced_unknown/1, 120_000) != nil, fn ->
      "the sweep never declared the call outcome_unknown inside the tool call.\n" <>
        "#{Database.describe(db)}\nvictim log:\n#{Node.log_tail(victim)}"
    end)

    IO.puts("CHAOS point=#{@point} declared=outcome_unknown resolution=person")

    Check.that(match?({:down, _}, Node.await_down(victim, Scenario.bound_ms())), fn ->
      "kill point #{@point} was never reached: the victim is still running.\n" <>
        "#{Database.describe(db)}\nvictim log:\n#{Node.log_tail(victim)}"
    end)

    # Where the kill landed: the settlement is not committed (the row is still unknown and the
    # person asked), the run is not terminal, the result is in the tool journal (what
    # `complete_invocation` holds in hand there), and the tool started exactly once.
    invocation = invocation_row(db)
    run = run_status(db, run_id)

    Check.that(
      invocation.status == "outcome_unknown" and invocation.resolution != nil and
        run not in ["completed", "failed"] and marker_starts(marker) == 1 and
        journaled_result(db, run_id) != nil,
      fn ->
        "the kill did not land between the late result and its settlement: invocation " <>
          "#{inspect(invocation)}, run status #{inspect(run)}, #{marker_starts(marker)} start(s) " <>
          "of the tool, journaled result #{inspect(journaled_result(db, run_id))}\n#{Database.describe(db)}"
      end
    )

    successor = Scenario.start!(:successor, db)

    # The orphaned execute job is freed by the successor's Lifeline, within its window; the
    # second attempt of a non-repeatable target is refused at the claim and starts nothing.
    orphans = Database.executing_execute_jobs(db)

    Check.that(orphans != [], fn ->
      "the kill left no execute job executing.\n#{Database.describe(db)}"
    end)

    ids = Enum.map(orphans, &hd/1)
    t = Node.timings()
    t0 = System.monotonic_time(:millisecond)

    rescued =
      Node.call(
        successor,
        Fixture,
        :await_rescue,
        [ids, Scenario.bound_ms()],
        Scenario.bound_ms() + 10_000
      )

    rescue_ms = System.monotonic_time(:millisecond) - t0
    # The dead leader's lease (one peer interval), the successor's election (one more), the
    # plugin's own tick, and `rescue_after` (the orphan is older than it by then).
    rescue_bound = 2 * t.peer_interval + t.rescue_interval + t.lifeline_after + @slack_ms

    Check.that(match?({:ok, _}, rescued), fn ->
      "the killed BEAM's execute job was never freed: #{inspect(rescued)}.\n" <>
        "#{Database.describe(db)}\nsuccessor log:\n#{Node.log_tail(successor)}"
    end)

    assert rescue_ms <= rescue_bound,
           "the rescue took #{rescue_ms} ms, bound #{rescue_bound} ms"

    IO.puts(
      "CHAOS point=#{@point} rescue_ms=#{rescue_ms} bound_ms=#{rescue_bound} orphans=#{length(ids)}"
    )

    # The late settlement, re-driven: exactly the update `complete_invocation` would have
    # committed, with the result the victim had journaled. The vendor's wake enqueues the
    # run's `:step` job in the same transaction.
    owner = Node.call(successor, Harness.Execution.Identity, :owner_actor, [])

    row =
      Node.call(successor, Ash, :get!, [
        Harness.Execution.Invocation,
        invocation.id,
        [actor: owner]
      ])

    Check.that(row.status == :outcome_unknown, fn ->
      "the row was no longer outcome_unknown when the settlement was re-driven: #{row.status}.\n" <>
        "#{Database.describe(db)}\nsuccessor log:\n#{Node.log_tail(successor)}"
    end)

    settled =
      Node.call(successor, Ash, :update, [
        row,
        %{
          outcome: :succeeded,
          via: "daemon_journal",
          result: settlement_payload(journaled_result(db, run_id))
        },
        [action: :complete_external, actor: owner]
      ])

    Check.that(match?({:ok, %{status: :succeeded}}, settled), fn ->
      "the re-driven late settlement did not finalize the row: #{inspect(settled)}.\n" <>
        "#{Database.describe(db)}\nsuccessor log:\n#{Node.log_tail(successor)}"
    end)

    # The run the wake carried to its end, within the bound, exactly-once, invariants intact.
    t0 = System.monotonic_time(:millisecond)
    bound = Scenario.recovery_bound_ms(@point)

    result = Node.call(successor, Fixture, :await_terminal, [run_id, bound], bound + 10_000)

    recovery_ms = System.monotonic_time(:millisecond) - t0
    journal = Node.call(successor, Fixture, :journal, [run_id])
    violations = Node.call(successor, Fixture, :violations, [run_id])

    Check.that(
      result == {:ok, :completed} and violations == [] and journal.step_count == 2 and
        journal.tool_call_count == 1 and journal.invocations == %{"succeeded" => 1},
      fn ->
        "the run did not resume cleanly after the re-driven settlement: #{inspect(result)} after " <>
          "#{recovery_ms} ms (bound #{bound}); invariant violations #{inspect(violations)}; " <>
          "journal #{inspect(journal)} (expected completed, step_count 2, tool_call_count 1, " <>
          "one succeeded invocation, no violations)\n#{diagnostics(db, successor)}"
      end
    )

    assert recovery_ms <= bound,
           "the recovery took #{recovery_ms} ms, bound #{bound} ms"

    # Through the whole scenario the tool ran exactly once: the rescued second attempt of a
    # non-repeatable target never started it.
    Check.that(marker_starts(marker) == 1, fn ->
      "the tool was started more than once across the kill: #{marker_starts(marker)} starts.\n" <>
        "#{diagnostics(db, successor)}"
    end)

    IO.puts(
      "CHAOS point=#{@point} recovery_ms=#{recovery_ms} bound_ms=#{bound} settlement=redriven " <>
        "lease_epoch=#{journal.lease_epoch}"
    )
  end

  # -- the waits -------------------------------------------------------------------------------

  # Polls the chaos database until `fun` answers non-nil, at most `timeout` ms; nil at the
  # deadline (the caller's `Check.that` prints the diagnostics). Every read is a short-lived
  # connection, like every other parent-side read here.
  defp wait_until(db, fun, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_until(db, fun, deadline)
  end

  defp do_wait_until(db, fun, deadline) do
    case fun.(db) do
      nil ->
        if System.monotonic_time(:millisecond) >= deadline do
          nil
        else
          Process.sleep(500)
          do_wait_until(db, fun, deadline)
        end

      value ->
        value
    end
  end

  defp claimed_invocation(db) do
    case Database.query!(db, "SELECT id FROM invocations WHERE status = 'executing'", []) do
      [[id]] -> id
      _ -> nil
    end
  end

  defp person_faced_unknown(db) do
    rows =
      Database.query!(
        db,
        "SELECT id FROM invocations " <>
          "WHERE status = 'outcome_unknown' AND resolution_requested_at IS NOT NULL",
        []
      )

    case rows do
      [[id]] -> id
      _ -> nil
    end
  end

  # -- what the kill left ----------------------------------------------------------------------

  defp invocation_row(db) do
    [[id, status, resolution]] =
      Database.query!(
        db,
        "SELECT id, status::text, resolution_requested_at::text FROM invocations",
        []
      )

    %{id: Ecto.UUID.load!(id), status: status, resolution: resolution}
  end

  defp run_status(db, run_id) do
    [[status]] =
      Database.query!(db, "SELECT status::text FROM runs WHERE id::text = $1", [run_id])

    status
  end

  # The victim journaled the full result before it settled the row, so the journal holds what
  # the kill left uncommitted: the settlement the successor re-drives.
  defp journaled_result(db, run_id) do
    rows =
      Database.query!(
        db,
        "SELECT result FROM tool_calls WHERE run_id = $1 ORDER BY id DESC LIMIT 1",
        [Ecto.UUID.dump!(run_id)]
      )

    case rows do
      [[result]] when is_binary(result) -> result
      _ -> nil
    end
  end

  # Exactly what `complete_invocation` builds from the result it holds in hand.
  defp settlement_payload(result_text) do
    case Jason.decode(result_text) do
      {:ok, map} when is_map(map) -> map
      _ -> %{"raw" => result_text}
    end
  end

  defp marker_starts(marker) do
    case File.read(marker) do
      {:ok, text} -> text |> String.split("\n", trim: true) |> length()
      {:error, _} -> 0
    end
  end

  defp diagnostics(db, successor),
    do: "#{Database.describe(db)}\nsuccessor log:\n#{Node.log_tail(successor)}"
end
