defmodule Harness.Drive.StartingCheckTest do
  use ExUnit.Case, async: false

  alias Harness.Drive.{StartingCheck, Task}

  defp task(test) do
    {:ok, task} =
      Task.parse("""
      ---
      title: Starting check
      test: #{test}
      scope:
        - lib/**
      ---
      Do the work.
      """)

    task
  end

  test "a passing command records passed with the exact note" do
    dir = Harness.TestTmp.dir("starting-pass")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    result = StartingCheck.run(task("true"), dir, closed_view: false)

    assert result["result"] == "passed"
    assert result["message"] == "this check already passed before the change"
    assert result["exit"] == 0

    view = StartingCheck.view(%{variables: StartingCheck.record(%{}, result)})
    assert view.result == "passed"
    assert view.message == "this check already passed before the change"
  end

  test "a failing command records failed" do
    dir = Harness.TestTmp.dir("starting-fail")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    result = StartingCheck.run(task("false"), dir, closed_view: false)

    assert result["result"] == "failed"
    assert result["message"] == "this check did not pass before the change"
  end

  test "a command that cannot run records not_known, never failed first" do
    dir = Harness.TestTmp.dir("starting-unknown")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    result = StartingCheck.run(task("no_such_command_xyz"), dir, closed_view: false)

    assert result["result"] == "not_known"
    assert result["message"] == "the starting-tree check result is not known"
  end

  test "a read-only task has no visible check and is not known" do
    {:ok, task} = Task.parse("---\nread_only: true\n---\nWhat is X?\n")
    result = StartingCheck.run(task, "/nonexistent-workspace", closed_view: false)

    assert result["result"] == "not_known"
  end

  test "a run with no stored starting check reports not_known" do
    assert %{result: "not_known", message: "the starting-tree check result is not known"} =
             StartingCheck.view(%{variables: %{}})
  end
end
