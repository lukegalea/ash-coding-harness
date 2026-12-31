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

  defp git!(dir, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com" | args],
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  defp snapshot(dir) do
    %{
      status: git!(dir, ["status", "--porcelain=v1", "-uall", "--ignored"]),
      diff: git!(dir, ["diff", "--no-ext-diff"]),
      index: git!(dir, ["diff", "--cached", "--no-ext-diff"]),
      files: File.ls!(dir) |> Enum.sort()
    }
  end

  test "the starting check never writes into the agent's workspace" do
    dir = Harness.TestTmp.dir("starting-copy-command")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/keep.txt"), "keep\n")
    on_exit(fn -> File.rm_rf!(dir) end)
    git!(dir, ["init", "-q"])
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-qm", "base"])
    before = snapshot(dir)

    command =
      "sh -c 'echo x > outside.txt; echo y > lib/left.txt; echo z >> lib/keep.txt; exit 1'"

    result = StartingCheck.run(task(command), dir, closed_view: false)

    assert result["result"] == "failed"
    assert snapshot(dir) == before
  end

  test "a check that fails half way leaves the workspace unchanged" do
    dir = Harness.TestTmp.dir("starting-copy-halfway")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    File.write!(Path.join(dir, "keep.txt"), "keep\n")
    git!(dir, ["init", "-q"])
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-qm", "base"])
    before = snapshot(dir)

    result = StartingCheck.run(task("echo made > made.txt; false"), dir, closed_view: false)

    assert result["result"] == "failed"
    assert snapshot(dir) == before
  end

  test "an ExUnit starting check runs in a copy and passes without touching the workspace" do
    dir = Harness.TestTmp.dir("starting-copy-exunit")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "test"))
    on_exit(fn -> File.rm_rf!(dir) end)

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule CopyExUnit.MixProject do
      use Mix.Project
      def project, do: [app: :copy_exunit, version: "0.1.0", elixir: "~> 1.20"]
    end
    """)

    File.write!(
      Path.join(dir, "lib/copy_exunit.ex"),
      "defmodule CopyExUnit do\n  def value, do: :ok\nend\n"
    )

    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(dir, "test/copy_test.exs"), """
    defmodule CopyTest do
      use ExUnit.Case
      test "works" do
        assert CopyExUnit.value() == :ok
      end
    end
    """)

    git!(dir, ["init", "-q"])
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-qm", "base"])
    base = git!(dir, ["rev-parse", "HEAD"])
    before = snapshot(dir)

    {:ok, task} =
      Task.parse("""
      ---
      title: ExUnit starting check
      scope:
        - lib/**
        - test/**
      exunit:
        suite: unit
        test: test/copy_test.exs::works
      ---
      Keep the test passing.
      """)

    result = StartingCheck.run(task, %{path: dir, base: base}, closed_view: false)

    assert result["result"] == "passed"
    assert snapshot(dir) == before
  end

  test "a check that cannot be copied records not_known and never runs in place" do
    missing =
      Path.join(System.tmp_dir!(), "no-such-workspace-#{System.unique_integer([:positive])}")

    result = StartingCheck.run(task("echo mutated > mutated.txt"), missing, closed_view: false)
    assert result["result"] == "not_known"
    refute File.exists?(Path.join(missing, "mutated.txt"))
  end
end
