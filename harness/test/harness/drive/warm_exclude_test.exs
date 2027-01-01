defmodule Harness.Drive.WarmExcludeTest do
  @moduledoc """
  Warm exclude lines are allowed only from the workspace row or, on the bench
  path (`BENCH_GITLINK_DIR` set), the bench baseline record. An ordinary drive
  never reads a temporary file for allowed lines, and a reused worktree name
  does not inherit another workspace's warm lines. A line the agent writes is
  still a tamper finding unless the active workspace recorded it.
  """

  use ExUnit.Case, async: false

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

  defp init_repo_at!(dir) do
    File.mkdir_p!(dir)
    git!(dir, ["init", "-q", "-b", "main"])
    File.write!(Path.join(dir, "README.md"), "base\n")
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-q", "-m", "base"])
    {dir, git!(dir, ["rev-parse", "HEAD"])}
  end

  defp init_repo!(label), do: init_repo_at!(Harness.TestTmp.setup_dir(label))

  defp gitlink_dir do
    Path.join(System.tmp_dir!(), "bench-gitlinks")
  end

  defp cleanup_record(dir) do
    record =
      Path.join(
        System.get_env("BENCH_GITLINK_DIR") || gitlink_dir(),
        Path.basename(dir) <> ".exclude-baseline"
      )

    on_exit(fn -> File.rm(record) end)
  end

  test "a reused worktree name does not inherit another workspace's warm lines" do
    parent = Harness.TestTmp.setup_dir("reuse-parent")
    name = "same-worktree-name"
    {warmed, base} = init_repo_at!(Path.join(parent, "one/#{name}"))
    # Separate commit seconds so the two root commits differ and the reused
    # workspace must be compared with its own base, not the first one's.
    Process.sleep(1_100)
    {reused, reused_base} = init_repo_at!(Path.join(parent, "two/#{name}"))

    # Warmed workspace recorded its lines on its own row.
    File.write!(Path.join(warmed, ".git/info/exclude"), "/_build/\n")
    assert Checks.changes(warmed, base, warm_exclude: ["/_build/"]) == []

    # A new workspace with the same directory name but no warm lines recorded.
    File.write!(Path.join(reused, ".git/info/exclude"), "/_build/\n")

    changes = Checks.changes(reused, reused_base, warm_exclude: [])

    assert Enum.any?(
             changes,
             &(String.starts_with?(&1["path"], ".git/tampered") and
                 String.contains?(&1["path"], "+/_build/"))
           )
  end

  test "a planted file in the temporary directory changes nothing in an ordinary drive" do
    prior = System.get_env("BENCH_GITLINK_DIR")
    on_exit(fn -> restore_env("BENCH_GITLINK_DIR", prior) end)
    System.delete_env("BENCH_GITLINK_DIR")

    {worktree, base} = init_repo!("planted-target")
    record = Checks.baseline_record_path(worktree)
    cleanup_record(worktree)
    File.mkdir_p!(Path.dirname(record))
    File.write!(record, "/lib/\n")
    File.write!(Path.join(worktree, ".git/info/exclude"), "/lib/\n")

    changes = Checks.changes(worktree, base, warm_exclude: ["/_build/"])

    assert Enum.any?(
             changes,
             &(String.starts_with?(&1["path"], ".git/tampered") and
                 String.contains?(&1["path"], "+/lib/"))
           )

    refute Enum.any?(changes, &(&1["path"] == "lib/a.ex"))
  end

  test "the bench path still reads the baseline record when BENCH_GITLINK_DIR is set" do
    prior = System.get_env("BENCH_GITLINK_DIR")
    bench_dir = Harness.TestTmp.setup_dir("bench-gitlinks-env")
    System.put_env("BENCH_GITLINK_DIR", bench_dir)
    on_exit(fn -> restore_env("BENCH_GITLINK_DIR", prior) end)

    {worktree, base} = init_repo!("bench-target")
    record = Checks.baseline_record_path(worktree)
    on_exit(fn -> File.rm(record) end)
    File.mkdir_p!(Path.dirname(record))
    File.write!(record, "/editor-scratch/\n")
    exclude = Path.join(worktree, ".git/info/exclude")
    File.write!(exclude, File.read!(exclude) <> "/editor-scratch/\n")

    assert Checks.tampered(worktree) == []
    assert Checks.changes(worktree, base) == []

    File.write!(exclude, File.read!(exclude) <> "harness/lib/\n")
    assert Enum.any?(Checks.tampered(worktree), &String.contains?(&1, "+harness/lib/"))
  end

  defp restore_env(name, nil), do: System.delete_env(name)
  defp restore_env(name, value), do: System.put_env(name, value)
end
