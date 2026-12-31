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

  describe "run_tests/2 with a task's declared ExUnit check" do
    setup do
      %{dir: Harness.TestTmp.setup_dir("local-exunit-test")}
    end

    defp git!(dir, args) do
      {out, 0} =
        System.cmd("git", ["-C", dir | args],
          stderr_to_stdout: true,
          env: [{"GIT_CONFIG_GLOBAL", "/dev/null"}, {"GIT_CONFIG_SYSTEM", "/dev/null"}]
        )

      String.trim(out)
    end

    test "runs the task's exunit check against the candidate code: failing before the fix, passing after",
         %{dir: dir} do
      File.write!(Path.join(dir, "mix.exs"), """
      defmodule CalcPractice.MixProject do
        use Mix.Project

        def project do
          [app: :calc_practice, version: "0.1.0", elixir: "~> 1.18", deps: []]
        end
      end
      """)

      File.mkdir_p!(Path.join(dir, "lib"))
      File.mkdir_p!(Path.join(dir, "test"))

      File.write!(Path.join(dir, "lib/calc.ex"), """
      defmodule Calc do
        def add(a, b), do: a - b
      end
      """)

      File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")

      File.write!(Path.join(dir, "test/calc_test.exs"), """
      defmodule CalcTest do
        use ExUnit.Case

        test "adds two numbers" do
          assert Calc.add(2, 3) == 5
        end
      end
      """)

      git!(dir, ["init", "-q", "-b", "main"])
      git!(dir, ["add", "mix.exs", "lib/calc.ex", "test/test_helper.exs", "test/calc_test.exs"])
      git!(dir, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "base"])

      task_md = """
      ---
      title: Fix add
      scope:
      - lib/**
      exunit:
        suite: unit
        test: test/calc_test.exs::adds two numbers
      ---
      Fix Calc.add.
      """

      assert {:ok, task} = Harness.Drive.Task.parse(task_md)
      mission = Harness.Drive.Task.to_item(task, "practice")

      spec =
        mission
        |> Harness.Mission.DoneCondition.check_specs("HEAD")
        |> Enum.find(&(&1["kind"] == "exunit"))

      assert spec["id"] == "task-exunit"
      assert spec["suite"] == "unit"
      assert spec["test"] == "test/calc_test.exs::adds two numbers"
      assert spec["base"] == "HEAD"

      assert {:ok, before} = Local.run_tests(dir, %{"__task_exunit" => spec})
      assert before.exit_status != 0
      assert before.named_test.status == "failed"
      assert before.named_test.test == "test/calc_test.exs::adds two numbers"
      assert before.failure =~ "left:"
      assert before.failure =~ "-1"
      assert before.failure =~ "right: 5"

      File.write!(Path.join(dir, "lib/calc.ex"), """
      defmodule Calc do
        def add(a, b), do: a + b
      end
      """)

      assert {:ok, after_fix} = Local.run_tests(dir, %{"__task_exunit" => spec})
      assert after_fix.exit_status == 0
      assert after_fix.named_test.status == "passed"
      assert after_fix.failure == nil
    end
  end

  describe "run_tests/2 without a harness/ project" do
    setup do
      %{dir: Harness.TestTmp.setup_dir("local-no-harness")}
    end

    test "returns a plain sentence instead of empty output", %{dir: dir} do
      assert {:ok, %{exit_status: 2, tail: tail}} = Local.run_tests(dir, %{})
      assert tail =~ "project folder harness/ does not exist in this worktree"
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
