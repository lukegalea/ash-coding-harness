defmodule Harness.Loop.ObjectionsRecordTest do
  @moduledoc """
  A gate's decision is kept as a row when it raised something, and not when it let the call go.
  SYNTHETIC data only.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias Harness.Loop.{ObjectionDecision, Objections}

  @owner Harness.Execution.Identity.owner_actor()

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  defp rows(run_id) do
    Harness.Objection |> Ash.Query.filter(run_id == ^run_id) |> Ash.read!(authorize?: false)
  end

  test "an allow and a missing decision write nothing" do
    run_id = Ecto.UUID.generate()
    ctx = %{run_id: run_id, gate: "ash_dsl_fast_file"}

    assert Objections.record(nil, ctx) == :ok
    assert Objections.record(%ObjectionDecision{action: :allow}, ctx) == :ok
    assert rows(run_id) == []
  end

  test "a nudge is an open objection the run may go on past; a block says it may not" do
    run_id = Ecto.UUID.generate()
    ctx = %{run_id: run_id, gate: "ash_dsl_fast_file"}

    nudge = %ObjectionDecision{
      action: :nudge,
      path: "lib/a.ex",
      markers: ["actions do"],
      additional_context: "use the Ash tools"
    }

    block = %ObjectionDecision{action: :block, path: "lib/b.ex", reason: "not allowed"}

    assert {:ok, %{severity: :nudge}} = Objections.record(nudge, ctx, actor: @owner)
    assert {:ok, %{severity: :block}} = Objections.record(block, ctx, actor: @owner)

    assert [first, second] = Enum.sort_by(rows(run_id), & &1.path)

    assert %{
             status: :open,
             path: "lib/a.ex",
             markers: ["actions do"],
             reason: "use the Ash tools",
             gate: "ash_dsl_fast_file"
           } = first

    assert %{status: :open, reason: "not allowed"} = second
  end

  test "heeding closes it; setting a block aside needs a reason" do
    run_id = Ecto.UUID.generate()

    {:ok, objection} =
      Objections.record(
        %ObjectionDecision{action: :block, reason: "no"},
        %{run_id: run_id, gate: "g"},
        actor: @owner
      )

    assert {:error, _} = Ash.update(objection, %{}, action: :override, actor: @owner)
    assert {:ok, %{status: :heeded}} = Ash.update(objection, %{}, action: :heed, actor: @owner)
    assert {:error, _} = Ash.update(objection, %{}, action: :heed, actor: @owner)
  end
end
