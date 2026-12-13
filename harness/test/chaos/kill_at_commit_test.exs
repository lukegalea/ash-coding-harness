Code.require_file("support/chaos.exs", __DIR__)

defmodule Harness.Chaos.KillAtCommitTest do
  @moduledoc """
  The durability claim, end to end: a run is mid-flight on a 3-call tool turn, the BEAM is stopped
  at a named code location (`Harness.Faults`), and a new BEAM on the same database carries the run
  to `completed` with the journal exactly once and every `Harness.RunInvariants` property intact,
  within a bounded time. One test per kill point; each has its own database.

  Recovery is the engine's own: the lease expiring (`StepLease`), the `:recover` / `:execute` /
  `:reconcile` / `:step` sweeps on the minutely cron, `SchedulerRescue` for a dead sweep. Nothing
  is nudged by the test. The model is `Harness.Chaos.StubModel`: synthetic, answers from the
  journal alone.

  Run: `mix test --only chaos test/chaos/kill_at_commit_test.exs`, one point with
  `mix test --only point:after_model_chunk` (scripts/chaos.sh).
  """
  use ExUnit.Case, async: true

  @moduletag :chaos
  @moduletag timeout: 1_200_000

  alias Harness.Chaos.{Database, Scenario}

  setup do
    db = Database.create!()
    on_exit(fn -> Database.drop!(db) end)
    %{db: db}
  end

  for point <- Harness.Faults.points() do
    @tag point: point
    test "a run on a 3-call turn resumes to completion after a kill at #{point}", %{db: db} do
      Scenario.kill_and_recover(db, unquote(point))
    end
  end
end
