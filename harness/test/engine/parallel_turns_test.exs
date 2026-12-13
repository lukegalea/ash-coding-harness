defmodule Harness.Engine.ParallelTurnsTest do
  @moduledoc """
  Engine layer, the lost wake-up, on the real Oban engine with every backstop off.

  A model turn opens several tool calls; each is an `execute` job; each invocation's transaction wakes the run
  by a unique `:step` insert that Oban refuses when a job already waits or a sibling's insert is in flight.
  The job that stands in for them can read the run before the last sibling has committed and end `:skipped`:
  nothing is left to wake the run.

    * the smoke (in the gate): a four-call turn whose LAST invocation commits only after the run's waiting `:step`
      job has run on the real queue, made deterministic with queue pauses and one held commit; the run must
      still be woken;
    * `:engine`: turns of 2 to 6 parallel calls, 25 runs in a row, left to race naturally.

  Both end with `Harness.RunInvariants` (strict `:wake_gap` included); a run that is not woken is reported
  `parked` with its journal.
  """
  use Harness.EngineCase, async: false

  @repeat 25
  @sizes [2, 3, 4, 5, 6]

  defp glob(id, pattern), do: {id, "glob", %{"input" => %{"pattern" => pattern}}}
  defp turn(n), do: {:tools, for(i <- 1..n, do: glob("call_#{i}", "f#{i}.txt"))}
  defp files, do: Map.new(1..6, &{"f#{&1}.txt", "x\n"})

  test "the last call of a four-call turn commits after the run's waiting step job has run: the run is woken anyway" do
    fx = fixture!(files())
    n = 4

    # The execute queue is held back so the four calls start together and every wake-up of the turn meets the
    # waiting step job; the step queue is held back so that job stays waiting until the test says so.
    :ok = Oban.pause_queue(Oban, queue: :execute, local_only: true)
    run = start_run!(fx, [turn(n), {:text, "SYNTHETIC: done"}])

    wait_until(
      "four invocations ready and the step queue drained",
      fn ->
        length(invocations(run)) == n and Enum.all?(invocations(run), &(&1.status == :ready)) and
          pending_step_jobs(run) == []
      end,
      run: run
    )

    :ok = Oban.pause_queue(Oban, queue: :step, local_only: true)
    hold_commit_of_conflict(n - 1)
    :ok = Oban.resume_queue(Oban, queue: :execute, local_only: true)

    # The last call's transaction is open, right after its in-transaction wake-up insert (refused: a step job
    # waits); the other three are final and left exactly that one job.
    assert_receive {:held, held}, 30_000

    wait_until(
      "three invocations final, one step job waiting",
      fn ->
        Enum.count(invocations(run), &(&1.status == :succeeded)) == n - 1 and
          match?([%{state: "available"}], pending_step_jobs(run))
      end,
      run: run
    )

    # The waiting job runs on the real queue now, finds the last call still open, and ends.
    :ok = Oban.resume_queue(Oban, queue: :step, local_only: true)

    wait_until("the waiting step job ran and ended", fn -> pending_step_jobs(run) == [] end,
      run: run
    )

    assert Enum.count(invocations(run), &(&1.status == :succeeded)) == n - 1

    send(held, :commit)

    run = await_terminal!(run)
    assert run.status == :completed
    assert Enum.all?(invocations(run), &(&1.status == :succeeded))
    assert_invariants!(run)
  end

  @tag :engine
  test "turns of 2 to 6 parallel calls, #{@repeat} runs, no backstop: every run is woken and finishes" do
    fx = fixture!(files())

    for i <- 1..@repeat do
      n = Enum.at(@sizes, rem(i, length(@sizes)))
      run = start_run!(fx, [turn(n), {:text, "SYNTHETIC: done #{i}"}], "SYNTHETIC: go #{i}")
      run = await_terminal!(run, label: "round #{i} of #{@repeat}, #{n} calls")

      assert run.status == :completed, "run #{i} (#{n} calls) ended #{run.status}"
      assert length(invocations(run)) == n
      assert_invariants!(run)
    end
  end

  @tag :engine
  test "the :step sweep heals a wake-up that was lost, and the strict wake-gap check still names it" do
    fx = fixture!(files())
    n = 3

    # A lost wake-up, made on purpose: the turn finishes with the step queue held back, then the jobs that were
    # enqueued for it are removed (what Oban's refused unique insert leaves behind: nothing).
    :ok = Oban.pause_queue(Oban, queue: :execute, local_only: true)
    run = start_run!(fx, [turn(n), {:text, "SYNTHETIC: done"}])

    wait_until(
      "three invocations ready and the step queue drained",
      fn ->
        length(invocations(run)) == n and Enum.all?(invocations(run), &(&1.status == :ready)) and
          pending_step_jobs(run) == []
      end,
      run: run
    )

    :ok = Oban.pause_queue(Oban, queue: :step, local_only: true)
    :ok = Oban.resume_queue(Oban, queue: :execute, local_only: true)

    # (the execute jobs have ended: the notifier's insert runs inside the job, after the commit)
    wait_until(
      "every execute job ended and a step job waits",
      fn ->
        executes = Enum.filter(jobs_of(run.id), &String.ends_with?(&1.worker, "Worker.Execute"))

        length(executes) == n and Enum.all?(executes, &(&1.state == "completed")) and
          pending_step_jobs(run) != []
      end,
      run: run
    )

    Harness.Repo.query!("DELETE FROM oban_jobs WHERE worker = $1 AND state = 'available'", [
      Oban.Worker.to_string(Harness.Execution.Run.AshOban.Worker.Step)
    ])

    :ok = Oban.resume_queue(Oban, queue: :step, local_only: true)
    assert {:parked, _report} = await_run(run)

    # The backstop, run once on purpose: the run completes.
    :ok = sweep(:step)
    run = await_terminal!(run)
    assert run.status == :completed

    # ... and the run holds every invariant EXCEPT the strict one, which says the sweep did it.
    :ok = await_idle(run)

    assert [{:wake_gap, message}] =
             RunInvariants.violations(run,
               wake_gap: true,
               model_calls: ScriptedModel.times(run.id)
             )

    assert message =~ "inserted by the :step sweep"
  end

  # The `nth` in-transaction `:step` insert of an invocation's wake-up that Oban REFUSED (a unique conflict:
  # the winner's job exists or its insert is in flight, so this one inserted nothing) blocks right after the
  # insert, its transaction open, until the test sends `:commit` to the pid it was told about. Its wake-up is
  # then the one nothing else stands in for.
  defp hold_commit_of_conflict(nth) do
    test = self()
    counter = :counters.new(1, [])
    handler = "parallel-turns-#{System.unique_integer([:positive])}"
    step_worker = Oban.Worker.to_string(Harness.Execution.Run.AshOban.Worker.Step)

    :telemetry.attach(
      handler,
      [:oban, :engine, :insert_job, :stop],
      fn _event, _measurements, meta, _config ->
        if Ecto.Changeset.get_field(meta.changeset, :worker) == step_worker and
             match?(%{job: %{conflict?: true}}, meta) and Harness.Repo.in_transaction?() do
          :counters.add(counter, 1, 1)

          if :counters.get(counter, 1) == nth do
            send(test, {:held, self()})

            receive do
              :commit -> :ok
            after
              30_000 -> :timeout
            end
          end
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
  end

  defp pending_step_jobs(run) do
    worker = Oban.Worker.to_string(Harness.Execution.Run.AshOban.Worker.Step)

    run.id
    |> jobs_of()
    |> Enum.filter(
      &(&1.worker == worker and &1.state in ["available", "scheduled", "retryable", "executing"])
    )
  end
end
