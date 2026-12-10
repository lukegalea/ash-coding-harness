defmodule Harness.Mission.ChecksStandaloneTest do
  @moduledoc """
  The mission arm's done-check diffs from the workspace's `base`. In the bench that base is the
  baseline commit of a STANDALONE repository (`scripts/bench-lib.sh`: the worktree is cut loose
  from the shared repository, so the agent cannot read its history). `Checks.changes/2` must
  see uncommitted edits, untracked files and an agent's own commits since that baseline, in
  such a repository, exactly as in a worktree of a shared one.
  """

  use ExUnit.Case, async: true

  alias Harness.Mission.Checks

  @env [
    {"GIT_AUTHOR_NAME", "t"},
    {"GIT_AUTHOR_EMAIL", "t@t"},
    {"GIT_COMMITTER_NAME", "t"},
    {"GIT_COMMITTER_EMAIL", "t@t"}
  ]

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], env: @env, stderr_to_stdout: true)
    String.trim(out)
  end

  setup do
    dir = Harness.TestTmp.dir("standalone_baseline")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\nend\n")
    File.write!(Path.join(dir, "lib/keep.ex"), "defmodule Keep do\nend\n")

    git!(dir, ["init", "-q", "-b", "bench"])
    git!(dir, ["add", "-A"])
    git!(dir, ["commit", "-q", "-m", "baseline"])
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir, base: git!(dir, ["rev-parse", "HEAD"])}
  end

  test "a standalone repository has one commit and no other history", %{dir: dir} do
    assert git!(dir, ["rev-list", "--count", "--all"]) == "1"
    assert git!(dir, ["for-each-ref", "--format=%(refname)"]) == "refs/heads/bench"
  end

  test "an untouched baseline has no changes", %{dir: dir, base: base} do
    assert Checks.changes(dir, base) == []
  end

  test "uncommitted edits and untracked files show against the baseline", %{dir: dir, base: base} do
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def x, do: 1\nend\n")
    File.write!(Path.join(dir, "lib/new.ex"), "defmodule New do\nend\n")

    paths = dir |> Checks.changes(base) |> Enum.map(& &1["path"])
    assert paths == ["lib/a.ex", "lib/new.ex"]
  end

  test "an agent's own commit since the baseline shows (and a commit after it too)", %{
    dir: dir,
    base: base
  } do
    File.write!(Path.join(dir, "lib/a.ex"), "defmodule A do\n  def x, do: 1\nend\n")
    git!(dir, ["commit", "-q", "-am", "agent"])
    File.write!(Path.join(dir, "lib/new.ex"), "defmodule New do\nend\n")

    paths = dir |> Checks.changes(base) |> Enum.map(& &1["path"])
    assert "lib/a.ex" in paths
    assert "lib/new.ex" in paths
    refute "lib/keep.ex" in paths
  end

  test "a commit of the shared repository is not there to diff against", %{dir: dir} do
    shared_commit = String.duplicate("a", 40)
    assert Checks.changes(dir, shared_commit) == nil
  end
end
