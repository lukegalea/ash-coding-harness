defmodule Harness.Contracts.ObanEngineTest do
  @moduledoc """
  How Oban's engine answers a unique insert while another transaction holds the same unique key
  (docs/design/test-suite/contracts.md vendor half), pinned at the `oban` version below (`mix.lock`).

  `Oban.Engines.Basic` takes a transaction-scoped advisory lock for a unique job's key with
  `pg_try_advisory_xact_lock`: **non-blocking**. When another open transaction holds it (it inserted the
  same unique job and has not committed), the insert does not wait and does not fail: it returns
  `{:ok, %Oban.Job{conflict?: true}}` and inserts nothing. A caller that reads that as "a job is queued"
  is wrong for as long as the other transaction is open, and wrong for good if it rolls back. That is the
  lost wake-up of docs/design/parked-runs.md: sibling invocations finishing in overlapping transactions each enqueued the run's
  `:step` job; all but the first got a conflict and nothing.

  Only the real engine does this (`testing: :disabled`). The suite's own Oban is `:manual`, where
  `acquire_lock/2` is a no-op (`deps/oban/lib/oban/engines/basic.ex`): there, two overlapping unique inserts
  both land. The tests below run both modes on the same two overlapping transactions, over the suite's
  running Oban configuration switched to the real mode for the call (no second Oban is started), so a
  change in either answer shows up here and not as a heisenbug in a run. Two database connections,
  no sleeps: the lock is `try`, so the second insert answers at once.

  After a bump, read the Oban changelog, run `mix test --only contract`, then update `pins/0`.
  """
  use ExUnit.Case, async: false

  @moduletag :contract

  import Ecto.Query, only: [from: 2]

  alias Harness.Repo

  @doc "The versions this file was written against (`Harness.Contracts.PinsTest` compares them with `mix.lock`)."
  def pins, do: [oban: "2.24.2"]

  defmodule Worker do
    @moduledoc false
    # Unique like the run's step worker: one waiting job per key, not unique while it executes.
    use Oban.Worker,
      queue: :default,
      unique: [period: :infinity, states: [:available, :scheduled, :retryable]]

    @impl Oban.Worker
    def perform(_job), do: :ok
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  setup do
    token = Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

    on_exit(fn ->
      Repo.delete_all(
        from(j in Oban.Job,
          where:
            j.worker == ^Oban.Worker.to_string(Worker) and
              fragment("?->>'token' = ?", j.args, ^token)
        )
      )
    end)

    %{token: token}
  end

  # The suite's running Oban configuration; `mode` picks the engine behaviour for the call.
  defp conf(:real), do: %{Oban.config() | testing: :disabled, insert_trigger: false}
  defp conf(:manual), do: %{Oban.config() | insert_trigger: false}

  defp insert(conf, token), do: Oban.Engine.insert_job(conf, Worker.new(%{"token" => token}), [])

  defp rows(token),
    do:
      Repo.all(
        from(j in Oban.Job,
          where:
            j.worker == ^Oban.Worker.to_string(Worker) and
              fragment("?->>'token' = ?", j.args, ^token),
          select: {j.id, j.state}
        )
      )

  # Transaction A inserts the unique job and stays open; transaction B (another process, another
  # connection) inserts the same unique job; then A commits. Returns {a, b} (what each insert answered).
  defp overlap(mode, token) do
    {:ok, {a, b}} =
      Repo.transaction(fn ->
        {:ok, a} = insert(conf(mode), token)

        b =
          Task.async(fn -> Repo.transaction(fn -> insert(conf(mode), token) end) end)
          |> Task.await(10_000)

        {a, b}
      end)

    {a, b}
  end

  test "the suite's own Oban is manual, which is why it cannot see this (the engine takes no lock there)",
       %{token: token} do
    assert Oban.config().testing == :manual

    {a, {:ok, {:ok, b}}} = overlap(:manual, token)

    refute a.conflict?

    refute b.conflict?,
           "manual mode answered a conflict: it now takes the advisory lock, the suite can see the lost wake-up"

    assert [_, _] = rows(token), "both overlapping inserts must land in manual mode"
  end

  test "the real engine answers a conflict to the second of two overlapping inserts, and inserts nothing",
       %{token: token} do
    {a, {:ok, {:ok, b}}} = overlap(:real, token)

    refute a.conflict?
    assert a.id, "the first insert must persist a job"

    assert b.conflict?, "the second overlapping unique insert was not answered as a conflict"

    assert b.id == nil,
           "the conflicting insert answered a persisted job: Oban now waits for the lock (re-read docs/design/parked-runs.md)"

    assert [{id, "available"}] = rows(token)
    assert id == a.id, "exactly one job exists after both commit: the first one's"
  end

  test "once the first transaction has committed, the same insert conflicts with that job instead",
       %{token: token} do
    {:ok, {:ok, first}} = Repo.transaction(fn -> insert(conf(:real), token) end)

    assert {:ok, second} = insert(conf(:real), token)
    assert second.conflict?
    assert second.id == first.id
    assert [_] = rows(token)
  end
end
