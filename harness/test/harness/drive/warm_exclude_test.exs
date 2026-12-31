defmodule Harness.Drive.WarmExcludeTest do
  @moduledoc """
  Drive.warm/2 copies the repository's `_build` and `deps` into a fresh
  checkout and hides them with `info/exclude`. The exact lines it writes are
  recorded outside the worktree as that worktree's baseline, so Checks.tampered
  allows those and only those. The same line written by an agent in an
  unwarmed worktree is still a tamper finding.
  """

  use ExUnit.Case, async: false

  alias Harness.Drive
  alias Harness.Mission.Checks

  @ident [
    {"GIT_AUTHOR_NAME", "warm-test"},
    {"GIT_AUTHOR_EMAIL", "warm@example.com"},
    {"GIT_COMMITTER_NAME", "warm-test"},
    {"GIT_COMMITTER_EMAIL", "warm@example.com"}
  ]

  defp git!(dir, args) do
    {out, 0} =
      System.cmd("git", ["-C", dir | args],
        stderr_to_stdout: true,
        env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"} | @ident]
      )

    String.trim(out)
  end

  defp init_repo!(label) do
    dir = Harness.TestTmp.setup_dir(label)
    git!(dir, ["init", "-q", "-b", "main"])
    File.write!(Path.join(dir, "README.md"), "base\n")
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-q", "-m", "base"])
    {dir, git!(dir, ["rev-parse", "HEAD"])}
  end

  defp cleanup_record(dir) do
    record = Checks.baseline_record_path(dir)
    on_exit(fn -> File.rm(record) end)
  end

  test "a warmed worktree is clean and its exact exclude lines are allowed" do
    {repo, _} = init_repo!("warm-source")
    {worktree, base} = init_repo!("warm-target")
    cleanup_record(worktree)

    File.mkdir_p!(Path.join(repo, "_build/test"))
    File.write!(Path.join(repo, "_build/test/artifact"), "built\n")
    File.mkdir_p!(Path.join(repo, "deps/demo"))
    File.write!(Path.join(repo, "deps/demo/mix.exs"), "# dep\n")

    assert File.dir?(worktree)

    assert :ok = Drive.warm(worktree, repo)

    assert File.exists?(Path.join(worktree, "_build/test/artifact"))
    assert File.exists?(Path.join(worktree, "deps/demo/mix.exs"))

    record = Checks.baseline_record_path(worktree)
    assert File.read!(record) |> String.split("\n", trim: true) == ["/_build/", "/deps/"]
    assert Checks.tampered(worktree) == []
    assert Checks.changes(worktree, base) == []
    assert git!(worktree, ["status", "--porcelain"]) == ""
  end

  test "the same line written by the agent in an unwarmed worktree is still a finding" do
    {worktree, base} = init_repo!("unwarmed-target")
    cleanup_record(worktree)

    exclude = Path.join(worktree, ".git/info/exclude")
    File.write!(exclude, File.read!(exclude) <> "/_build/\n")

    changes = Checks.changes(worktree, base)

    assert Enum.any?(
             changes,
             &(String.starts_with?(&1["path"], ".git/tampered") and
                 String.contains?(&1["path"], "+/_build/"))
           )
  end
end
