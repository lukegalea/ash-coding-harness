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

    assert result["message"] ==
             "this check already passed before the change, so it cannot show that the change works"

    assert result["exit"] == 0

    view = StartingCheck.view(%{variables: StartingCheck.record(%{}, result)})
    assert view.result == "passed"

    assert view.message ==
             "this check already passed before the change, so it cannot show that the change works"
  end

  test "the override from the task rides on the starting-check result" do
    dir = Harness.TestTmp.dir("starting-override")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, task} =
      Task.parse("""
      ---
      title: Override
      test: true
      scope:
        - lib/**
      check_already_passes: refactoring: move the helper
      ---
      Move the helper.
      """)

    result = StartingCheck.run(task, dir, closed_view: false)
    assert result["override"] == %{"kind" => "refactoring", "reason" => "move the helper"}

    view = StartingCheck.view(%{variables: StartingCheck.record(%{}, result)})
    assert view.override == %{kind: "refactoring", reason: "move the helper"}
  end

  test "a declared regression override is recorded as not_run and the command does not run" do
    dir = Harness.TestTmp.dir("starting-declared")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, task} =
      Task.parse("""
      ---
      title: Backlog item
      test: touch started.marker
      scope:
        - lib/**
      check_already_passes: regression: the repository gate is the done check; a person accepts the diff
      ---
      Do the ticket.
      """)

    result = StartingCheck.run(task, dir, closed_view: false)
    assert result["result"] == "not_run"
    assert result["message"] =~ "not run before the change"
    assert result["override"]["kind"] == "regression"
    refute File.exists?(Path.join(dir, "started.marker"))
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
    missing = Path.join(Harness.TestTmp.dir("starting-copy-missing"), "no-such-workspace")

    result = StartingCheck.run(task("echo mutated > mutated.txt"), missing, closed_view: false)
    assert result["result"] == "not_known"
    refute File.exists?(Path.join(missing, "mutated.txt"))
  end

  defp linked_repo!(name) do
    root = Harness.TestTmp.dir("starting-linked-#{name}")
    repo = Path.join(root, "repo")
    wt = Path.join(root, "wt")
    File.mkdir_p!(Path.join(repo, "lib"))
    File.write!(Path.join(repo, "lib/keep.txt"), "keep\n")
    on_exit(fn -> File.rm_rf!(root) end)

    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-qm", "base"])
    git!(repo, ["worktree", "add", "-q", "-b", "side", wt, "main"])
    :ok = Harness.Execution.WorkspaceGit.remember(wt)
    {root, repo, wt}
  end

  defp linked_snapshot(wt) do
    index = git!(wt, ["rev-parse", "--git-path", "index"])
    config = git!(wt, ["rev-parse", "--git-path", "config"])

    %{
      head: git!(wt, ["rev-parse", "HEAD"]),
      branch: git!(wt, ["rev-parse", "--abbrev-ref", "HEAD"]),
      refs: git!(wt, ["for-each-ref"]),
      index: :crypto.hash(:sha256, File.read!(Path.expand(index, wt))),
      status: git!(wt, ["status", "--porcelain=v1", "-uall"]),
      stash: git!(wt, ["stash", "list"]),
      config: :crypto.hash(:sha256, File.read!(Path.expand(config, wt))),
      diff: git!(wt, ["diff", "--no-ext-diff"]),
      cached: git!(wt, ["diff", "--cached", "--no-ext-diff"])
    }
  end

  test "a linked worktree copy keeps git state changes in the copy in both views" do
    {_root, _repo, wt} = linked_repo!("commands")
    git!(wt, ["config", "user.name", "writer"])
    git!(wt, ["config", "user.email", "writer@example.test"])

    commands = [
      "echo x > new.txt; git add -A",
      "echo x > commit.txt && git add -A && git -c user.name=t -c user.email=t@x commit -qm c",
      "git checkout -q -b other",
      "git config --local foo.bar baz"
    ]

    closed_available = Harness.Execution.ClosedChildView.available?()

    for closed <- [false, true],
        closed == false or closed_available,
        command <- commands do
      before = linked_snapshot(wt)
      result = StartingCheck.run(task(command), wt, closed_view: closed)

      if not closed do
        assert result["result"] == "passed",
               "command #{inspect(command)} closed=#{closed} returned #{inspect(result)}"
      else
        assert result["result"] != "not_known"
      end

      assert linked_snapshot(wt) == before,
             "command #{inspect(command)} closed=#{closed} changed the real worktree"
    end
  end

  test "a linked worktree ExUnit check reads its base commit from the copy" do
    root = Harness.TestTmp.dir("starting-linked-exunit")
    repo = Path.join(root, "repo")
    wt = Path.join(root, "wt")
    File.mkdir_p!(Path.join(repo, "lib"))
    File.mkdir_p!(Path.join(repo, "test"))
    on_exit(fn -> File.rm_rf!(root) end)

    File.write!(Path.join(repo, "mix.exs"), """
    defmodule LinkedExUnit.MixProject do
      use Mix.Project
      def project, do: [app: :linked_exunit, version: "0.1.0", elixir: "~> 1.20"]
    end
    """)

    File.write!(
      Path.join(repo, "lib/linked_exunit.ex"),
      "defmodule LinkedExUnit do\n  def value, do: :ok\nend\n"
    )

    File.write!(Path.join(repo, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(repo, "test/linked_test.exs"), """
    defmodule LinkedTest do
      use ExUnit.Case
      test "works" do
        assert LinkedExUnit.value() == :ok
      end
    end
    """)

    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-qm", "base"])
    git!(repo, ["worktree", "add", "-q", "-b", "side", wt, "main"])
    :ok = Harness.Execution.WorkspaceGit.remember(wt)
    base = git!(wt, ["rev-parse", "HEAD"])
    before = linked_snapshot(wt)

    {:ok, exunit_task} =
      Task.parse("""
      ---
      title: Linked ExUnit starting check
      scope:
        - lib/**
        - test/**
      exunit:
        suite: unit
        test: test/linked_test.exs::works
      ---
      Keep the test passing.
      """)

    result = StartingCheck.run(exunit_task, %{path: wt, base: base}, closed_view: false)
    assert result["result"] == "passed"
    assert linked_snapshot(wt) == before
  end

  test "the copy parent is mode 0700 and file times are kept" do
    dir = Harness.TestTmp.dir("starting-copy-meta")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    file = Path.join(dir, "kept.txt")
    File.write!(file, "keep\n")
    time = {{2020, 1, 2}, {3, 4, 5}}
    File.touch!(file, time)

    {:ok, copy} = Harness.Drive.ThrowawayCopy.copy(dir)
    on_exit(fn -> Harness.Drive.ThrowawayCopy.remove(copy) end)

    parent = Path.dirname(copy)
    assert Bitwise.band(File.stat!(parent).mode, 0o077) == 0
    assert File.stat!(Path.join(copy, "kept.txt")).mtime == File.stat!(file).mtime
    assert File.read!(Path.join(copy, "kept.txt")) == "keep\n"
  end
end
