defmodule Harness.Contracts.AshObanTest do
  @moduledoc """
  What `ash_oban` generates from the triggers in `Harness.Execution` (docs/design/test-suite/contracts.md
  vendor half), pinned at the version below (`mix.lock`).

    * Every trigger's **scheduler** job is `unique: [period: :infinity, states: :incomplete]`, and
      `:incomplete` includes `:executing`. That is the premise of `Harness.Oban.SchedulerRescue`: a scheduler
      row orphaned `executing` by a hard BEAM stop blocks the next cron insert for every later BEAM on the
      database (the dead sweep of docs/design/parked-runs.md). If ash_oban changes the uniqueness, the rescue plugin's premise is
      to be re-examined and this test says so.
    * The **step worker** is deliberately not unique while `executing`: a step that records its own run
      `queued` enqueues the next step from inside its own job, and that insert must not be dropped.
    * A trigger run enqueues a job whose args carry the record's `primary_key`: the invariants helper, the
      rescue plugin and the census scripts all find a run's job by `args->'primary_key'->>'id'`.

  After a bump, read the ash_oban changelog, run `mix test --only contract`, then update `pins/0`.
  """
  use ExUnit.Case, async: false

  @moduletag :contract

  import Ecto.Query, only: [from: 2]

  alias Harness.Execution.{Invocation, Run}
  alias Harness.Repo

  @doc "The versions this file was written against (`Harness.Contracts.PinsTest` compares them with `mix.lock`)."
  def pins, do: [ash_oban: "0.10.3"]

  @schedulers [
    Run.AshOban.Scheduler.Step,
    Run.AshOban.Scheduler.Recover,
    Invocation.AshOban.Scheduler.Execute,
    Invocation.AshOban.Scheduler.Reconcile,
    AshPromotion.Slot.AshOban.Scheduler.SweepPurge,
    AshPromotion.Slot.AshOban.Scheduler.SweepReading,
    AshPromotion.Slot.AshOban.Scheduler.SweepTrim
  ]

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  describe "the generated scheduler jobs" do
    for scheduler <- @schedulers do
      test "#{inspect(scheduler)} is unique forever over every incomplete state, :executing included" do
        unique = unquote(scheduler).new(%{}).changes.unique

        assert unique.period == :infinity
        assert unique.states == Oban.Job.unique_states(:incomplete)

        assert :executing in unique.states,
               "an `executing` scheduler no longer blocks the next cron insert: re-examine Harness.Oban.SchedulerRescue"
      end
    end

    test "every trigger of the harness has a generated scheduler the rescue plugin knows" do
      assert Enum.sort(Harness.Oban.SchedulerRescue.scheduler_workers([Harness.Domain])) ==
               Enum.sort(Enum.map(@schedulers, &Oban.Worker.to_string/1))
    end
  end

  describe "the step worker" do
    test "is unique while waiting, not while executing (a step re-queues its own run from inside its job)" do
      unique = Run.AshOban.Worker.Step.new(%{}).changes.unique

      assert unique.period == :infinity
      assert Enum.sort(unique.states) == [:available, :retryable, :scheduled]
      refute :executing in unique.states
    end
  end

  describe "a trigger run" do
    test "enqueues the :step job with the record's primary key in the args, on the step queue" do
      run_id = Ecto.UUID.generate()
      worker = Oban.Worker.to_string(Run.AshOban.Worker.Step)

      # Inside a transaction that is rolled back: no job row outlives the test.
      Repo.transaction(fn ->
        AshOban.run_trigger(struct(Run, id: run_id), :step)

        assert [%{args: args, queue: "step", state: "available"}] =
                 Repo.all(
                   from(j in Oban.Job,
                     where:
                       j.worker == ^worker and
                         fragment("?->'primary_key'->>'id' = ?", j.args, ^run_id)
                   )
                 )

        assert get_in(args, ["primary_key", "id"]) == run_id
        Repo.rollback(:done)
      end)
    end
  end
end
