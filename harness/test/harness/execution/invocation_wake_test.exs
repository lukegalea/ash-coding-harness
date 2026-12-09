defmodule Harness.Execution.InvocationWakeTest do
  use ExUnit.Case, async: true

  # A run whose tool call finished must be woken at once, not left for the
  # minutely :step sweep (the s30 l1 run lost 0-60 s per tool call to it).
  test "a final invocation wakes its run on create and on update" do
    wake =
      Harness.Execution.Invocation
      |> Ash.Resource.Info.changes()
      |> Enum.find(&match?({AshAgent.Run.Changes.Wake, _}, &1.change))

    assert wake, "AshAgent.Run.Changes.Wake is not attached to Harness.Execution.Invocation"
    {_, opts} = wake.change
    assert opts[:run] == Harness.Execution.Run
    assert Enum.sort(wake.on) == [:create, :update]
  end
end
