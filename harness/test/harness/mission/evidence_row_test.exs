defmodule Harness.Mission.EvidenceRowTest do
  @moduledoc """
  What the done-condition read is kept as a row (`Harness.Execution.Evidence`), not as a span:
  one row each time it is recorded, the newest the one a run was decided on, and nothing written to
  the run's trace.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Execution.Evidence
  alias Harness.Mission.Evidence, as: Record
  alias Harness.Repo
  alias Harness.Telemetry.Span

  @tree %{"commit" => String.duplicate("a", 40), "id" => String.duplicate("b", 40)}

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('evidence')") do
      {:ok, %{rows: [[nil]]}} -> raise "harness test database is not migrated (evidence missing)"
      _ -> :ok
    end
  end

  setup do
    run = %{id: Ecto.UUID.generate(), mission_id: Ecto.UUID.generate()}

    on_exit(fn ->
      Ecto.Adapters.SQL.query(Repo, "DELETE FROM evidence WHERE run_id = $1", [
        Ecto.UUID.dump!(run.id)
      ])
    end)

    %{run: run}
  end

  test "recording writes one row with the run, its mission, the checks and the tree", %{run: run} do
    checks = Record.stamp([%{"id" => "suite", "kind" => "test", "exit" => 0}])

    assert :ok = Record.record(run, checks, @tree)

    assert %Evidence{} = row = Record.latest(run.id)
    assert row.run_id == run.id
    assert row.mission_id == run.mission_id
    assert [%{"id" => "suite", "environment" => "test"}] = row.checks
    assert row.tree == @tree
    assert row.recorded_at
  end

  test "a dirty worktree records no tree", %{run: run} do
    assert :ok = Record.record(run, [], Record.tree(@tree, false))
    assert Record.latest(run.id).tree == nil
  end

  test "a run decided again keeps both rows, and the newest is the latest", %{run: run} do
    assert :ok = Record.record(run, [%{"id" => "first"}], nil)
    assert :ok = Record.record(run, [%{"id" => "second"}], nil)

    rows = Evidence |> Ash.Query.filter(run_id == ^run.id) |> Ash.read!(authorize?: false)
    assert length(rows) == 2
    assert [%{"id" => "second"}] = Record.latest(run.id).checks
  end

  test "a run with no evidence has none", %{run: _run} do
    assert Record.latest(Ecto.UUID.generate()) == nil
  end

  test "nothing is written to the run's trace", %{run: run} do
    assert :ok = Record.record(run, [], nil)
    trace = Harness.Telemetry.trace_id(run.id)

    assert [] =
             Span
             |> Ash.Query.filter(trace_id == ^trace and name == "mission.evidence")
             |> Ash.read!(authorize?: false)
  end
end
