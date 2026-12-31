defmodule Harness.Mission.TaskTestTest do
  use ExUnit.Case, async: true

  alias Harness.Mission.TaskTest

  defp criterion(observe), do: %{"id" => "c", "observe" => observe}

  test "the command is the task-test probe's, wherever that criterion sits" do
    criteria = [
      criterion([%{"type" => "footprint", "within" => ["lib/**"]}]),
      criterion([
        %{"type" => "probe", "check" => "task-test", "command" => "python3 -m unittest"}
      ])
    ]

    assert TaskTest.command(criteria) == "python3 -m unittest"
  end

  test "a mission with no such probe has no command, and a blank one counts as none" do
    assert TaskTest.command(nil) == nil

    assert TaskTest.command([
             criterion([%{"type" => "probe", "check" => "other", "command" => "x"}])
           ]) == nil

    assert TaskTest.command([
             criterion([%{"type" => "probe", "check" => "task-test", "command" => "  "}])
           ]) == nil
  end

  test "a run without a mission has none" do
    assert TaskTest.for_run(nil) == nil
  end

  test "an exunit task's mission yields its check spec with the workspace base" do
    task_md = """
    ---
    title: Fix add
    scope:
    - lib/**
    exunit:
      suite: unit
      test: test/calc_test.exs::adds two numbers
    ---
    Fix Calc.add.
    """

    assert {:ok, task} = Harness.Drive.Task.parse(task_md)
    mission = Harness.Drive.Task.to_item(task, "practice")

    assert %{
             "id" => "task-exunit",
             "kind" => "exunit",
             "suite" => "unit",
             "test" => "test/calc_test.exs::adds two numbers",
             "base" => "main"
           } =
             mission
             |> Harness.Mission.DoneCondition.check_specs("main")
             |> Enum.find(&(&1["kind"] == "exunit"))
  end
end
