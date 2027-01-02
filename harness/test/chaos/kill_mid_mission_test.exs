Code.require_file("support/chaos.exs", __DIR__)

defmodule Harness.Chaos.KillMidMissionTest do
  @moduledoc """
  Mission mid-flight durability: a run under an approved mission is stopped at
  `:after_mission_verdict` — the done-condition has decided the verdict and the run's terminal
  write has not committed — and a new BEAM on the same database must land the mission's verdict
  alone: the run `completed`, the verdict `met`, every `Harness.RunInvariants` property intact.

  One test, its own database; the same recovery as `KillAtCommitTest` (the lease, the sweeps,
  `SchedulerRescue`), nothing nudged by the test.

  Run: `mix test --only chaos test/chaos/kill_mid_mission_test.exs`.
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

  @tag point: :after_mission_verdict
  test "a mission run killed after its verdict is decided lands the verdict after recovery", %{
    db: db
  } do
    Scenario.kill_and_recover_mission(db, :after_mission_verdict)
  end
end
