defmodule Harness.Tools.LocalTest do
  use ExUnit.Case, async: true

  alias Harness.Tools.Local

  describe "test_argv/1" do
    test "no target runs the whole suite" do
      assert {:ok, []} = Local.test_argv(%{})
    end

    test "paths are made relative to harness/ and a tag becomes --only" do
      assert {:ok, ["test/a_test.exs:12", "test/b_test.exs", "--only", "slow"]} =
               Local.test_argv(%{
                 "target" => "harness/test/a_test.exs:12 test/b_test.exs",
                 "tag" => "slow"
               })
    end

    test "shell metacharacters and parent paths are refused" do
      assert {:error, {:run_tests, {:invalid_target, _}}} =
               Local.test_argv(%{"target" => "test/a.exs; rm -rf /"})

      assert {:error, {:run_tests, {:invalid_target, _}}} =
               Local.test_argv(%{"target" => "../x_test.exs"})

      assert {:error, {:run_tests, {:invalid_target, _}}} = Local.test_argv(%{"tag" => "$(id)"})
    end
  end

  describe "run_tests/2 with a task's own command" do
    setup do
      %{dir: Harness.TestTmp.setup_dir("local-task-test")}
    end

    test "runs it at the workspace root and reports its exit status and tail", %{dir: dir} do
      File.write!(Path.join(dir, "ok.txt"), "hello\n")

      assert {:ok, %{exit_status: 0, command: "grep -q hello ok.txt", tail: ""}} =
               Local.run_tests(dir, %{"__task_test" => "grep -q hello ok.txt"})

      assert {:ok, %{exit_status: 3, tail: tail}} =
               Local.run_tests(dir, %{"__task_test" => "echo failing; exit 3", "target" => "x"})

      assert tail =~ "failing"
    end
  end

  describe "list_files/2" do
    setup do
      root = Harness.TestTmp.dir("localfix")
      File.mkdir_p!(Path.join(root, "many"))
      for i <- 1..510, do: File.write!(Path.join(root, "many/f#{i}.txt"), "")
      File.write!(Path.join(root, "one.txt"), "")
      on_exit(fn -> File.rm_rf!(root) end)
      {:ok, root: root}
    end

    test "caps the listing and says how many matched", %{root: root} do
      assert {:ok, %{count: 511, truncated: true, hint: hint, files: files}} =
               Local.list_files(root, %{})

      assert length(files) == 500
      assert hint =~ "511 files match"
    end

    test "an uncapped listing has no hint", %{root: root} do
      assert {:ok, %{count: 1, files: ["one.txt"]} = res} =
               Local.list_files(root, %{"prefix" => "one"})

      refute Map.has_key?(res, :truncated)
    end
  end
end
