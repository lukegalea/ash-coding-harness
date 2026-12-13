defmodule Harness.Engine.StallAndLeaseTest do
  @moduledoc """
  Engine layer, the step lease, on the real engine.

  A step claims its run under a lease; the model call does not renew it; the `:recover` sweep queues a `running`
  run whose lease has expired, and a second worker claims it again. Two live model calls for one step: the first
  one's answer is thrown away when it finally arrives (`record_step` is fenced on the lease epoch), at the price
  of a duplicate decode. `Harness.Execution.StepLease` is the host's one lever: the lease a claim takes is the
  one the host configures, not the vendor's 300 s.

  The stall is a held stream (`{:hold, ...}` in the scripted model): the test, not a clock, decides when the
  model call ends. The lease is the only thing measured in time, on the database's own clock.

    * smoke (in the gate): with a 1 s lease and a call that outlasts it, the claim holds the lease the host set
      (not 300 s), the `:recover` sweep re-claims the run once the lease has expired, the second claim answers,
      and when the first call finally ends its answer is dropped: ONE journaled step, two claims, two model calls;
    * `:engine`: the same stall INSIDE a long lease is not re-claimed by the sweep (no duplicate decode), and the
      same stall with the lease expired but the sweep never run leaves the run alone.
  """
  use Harness.EngineCase, async: false

  alias Harness.Execution.StepLease

  @late {:hold, :decode, {:text, "SYNTHETIC: late"}}
  @prompt {:text, "SYNTHETIC: prompt"}

  test "a call that outlasts its lease is claimed again by the recover sweep and its answer is journaled once" do
    Application.put_env(:harness, StepLease, ms: 1_000)
    ScriptedModel.subscribe()
    fx = fixture!()
    run = start_run!(fx, [@late, @prompt])

    # The first claim's model call is under way and held.
    assert_receive {:model_hold, :decode, first, run_id}, 30_000
    assert run_id == run.id
    claimed = reload(run)
    assert claimed.status == :running and claimed.lease_epoch == 1

    # The lease it took is the host's (1 s), not the vendor's 300 s.
    remaining = DateTime.diff(claimed.lease_expires_at, DateTime.utc_now(), :millisecond)

    assert remaining <= 1_000,
           "the claim took a #{remaining} ms lease; the host set 1000 (StepLease not applied)"

    wait_until("the lease expires on the database's clock", fn -> lease_expired?(run) end,
      run: run
    )

    # The backstop runs once, on purpose: the run's worker is alive but silent past its lease.
    :ok = sweep(:recover)

    run = await_terminal!(run)
    assert run.status == :completed

    assert run.lease_epoch == 2,
           "the run was claimed #{run.lease_epoch} time(s); expected the original and the re-claim"

    assert [_first, _second] = ScriptedModel.calls(run.id)
    assert inspect(run.output) =~ "SYNTHETIC: prompt"

    # The first call ends late. Its answer must not reach the journal.
    ScriptedModel.release(first)
    :ok = await_idle(run)

    run = reload(run)
    assert run.step_count == 1 and run.step_seq == 1
    assert [%{role: :assistant}] = steps(run)
    assert inspect(run.output) =~ "SYNTHETIC: prompt"
    refute inspect(run.output) =~ "SYNTHETIC: late"
    assert_invariants!(run)
  end

  @tag :engine
  test "the same stall inside a lease that covers it is not re-claimed: the sweep finds nothing, one model call" do
    Application.put_env(:harness, StepLease, ms: 600_000)
    ScriptedModel.subscribe()
    fx = fixture!()
    run = start_run!(fx, [@late, {:text, "SYNTHETIC: never asked"}])

    assert_receive {:model_hold, :decode, first, _run}, 30_000
    :ok = sweep(:recover)

    assert %{status: :running, lease_epoch: 1} = reload(run)
    assert [_only] = ScriptedModel.calls(run.id)

    ScriptedModel.release(first)
    run = await_terminal!(run)

    assert run.status == :completed and run.lease_epoch == 1 and run.step_count == 1
    assert inspect(run.output) =~ "SYNTHETIC: late"
    assert [_only] = ScriptedModel.calls(run.id)
    assert_invariants!(run)
  end

  @tag :engine
  test "an expired lease with no sweep is left alone: the run waits for its call, and no sweep means no second claim" do
    Application.put_env(:harness, StepLease, ms: 500)
    ScriptedModel.subscribe()
    fx = fixture!()
    run = start_run!(fx, [@late, {:text, "SYNTHETIC: never asked"}])

    assert_receive {:model_hold, :decode, first, _run}, 30_000
    wait_until("the lease expires", fn -> lease_expired?(run) end, run: run)

    # Nothing but the sweep re-claims a run, and the crontab is empty: the run is `running`, its lease is past, and
    # the engine does nothing about it (this is what the minutely sweep exists for).
    assert %{status: :running, lease_epoch: 1} = reload(run)
    assert [_only] = ScriptedModel.calls(run.id)

    ScriptedModel.release(first)
    run = await_terminal!(run)
    assert run.status == :completed and run.lease_epoch == 1 and run.step_count == 1
    assert_invariants!(run)
  end

  defp lease_expired?(run) do
    %{rows: [[expired?]]} =
      Harness.Repo.query!("SELECT lease_expires_at <= now() FROM runs WHERE id = $1", [
        Ecto.UUID.dump!(run.id)
      ])

    expired? == true
  end
end
