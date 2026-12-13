defmodule Harness.Execution.WakeAfterCommit do
  @moduledoc """
  Wakes a run once the commit that finished one of its tool calls' invocations is visible.

  The vendor's `AshAgent.Run.Changes.Wake` enqueues the run's `:step` job inside the
  transaction that makes the invocation final. Two things in Oban turn that into a lost
  wake-up when several invocations of one turn finish within milliseconds of each other
  (the parallel `glob`/`read` batches a model opens a run with):

    * the `:step` worker is unique while a job waits, and Oban's unique insert takes
      `pg_try_advisory_xact_lock` on the job's key: a second inserter whose transaction
      overlaps the first one's is told "conflict" and **inserts nothing**, on the
      assumption that the other transaction's job will cover it;
    * that job is only visible when ITS transaction commits, and a worker can fetch it
      and read `needs_step` before the sibling transactions have committed: it sees an
      open invocation and ends `:skipped`.

  The sibling's wake was dropped in favour of a job that did not know about it, so nothing
  is enqueued for the last invocation to finish, and the run waits (`waiting`, every
  invocation final, `needs_step` true) for the minutely `:step` sweep. Over one host's
  whole model-call journal that happened to 1 in 50 two-call turns, 2 in 5 three-call
  turns and 6 in 7 four-call turns, each costing the sweep's 0-60 s (mean about 34 s);
  with the sweep itself dead (an orphaned scheduler job, `Harness.Oban.SchedulerRescue`),
  the run waited for its 45-minute deadline.

  This notifier enqueues the wake after the outermost transaction has committed (Ash holds
  an action's notifications until then, also when the invocation is completed inside the
  executor's transaction with its target's effect). Any `:step` job it then meets, in a
  unique state or behind the advisory lock, was inserted by a transaction that is no
  older than this commit, so that job starts after the invocation is final and reads it
  so. A job that already ran is not a unique state, and a new one is inserted. The
  vendor's in-transaction `Wake` stays (the vendor's verifier requires it, and it is the
  atomic one: a wake that does not depend on this process surviving the commit); a second
  wake costs, at worst, a job that ends `:skipped` before any model call.
  """
  use Ash.Notifier

  alias Harness.Execution.Run

  # The vendor's own list (`AshAgent.Run.Changes.Wake`, `Stepper`): the statuses the run's
  # `needs_step` no longer waits on.
  @final [:succeeded, :failed, :rejected, :stale, :cancelled]

  @impl true
  def requires_original_data?(_resource, _action), do: true

  # An invocation that is final now and was not before (on create, a request refused as it
  # is made). A row that was already final (a replayed callback) changes no state and wakes
  # nothing.
  @impl true
  def notify(%Ash.Notifier.Notification{
        data: %{run_id: run_id} = invocation,
        changeset: changeset
      })
      when is_binary(run_id) do
    if invocation.status in @final and changeset.data.status not in @final do
      # Chaos suite kill point (`Harness.Faults`): the commit is visible, the wake is not sent.
      Harness.Faults.point(:after_invocation_commit_before_wake, %{run_id: run_id})
      AshAgent.Run.Enqueue.wake(Run, run_id, changeset.tenant)
    end

    :ok
  end

  def notify(_notification), do: :ok
end
