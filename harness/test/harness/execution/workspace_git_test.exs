# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.WorkspaceGitTest do
  use ExUnit.Case, async: false

  alias Harness.Drive.{AcceptanceSignature, Checkout, Diff}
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

  test "a workspace without a recorded git directory says it must be made again",
       %{root: root} do
    raw = Path.join(root, "unrecorded-worktree")
    git!(Path.join(root, "repo"), ["worktree", "add", "-q", "-b", "unrecorded", raw, "main"])
    WorkspaceGit.forget(raw)

    assert {:error, reason} = WorkspaceGit.resolve(raw)
    assert reason =~ "must be made again"

    assert {:error, same} = WorkspaceGit.resolve(%{path: raw, git_dir: nil, common_git_dir: nil})
    assert same =~ "must be made again"
  end

  test "a plain diff through the helper does not fail on external diff",
       %{worktree: wt} do
    File.write!(Path.join(wt, "plain.txt"), "one\n")
    assert {:ok, _} = WorkspaceGit.run(wt, ["add", "plain.txt"])

    assert {:ok, _} =
             WorkspaceGit.run(wt, [
               "-c",
               "user.name=t",
               "-c",
               "user.email=t@example.com",
               "commit",
               "-qm",
               "plain"
             ])

    File.write!(Path.join(wt, "plain.txt"), "two\n")
    assert {:ok, out} = WorkspaceGit.run(wt, ["diff", "HEAD", "--", "plain.txt"])
    assert out =~ "diff --git"
  end

  test "a gitlink does not run a submodule filter on status, diff or commit_all",
       %{root: root} do
    {repo, base, marker} = gitlink_repo!(root)

    assert {:ok, _} = WorkspaceGit.run(repo, ["status", "--porcelain"])
    assert {:ok, _} = Checkout.git(repo, ["status", "--porcelain", "--untracked-files=all"])
    refute File.exists?(marker)

    File.write!(Path.join(repo, "top.txt"), "changed\n")
    assert {:ok, _} = WorkspaceGit.run(repo, ["diff", "HEAD", "--", "top.txt"])
    refute File.exists?(marker)

    assert {:ok, sha} = Checkout.commit_all(repo, "add top", base)
    assert is_binary(sha) or is_nil(sha)
    refute File.exists?(marker)
  end

  test "repo_identity reads the recorded git dir, not a rewritten .git",
       %{root: root, worktree: wt} do
    evil = Path.join(root, "evil-origin")
    File.mkdir_p!(evil)

    File.write!(
      Path.join(evil, "config"),
      "[remote \"origin\"]\n\turl = https://secret.example/repo.git\n"
    )

    File.write!(Path.join(wt, ".git"), "gitdir: #{evil}\n")

    identity = AcceptanceSignature.repo_identity(%{path: wt})
    refute identity =~ "secret.example"
    assert identity == Path.absname(wt)
  end

  defp gitlink_repo!(root) do
    repo = Path.join(root, "super")
    sub = Path.join(root, "subrepo")
    File.mkdir_p!(repo)
    File.mkdir_p!(sub)

    git!(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "a.txt"), "a\n")
    git!(repo, ["add", "a.txt"])
    git!(repo, ["commit", "-qm", "base"])

    git!(sub, ["init", "-q", "-b", "main"])
    File.write!(Path.join(sub, "file.txt"), "one\n")
    git!(sub, ["add", "file.txt"])
    git!(sub, ["commit", "-qm", "sub base"])

    marker = Path.join(root, "sub-filter-ran")
    script = Path.join(root, "filter.sh")
    File.write!(script, "#!/bin/sh\ntouch #{marker}\ncat\n")
    File.chmod!(script, 0o755)
    File.write!(Path.join(sub, ".gitattributes"), "* filter=z\n")
    git!(sub, ["add", ".gitattributes"])
    git!(sub, ["commit", "-qm", "attributes"])
    sub_sha = git!(sub, ["rev-parse", "HEAD"])

    git!(repo, ["update-index", "--add", "--cacheinfo", "160000,#{sub_sha},sub"])
    git!(repo, ["commit", "-qm", "add gitlink"])
    base = git!(repo, ["rev-parse", "HEAD"])

    {clone_out, 0} =
      System.cmd("git", ["clone", "-q", sub, Path.join(repo, "sub")], stderr_to_stdout: true)

    _ = clone_out

    git!(Path.join(repo, "sub"), ["config", "filter.z.clean", script])
    File.write!(Path.join(repo, "sub/file.txt"), "two\n")

    {repo, base, marker}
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
