defmodule Harness.Oban.SchedulerRescueTest do
  @moduledoc """
  A trigger's scheduler job is unique while `executing` (AshOban: `unique: [period: :infinity,
  states: :incomplete]`), so a BEAM that stops hard in the middle of one leaves a row that
  refuses every later cron tick's insert: that trigger is never swept again (a bench draw lost
  its `:step` and `:reconcile` sweeps this way, and the `:execute` sweep days before). This is
  that state in the database, made by hand, and the rescue that must lift it without touching
  a job that is really running.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  import Ecto.Query, only: [from: 2]

  alias Harness.Oban.SchedulerRescue
  alias Harness.Repo

  @step_scheduler "Harness.Execution.Run.AshOban.Scheduler.Step"
  @execute_scheduler "Harness.Execution.Invocation.AshOban.Scheduler.Execute"
  @step_worker "Harness.Execution.Run.AshOban.Worker.Step"
  @rescue_after :timer.minutes(5)

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('oban_jobs')::text", []) do
      {:ok, %{rows: [[found]]}} when found != nil ->
        :ok

      _ ->
        raise "harness test database is not migrated (oban_jobs missing): run `mix ecto.migrate`"
    end

    :ok
  end

  setup do
    clear()
    on_exit(&clear/0)
    %{conf: Oban.config(), workers: SchedulerRescue.scheduler_workers([Harness.Domain])}
  end

  test "an orphaned scheduler job stops the next sweep from being scheduled until it is rescued",
       %{conf: conf, workers: workers} do
    orphan_step = executing!(@step_scheduler, "step", minutes_ago(10))
    orphan_execute = executing!(@execute_scheduler, "execute", minutes_ago(90))

    # The hazard: the cron tick's insert of the next sweep is answered "conflict" and inserts nothing.
    assert {:ok, %{conflict?: true}} = insert(@step_scheduler)
    assert {:ok, %{conflict?: true}} = insert(@execute_scheduler)

    # A long step (a local 27B turn runs up to 30 minutes) is a legitimate `executing` job, and
    # not one of the schedulers: it is not what this rescues.
    long_step = executing!(@step_worker, "step", minutes_ago(25))

    rescued = SchedulerRescue.rescue_orphans(conf, workers, @rescue_after)
    assert Enum.sort(Enum.map(rescued, & &1.id)) == Enum.sort([orphan_step, orphan_execute])

    assert %{
             ^orphan_step => "cancelled",
             ^orphan_execute => "cancelled",
             ^long_step => "executing"
           } =
             states([orphan_step, orphan_execute, long_step])

    # The sweeps can be scheduled again.
    assert {:ok, %{conflict?: false}} = insert(@step_scheduler)
    assert {:ok, %{conflict?: false}} = insert(@execute_scheduler)
  end

  test "a scheduler job that has been executing for less than the rescue window is left alone",
       %{conf: conf, workers: workers} do
    young = executing!(@step_scheduler, "step", minutes_ago(4))

    assert [] = SchedulerRescue.rescue_orphans(conf, workers, @rescue_after)
    assert %{^young => "executing"} = states([young])
  end

  defp insert(worker), do: Oban.insert(Module.concat([worker]).new(%{}))

  defp minutes_ago(minutes),
    do: NaiveDateTime.add(NaiveDateTime.utc_now(), -minutes * 60, :second)

  defp executing!(worker, queue, attempted_at) do
    %{rows: [[id]]} =
      Ecto.Adapters.SQL.query!(
        Repo,
        """
        INSERT INTO oban_jobs (state, queue, worker, args, attempt, max_attempts, attempted_at, attempted_by)
        VALUES ('executing', $1, $2, '{}', 1, 1, $3, ARRAY['gone-node', 'gone-producer'])
        RETURNING id
        """,
        [queue, worker, attempted_at]
      )

    id
  end

  defp states(ids) do
    Repo.all(from(j in Oban.Job, where: j.id in ^ids, select: {j.id, j.state}))
    |> Map.new()
  end

  defp clear do
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM oban_jobs WHERE worker = ANY($1)", [
      [@step_scheduler, @execute_scheduler]
    ])

    Ecto.Adapters.SQL.query!(
      Repo,
      "DELETE FROM oban_jobs WHERE worker = $1 AND state = 'executing' AND args = '{}'",
      [@step_worker]
    )
  end
end
