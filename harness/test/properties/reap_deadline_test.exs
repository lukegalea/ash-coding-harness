Code.require_file("../support/run_machine.exs", __DIR__)

defmodule Harness.Properties.ReapDeadlineTest do
  @moduledoc """
  The example behind the first thing the stateful run machine found (`run_machine_test.exs`, nightly; docs/design/test-suite/properties.md): the deadline reaper failed a run that was `waiting` on tool calls
  and left the calls that had not started `ready`. A run that ends without finishing cancels them
  (`AshAgent.Run.Changes.CancelInvocations`, as `request_cancel` and a failed `record_step` do); the host's
  `reap_deadline` lacked the change, so a worker could still run the tool, writing into the workspace of a run
  that had already failed. Kept in the gate because it is cheap (one real run, a few rows) and exact: the
  property finds this kind of thing, the example keeps this one found.
  """

  use ExUnit.Case, async: false

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias Harness.Execution.{DeadlineReaper, Identity, Invocation, Run}
  alias Harness.RunInvariants
  alias Harness.TestSupport.RunMachine
  alias Harness.TestSupport.ScriptedModel

  require Ash.Query

  @owner Identity.owner_actor()

  setup_all do
    RunMachine.fixture!()
  end

  test "reaping a waiting run cancels the tool calls that have not started and leaves the finished one",
       ctx do
    ScriptedModel.script!([RunMachine.tool_turn(1, 3), {:text, "SYNTHETIC: done"}])
    run = RunMachine.start!(ctx)
    on_exit(fn -> RunMachine.cleanup(run.id) end)

    assert {:ok, :waiting} = Stepper.step(Run, run.id, actor: @owner)
    [first | _rest] = invocations(run.id)
    assert {:ok, :succeeded} = Executor.execute(Invocation, first.id, actor: @owner)

    Ecto.Adapters.SQL.query!(
      Harness.Repo,
      "UPDATE runs SET deadline_at = now() - interval '1 minute' WHERE id = $1",
      [Ecto.UUID.dump!(run.id)]
    )

    assert run.id in DeadlineReaper.reap()

    assert %{status: :failed, error_code: "deadline_exceeded"} =
             Ash.get!(Run, run.id, actor: @owner)

    assert [:succeeded, :cancelled, :cancelled] ==
             run.id |> invocations() |> Enum.map(& &1.status)

    assert [] == RunInvariants.violations(run.id)
  end

  defp invocations(run_id) do
    Invocation
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(tool_call_id: :asc)
    |> Ash.read!(actor: @owner)
  end
end
