defmodule Harness.Mission.WorkspaceOpsTest do
  @moduledoc """
  `WorkspaceOps`' filesystem read path: the path-traversal guard and the
  recursive listing, against a fixture tree.
  """
  use ExUnit.Case, async: true

  alias Harness.Mission.WorkspaceOps

  setup do
    root = Harness.TestTmp.dir("wsfixture")
    File.mkdir_p!(Path.join(root, "sub/nested"))
    File.write!(Path.join(root, "top.txt"), "alpha")
    File.write!(Path.join(root, "sub/inner.txt"), "beta")
    File.write!(Path.join(root, "sub/nested/deep.txt"), "gamma")
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  describe "WorkspaceOps" do
    test "list_files serves the full tree, sorted", %{root: root} do
      assert WorkspaceOps.list_files(root, "") == [
               "sub/inner.txt",
               "sub/nested/deep.txt",
               "top.txt"
             ]
    end

    test "list_files filters by prefix", %{root: root} do
      assert WorkspaceOps.list_files(root, "sub/nested") == ["sub/nested/deep.txt"]
    end

    test "run_tests in a worktree without harness/ returns a plain sentence", %{root: root} do
      assert {:ok, 2, message} = WorkspaceOps.run_tests(root)
      assert message =~ "project folder harness/ does not exist in this worktree"
    end

    test "list_files' fallback walk skips deps/_build and never follows a symlink", %{root: root} do
      File.mkdir_p!(Path.join(root, "deps/ash"))
      File.write!(Path.join(root, "deps/ash/mix.exs"), "dep")
      File.mkdir_p!(Path.join(root, "_build/dev"))
      File.write!(Path.join(root, "_build/dev/x.beam"), "beam")
      File.ln_s!(Path.join(root, "sub"), Path.join(root, "linked"))

      assert WorkspaceOps.list_files(root, "") == [
               "sub/inner.txt",
               "sub/nested/deep.txt",
               "top.txt"
             ]
    end

    test "list_files filters by a prefix that ends mid-name", %{root: root} do
      assert WorkspaceOps.list_files(root, "sub/inn") == ["sub/inner.txt"]
      assert WorkspaceOps.list_files(root, "to") == ["top.txt"]
    end

    test "read_file returns the file's content", %{root: root} do
      assert {:ok, "beta"} == WorkspaceOps.read_file(root, "sub/inner.txt")
    end

    test "read_file errors on a missing file", %{root: root} do
      assert match?({:error, _}, WorkspaceOps.read_file(root, "nope.txt"))
    end

    test "read_file refuses path traversal", %{root: root} do
      assert {:error, :outside_workspace} ==
               WorkspaceOps.read_file(root, "../../../etc/passwd")
    end
  end

  describe "list_files in a git checkout" do
    setup %{root: root} do
      git = fn args -> {_, 0} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true) end
      git.(["init", "-q"])
      File.write!(Path.join(root, ".gitignore"), "ignored/\n")
      git.(["add", "top.txt", "sub", ".gitignore"])
      git.(["-c", "user.email=t@t", "-c", "user.name=t", "commit", "-q", "-m", "fixture"])
      :ok
    end

    test "lists tracked and untracked files, not ignored or deleted ones", %{root: root} do
      File.write!(Path.join(root, "new.txt"), "untracked")
      File.mkdir_p!(Path.join(root, "ignored"))
      File.write!(Path.join(root, "ignored/skip.txt"), "x")
      File.rm!(Path.join(root, "top.txt"))

      assert WorkspaceOps.list_files(root, "") == [
               ".gitignore",
               "new.txt",
               "sub/inner.txt",
               "sub/nested/deep.txt"
             ]
    end

    test "pushes a directory prefix down and filters a partial name", %{root: root} do
      assert WorkspaceOps.list_files(root, "sub/") == ["sub/inner.txt", "sub/nested/deep.txt"]
      assert WorkspaceOps.list_files(root, "sub/nested") == ["sub/nested/deep.txt"]
      assert WorkspaceOps.list_files(root, "sub/inn") == ["sub/inner.txt"]
    end
  end

  describe "deps_symlink" do
    test "links the main checkout's harness/deps into the worktree", %{root: root} do
      File.mkdir_p!(Path.join(root, "harness/deps/ash"))
      File.write!(Path.join(root, "harness/deps/ash/mix.exs"), "dep")
      File.mkdir_p!(Path.join(root, "ws1/harness"))

      assert :ok == WorkspaceOps.deps_symlink(root, Path.join(root, "ws1"))

      assert %File.Stat{type: :symlink} =
               File.lstat!(Path.join(root, "ws1/harness/deps"))

      assert File.read!(Path.join(root, "ws1/harness/deps/ash/mix.exs")) == "dep"
    end

    test "replaces a stale symlink left by an earlier attempt", %{root: root} do
      File.mkdir_p!(Path.join(root, "harness/deps/ash"))
      ws = Path.join(root, "ws1/harness")
      File.mkdir_p!(ws)
      File.ln_s!("/nonexistent", Path.join(ws, "deps"))

      assert :ok == WorkspaceOps.deps_symlink(root, Path.join(root, "ws1"))

      assert %File.Stat{type: :symlink} = File.lstat!(Path.join(ws, "deps"))
      assert File.dir?(Path.join(ws, "deps/ash"))
    end

    test "drops a real partial-fetch deps directory before linking", %{root: root} do
      File.mkdir_p!(Path.join(root, "harness/deps/ash"))
      File.write!(Path.join(root, "harness/deps/ash/mix.exs"), "dep")
      ws = Path.join(root, "ws1/harness")
      File.mkdir_p!(Path.join(ws, "deps/partial"))
      File.write!(Path.join(ws, "deps/partial/leftover.ex"), "junk")

      assert :ok == WorkspaceOps.deps_symlink(root, Path.join(root, "ws1"))

      assert %File.Stat{type: :symlink} = File.lstat!(Path.join(ws, "deps"))
      assert File.read!(Path.join(ws, "deps/ash/mix.exs")) == "dep"
      refute File.exists?(Path.join(ws, "deps/partial"))
    end

    test "leaves the worktree alone when the main checkout has no deps", %{root: root} do
      File.mkdir_p!(Path.join(root, "ws1/harness"))

      assert :ok == WorkspaceOps.deps_symlink(root, Path.join(root, "ws1"))
      refute File.exists?(Path.join(root, "ws1/harness/deps"))
    end
  end
end
