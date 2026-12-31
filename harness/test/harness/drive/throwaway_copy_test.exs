defmodule Harness.Drive.ThrowawayCopyTest do
  use ExUnit.Case, async: false

  alias Harness.Drive.{StartingCheck, Task, ThrowawayCopy}

  defp git!(dir, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com" | args],
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  defp repo!(name) do
    root = Harness.TestTmp.dir("throwaway-#{name}")
    repo = Path.join(root, "repo")
    File.mkdir_p!(Path.join(repo, "lib"))
    File.write!(Path.join(repo, "lib/keep.txt"), "keep\n")
    on_exit(fn -> File.rm_rf!(root) end)
    git!(repo, ["init", "-q", "-b", "main"])
    git!(repo, ["add", "."])
    git!(repo, ["commit", "-qm", "base"])
    {root, repo}
  end

  defp planted_script!(root) do
    marker = Path.join(root, "HOST_RAN")
    script = Path.join(root, "planted.sh")
    File.write!(script, "#!/bin/sh\ntouch #{marker}\n")
    File.chmod!(script, 0o755)
    {script, marker}
  end

  defp copy_and_clean(repo) do
    case ThrowawayCopy.copy(repo) do
      {:ok, copy} ->
        ThrowawayCopy.remove(copy)
        :ok

      {:error, _reason} ->
        :error
    end
  end

  test "core.fsmonitor in repository config does not run on the host" do
    {root, repo} = repo!("fsmonitor")
    {script, marker} = planted_script!(root)
    git!(repo, ["config", "core.fsmonitor", script])

    assert copy_and_clean(repo) in [:ok, :error]
    refute File.exists?(marker), "the planted fsmonitor script ran on the host"
  end

  test "a clean filter does not run on the host" do
    {root, repo} = repo!("filter")
    {script, marker} = planted_script!(root)
    File.write!(Path.join(repo, ".gitattributes"), "* filter=e\n")
    git!(repo, ["add", ".gitattributes"])
    git!(repo, ["commit", "-qm", "attributes"])
    git!(repo, ["config", "filter.e.clean", script])
    File.write!(Path.join(repo, "lib/keep.txt"), "changed\n")
    File.rm(marker)

    assert copy_and_clean(repo) in [:ok, :error]
    refute File.exists?(marker), "the planted clean filter ran on the host"
  end

  test "a submodule's core.fsmonitor does not run on the host" do
    {root, repo} = repo!("submodule")
    {script, marker} = planted_script!(root)
    sub = Path.join(root, "sub")
    File.mkdir_p!(sub)
    git!(sub, ["init", "-q", "-b", "main"])
    File.write!(Path.join(sub, "sub.txt"), "sub\n")
    git!(sub, ["add", "."])
    git!(sub, ["commit", "-qm", "sub"])
    git!(repo, ["-c", "protocol.file.allow=always", "submodule", "add", sub, "sub"])
    git!(repo, ["commit", "-qm", "submodule"])
    git!(Path.join(repo, "sub"), ["config", "core.fsmonitor", script])

    assert copy_and_clean(repo) in [:ok, :error]
    refute File.exists?(marker), "the planted submodule fsmonitor ran on the host"
  end

  test "an untracked nested repository's core.fsmonitor does not run on the host" do
    {root, repo} = repo!("nested")
    {script, marker} = planted_script!(root)
    nested = Path.join(repo, "nested")
    File.mkdir_p!(nested)
    git!(nested, ["init", "-q", "-b", "main"])
    File.write!(Path.join(nested, "n.txt"), "nested\n")
    git!(nested, ["add", "."])
    git!(nested, ["commit", "-qm", "nested"])
    git!(nested, ["config", "core.fsmonitor", script])

    assert copy_and_clean(repo) in [:ok, :error]
    refute File.exists?(marker), "the planted nested-repository fsmonitor ran on the host"
  end

  test "a check cannot push through the copied repository's removed origin: plain repo" do
    {_root, repo} = repo!("push-plain")
    before = git!(repo, ["for-each-ref"])
    git!(repo, ["config", "user.name", "writer"])
    git!(repo, ["config", "user.email", "writer@example.test"])

    assert {:ok, copy} = ThrowawayCopy.copy(repo)

    {_out, code} =
      System.cmd("git", ["-C", copy, "push", "origin", "HEAD:refs/heads/pushed"],
        stderr_to_stdout: true
      )

    assert code != 0
    assert git!(repo, ["for-each-ref"]) == before
    assert git!(repo, ["branch", "--list", "pushed"]) == ""
    ThrowawayCopy.remove(copy)
  end

  test "a check cannot push through the copied repository's removed origin: linked worktree" do
    {root, repo} = repo!("push-linked")
    wt = Path.join(root, "wt")
    git!(repo, ["worktree", "add", "-q", "-b", "side", wt, "main"])
    :ok = Harness.Execution.WorkspaceGit.remember(wt)
    before = git!(repo, ["for-each-ref"])

    assert {:ok, copy} = ThrowawayCopy.copy(wt)

    {_out, code} =
      System.cmd("git", ["-C", copy, "push", "origin", "HEAD:refs/heads/pushed"],
        stderr_to_stdout: true
      )

    assert code != 0
    assert git!(repo, ["for-each-ref"]) == before
    assert git!(repo, ["branch", "--list", "pushed"]) == ""
    ThrowawayCopy.remove(copy)
  end

  test "a repository with a submodule is never run in place" do
    {root, repo} = repo!("submodule-check")
    sub = Path.join(root, "sub")
    File.mkdir_p!(sub)
    git!(sub, ["init", "-q", "-b", "main"])
    File.write!(Path.join(sub, "sub.txt"), "sub\n")
    git!(sub, ["add", "."])
    git!(sub, ["commit", "-qm", "sub"])
    git!(repo, ["-c", "protocol.file.allow=always", "submodule", "add", sub, "sub"])
    git!(repo, ["commit", "-qm", "submodule"])
    before = git!(repo, ["status", "--porcelain=v1", "-uall"])

    {:ok, task} =
      Task.parse("""
      ---
      title: Submodule starting check
      test: test -f lib/keep.txt
      scope:
        - lib/**
      ---
      Do the work.
      """)

    result = StartingCheck.run(task, repo, closed_view: false)
    assert result["result"] in ["passed", "not_known"]
    assert git!(repo, ["status", "--porcelain=v1", "-uall"]) == before
  end
end
