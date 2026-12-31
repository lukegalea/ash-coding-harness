# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.WorkspaceGitTest do
  use ExUnit.Case, async: false

  alias Harness.Drive.Diff
  alias Harness.Execution.WorkspaceGit

  setup do
    root = Harness.TestTmp.dir("workspace-git")
    repo = Path.join(root, "repo")
    worktree = Path.join(root, "worktree")
    File.mkdir_p!(repo)

    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["commit", "-q", "--allow-empty", "-m", "base"])
    base = git!(repo, ["rev-parse", "HEAD"])
    git!(repo, ["worktree", "add", "-q", "-b", "worker", worktree, base])

    assert {:ok, %{git_dir: git_dir, common_git_dir: common}} =
             WorkspaceGit.record_attributes(worktree)

    :ok = WorkspaceGit.remember(worktree)
    on_exit(fn -> File.rm_rf!(root) end)

    %{root: root, repo: repo, worktree: worktree, base: base, git_dir: git_dir, common: common}
  end

  test "a recorded worktree's dirty file is read by the helper", %{worktree: wt, base: base} do
    File.write!(Path.join(wt, "file.txt"), "one\n")

    assert {:ok, %{files: files}} = Diff.read(wt, base)
    assert Enum.map(files, & &1["path"]) == ["file.txt"]
  end

  test "a .git file rewritten to another directory is refused and runs no script",
       %{root: root, worktree: wt, base: base} do
    evil = Path.join(root, "evil")
    File.mkdir_p!(evil)
    marker = Path.join(root, "fsmonitor-ran")
    script = Path.join(root, "fsmonitor.sh")
    File.write!(script, "#!/bin/sh\ntouch #{marker}\n")
    File.chmod!(script, 0o755)
    write_git_dir_with_fsmonitor(evil, script)

    File.write!(Path.join(wt, ".git"), "gitdir: #{evil}\n")

    assert {:error, _} = WorkspaceGit.run(wt, ["status", "--porcelain"])
    assert {:error, :git_unreadable} = Diff.read(wt, base)
    refute File.exists?(marker)
  end

  test "a rewritten commondir is refused and runs no script",
       %{root: root, worktree: wt, base: base, git_dir: git_dir} do
    evil = Path.join(root, "evil-common")
    File.mkdir_p!(evil)
    marker = Path.join(root, "fsmonitor-ran")
    script = Path.join(root, "fsmonitor.sh")
    File.write!(script, "#!/bin/sh\ntouch #{marker}\n")
    File.chmod!(script, 0o755)
    write_git_dir_with_fsmonitor(evil, script)

    File.write!(Path.join(git_dir, "commondir"), Path.relative_to(evil, git_dir) <> "\n")

    assert {:error, _} = WorkspaceGit.run(wt, ["status", "--porcelain"])
    assert {:error, :git_unreadable} = Diff.read(wt, base)
    refute File.exists?(marker)
  end

  test "a malicious fsmonitor in the recorded repository config never runs",
       %{worktree: wt, base: base, repo: repo, root: root} do
    marker = Path.join(root, "fsmonitor-ran")
    script = Path.join(root, "fsmonitor.sh")
    File.write!(script, "#!/bin/sh\ntouch #{marker}\n")
    File.chmod!(script, 0o755)
    git!(repo, ["config", "core.fsmonitor", script])
    File.write!(Path.join(wt, "file.txt"), "one\n")

    assert {:ok, %{files: files}} = Diff.read(wt, base)
    assert Enum.any?(files, &(&1["path"] == "file.txt"))
    refute File.exists?(marker)
  end

  test "a malicious hook in the recorded repository config never runs",
       %{worktree: wt, base: base, repo: repo, root: root} do
    marker = Path.join(root, "hook-ran")
    hooks = Path.join(root, "hooks")
    File.mkdir_p!(hooks)

    for name <- ["pre-commit", "post-index-change", "reference-transaction"] do
      path = Path.join(hooks, name)
      File.write!(path, "#!/bin/sh\ntouch #{marker}\n")
      File.chmod!(path, 0o755)
    end

    git!(repo, ["config", "core.hooksPath", hooks])
    File.write!(Path.join(wt, "file.txt"), "one\n")

    assert {:ok, %{files: files}} = Diff.read(wt, base)
    assert Enum.any?(files, &(&1["path"] == "file.txt"))
    refute File.exists?(marker)
  end

  defp write_git_dir_with_fsmonitor(dir, script) do
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "HEAD"), "ref: refs/heads/main\n")
    File.write!(Path.join(dir, "config"), "[core]\n\tfsmonitor = #{script}\n")
    File.mkdir_p!(Path.join(dir, "objects"))
    File.mkdir_p!(Path.join(dir, "refs"))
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
