Code.require_file("support/chaos.exs", __DIR__)

defmodule Harness.Chaos.FaultsTest do
  @moduledoc """
  The kill points fire at their own location and nowhere else, once. Without killing the VM
  (`action: {:send, pid}`): the events each point listens on are emitted by hand. No database.
  """
  use ExUnit.Case, async: true

  @moduletag :chaos

  alias Harness.Faults

  setup do
    on_exit(fn -> Enum.each(Faults.points(), &Faults.disarm/1) end)
  end

  test "every named point is armed, fires once, and is quiet when disarmed" do
    for point <- [:after_model_chunk, :after_invocation_commit_before_wake] do
      :ok = Faults.arm(point, action: {:send, self()})
      Faults.point(point, %{n: 1})
      Faults.point(point, %{n: 2})
      assert_received {:fault, ^point, %{n: 1}}
      refute_received {:fault, ^point, _}

      :ok = Faults.arm(point, action: {:send, self()})
      :ok = Faults.disarm(point)
      Faults.point(point)
      refute_received {:fault, ^point, _}
    end
  end

  test ":after_mission_verdict fires when its location is reached, once" do
    :ok = Faults.arm(:after_mission_verdict, action: {:send, self()})
    Faults.point(:after_mission_verdict, %{verdict: "met"})
    Faults.point(:after_mission_verdict, %{verdict: "met"})
    assert_received {:fault, :after_mission_verdict, %{verdict: "met"}}
    refute_received {:fault, :after_mission_verdict, _}
  end

  test "nth: the point fires on the nth arrival only" do
    :ok = Faults.arm(:after_invocation_commit_before_wake, action: {:send, self()}, nth: 3)
    for n <- 1..5, do: Faults.point(:after_invocation_commit_before_wake, %{n: n})
    assert_received {:fault, :after_invocation_commit_before_wake, %{n: 3}}
    refute_received {:fault, :after_invocation_commit_before_wake, _}
  end

  test ":mid_execute fires on the first invocation execute span, not on other spans" do
    :ok = Faults.arm(:mid_execute, action: {:send, self()})
    :telemetry.execute([:ash_agent, :invocation, :execute, :stop], %{}, %{})
    :telemetry.execute([:ash_agent, :run, :step, :start], %{}, %{})
    refute_received {:fault, :mid_execute, _}

    :telemetry.execute([:ash_agent, :invocation, :execute, :start], %{}, %{a: 1})
    :telemetry.execute([:ash_agent, :invocation, :execute, :start], %{}, %{a: 2})
    assert_received {:fault, :mid_execute, %{a: 1}}
    refute_received {:fault, :mid_execute, _}
  end

  test ":inside_scheduler_job fires for a trigger scheduler's job, not for a step worker's" do
    :ok = Faults.arm(:inside_scheduler_job, action: {:send, self()})
    step_worker = Oban.Worker.to_string(Harness.Execution.Run.AshOban.Worker.Step)
    scheduler = Oban.Worker.to_string(Harness.Execution.Run.AshOban.Scheduler.Step)

    :telemetry.execute([:oban, :job, :start], %{}, %{job: %Oban.Job{id: 1, worker: step_worker}})
    refute_received {:fault, :inside_scheduler_job, _}

    :telemetry.execute([:oban, :job, :start], %{}, %{job: %Oban.Job{id: 2, worker: scheduler}})
    assert_received {:fault, :inside_scheduler_job, %{worker: ^scheduler, job_id: 2}}
  end

  test ":inside_scheduler_job with workers: stops only inside the named sweep" do
    step = Oban.Worker.to_string(Harness.Execution.Run.AshOban.Scheduler.Step)
    reconcile = Oban.Worker.to_string(Harness.Execution.Invocation.AshOban.Scheduler.Reconcile)
    :ok = Faults.arm(:inside_scheduler_job, action: {:send, self()}, workers: [step])

    :telemetry.execute([:oban, :job, :start], %{}, %{job: %Oban.Job{id: 1, worker: reconcile}})
    refute_received {:fault, :inside_scheduler_job, _}

    :telemetry.execute([:oban, :job, :start], %{}, %{job: %Oban.Job{id: 2, worker: step}})
    assert_received {:fault, :inside_scheduler_job, %{job_id: 2}}
  end

  test ":after_record_step_before_enqueue fires on an :execute insert made inside a step, not before" do
    :ok = Faults.arm(:after_record_step_before_enqueue, action: {:send, self()})
    step_worker = Oban.Worker.to_string(Harness.Execution.Run.AshOban.Worker.Step)
    execute_worker = Oban.Worker.to_string(Harness.Execution.Invocation.AshOban.Worker.Execute)

    insert = fn worker ->
      :telemetry.execute([:oban, :engine, :insert_job, :start], %{}, %{
        changeset: Oban.Job.new(%{}, worker: worker)
      })
    end

    # Outside any step (the run's start, a wake after a commit): never.
    insert.(execute_worker)
    refute_received {:fault, :after_record_step_before_enqueue, _}

    # Inside a step, another worker's job is not the one.
    :telemetry.execute([:ash_agent, :run, :step, :start], %{}, %{})
    insert.(step_worker)
    refute_received {:fault, :after_record_step_before_enqueue, _}

    insert.(execute_worker)
    assert_received {:fault, :after_record_step_before_enqueue, _}

    # Once the step is over the point is quiet again.
    :telemetry.execute([:ash_agent, :run, :step, :stop], %{}, %{})
    insert.(execute_worker)
    refute_received {:fault, :after_record_step_before_enqueue, _}
  end
end
