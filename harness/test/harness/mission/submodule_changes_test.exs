# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.SubmoduleChangesTest do
  use ExUnit.Case, async: false

  alias Harness.Drive.{Checkout, Diff}
  alias Harness.Mission.{Checks, SubmoduleChanges}

  setup do
    root = Harness.TestTmp.dir("submodule-changes")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "an untouched submodule still passes", %{root: root} do
    {repo, base, _sub} = repo_with_submodule!(root)
    File.write!(Path.join(repo, "a.txt"), "changed\n")

    assert {:ok, %{files: files, patch: patch}} = Diff.read(repo, base)
    assert Enum.map(files, & &1["path"]) == ["a.txt"]
    refute patch =~ "sub"

    changes = Checks.changes(repo, base)
    assert Enum.any?(changes, &(&1["path"] == "a.txt"))
    refute Enum.any?(changes, &(&1["path"] == "sub"))

    assert {:ok, sha} = Checkout.commit_all(repo, "change a", base)
    assert is_binary(sha) or is_nil(sha)
    assert File.dir?(Path.join(repo, "sub/.git"))
  end

  test "a new submodule commit and a file change: diff and checks name both, commit refuses",
       %{root: root} do
    {repo, base, sub} = repo_with_submodule!(root)
    File.write!(Path.join(repo, "a.txt"), "changed\n")
    advance_submodule!(sub)

    assert {:ok, %{files: files, patch: patch}} = Diff.read(repo, base)
    paths = Enum.map(files, & &1["path"])
    assert "a.txt" in paths
    assert "sub" in paths
    assert patch =~ "changes to a submodule are not supported: sub"

    changes = Checks.changes(repo, base)
    paths = Enum.map(changes, & &1["path"])
    assert "a.txt" in paths
    assert "sub" in paths

    assert {:error, reason} = Checkout.commit_all(repo, "change a and sub", base)
    assert reason =~ "changes to a submodule are not supported: sub"
  end

  test "only a new submodule commit: diff names it and commit refuses", %{root: root} do
    {repo, base, sub} = repo_with_submodule!(root)
    advance_submodule!(sub)

    assert {:ok, %{files: files, patch: patch}} = Diff.read(repo, base)
    assert Enum.map(files, & &1["path"]) == ["sub"]
    assert patch =~ "changes to a submodule are not supported: sub"

    assert {:error, reason} = Checkout.commit_all(repo, "only sub", base)
    assert reason =~ "changes to a submodule are not supported: sub"
  end

  test "a deleted submodule: diff names it and commit refuses", %{root: root} do
    {repo, base, sub} = repo_with_submodule!(root)
    File.rm_rf!(sub)

    assert {:ok, %{files: files, patch: patch}} = Diff.read(repo, base)
    assert Enum.map(files, & &1["path"]) == ["sub"]
    assert Enum.find(files, &(&1["path"] == "sub"))["op"] == "delete"
    assert patch =~ "changes to a submodule are not supported: sub"

    assert {:error, reason} = Checkout.commit_all(repo, "delete sub", base)
    assert reason =~ "changes to a submodule are not supported: sub"
  end

  test "a submodule replaced by a file: diff names it and commit refuses", %{root: root} do
    {repo, base, sub} = repo_with_submodule!(root)
    File.rm_rf!(sub)
    File.write!(Path.join(repo, "sub"), "not a repository\n")

    assert {:ok, %{files: files, patch: patch}} = Diff.read(repo, base)
    assert Enum.map(files, & &1["path"]) == ["sub"]
    assert patch =~ "changes to a submodule are not supported: sub"

    assert {:error, reason} = Checkout.commit_all(repo, "replace sub", base)
    assert reason =~ "changes to a submodule are not supported: sub"
  end

  test "the refusal message names every changed path", %{root: root} do
    {repo, base, sub} = repo_with_submodule!(root)
    advance_submodule!(sub)
    {:ok, changes} = SubmoduleChanges.changed(repo, base)
    assert SubmoduleChanges.message(changes) == "changes to a submodule are not supported: sub"
  end

  defp repo_with_submodule!(root) do
    repo = Path.join(root, "repo")
    src = Path.join(root, "subsrc")
    File.mkdir_p!(repo)
    File.mkdir_p!(src)

    git!(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ["add", "a.txt"])
    git!(repo, ["commit", "-qm", "base"])

    git!(src, ["init", "-q", "-b", "main"])
    File.write!(Path.join(src, "file.txt"), "sub\n")
    git!(src, ["add", "file.txt"])
    git!(src, ["commit", "-qm", "sub base"])
    sha = git!(src, ["rev-parse", "HEAD"])

    git!(repo, ["update-index", "--add", "--cacheinfo", "160000,#{sha},sub"])
    git!(repo, ["commit", "-qm", "add submodule"])
    base = git!(repo, ["rev-parse", "HEAD"])

    {_, 0} =
      System.cmd("git", ["clone", "-q", src, Path.join(repo, "sub")], stderr_to_stdout: true)

    {repo, base, Path.join(repo, "sub")}
  end

  defp advance_submodule!(sub) do
    git!(sub, [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@example.com",
      "commit",
      "-q",
      "--allow-empty",
      "-m",
      "next"
    ])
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
end
