defmodule Harness.Mission.ExUnitCheckTest do
  @moduledoc """
  A committed ExUnit check criterion: the runner runs the base commit's test tree
  against the candidate's code and records a `test` check carrying the checks
  envelope; an `exunit` observation decides it through AshAcceptance.
  """
  use ExUnit.Case, async: false

  alias AshAcceptance.AgentRun
  alias AshAcceptance.AgentRun.Criterion
  alias Harness.Drive.Task
  alias Harness.Mission.Catalogue
  alias Harness.Mission.Checks

  @mix_exs """
  defmodule Calc.MixProject do
    use Mix.Project

    def project do
      [app: :calc, version: "0.1.0", elixir: "~> 1.18", deps: []]
    end
  end
  """

  @calc_test """
  defmodule CalcTest do
    use ExUnit.Case

    test "adds" do
      assert Calc.add(1, 2) == 3
    end

    describe "group" do
      test "inside" do
        assert Calc.add(2, 2) == 4
      end
    end

    @tag ac: "EXP-1/AC-2"
    test "tagged" do
      assert Calc.add(0, 0) == 0
    end

    @tag ac: "EXP-(1)/AC-2'x"
    test "odd tag" do
      assert Calc.add(1, 1) == 2
    end
  end
  """

  @calc_ok "defmodule Calc do\n  def add(a, b), do: a + b\nend\n"
  @calc_wrong "defmodule Calc do\n  def add(_a, _b), do: 0\nend\n"

  defp project!(files) do
    dir = Harness.TestTmp.dir("exunit-project")
    File.mkdir_p!(dir)

    for {path, content} <- files do
      file = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(file))
      File.write!(file, content)
    end

    git!(dir, ["init", "-q", "-b", "main"])
    git!(dir, ["add", "-A"])
    git!(dir, ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "base"])
    {dir, git!(dir, ["rev-parse", "HEAD"])}
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(out)
  end

  defp base_files do
    %{
      "mix.exs" => @mix_exs,
      "test/test_helper.exs" => "ExUnit.start()\n",
      "test/calc_test.exs" => @calc_test,
      "lib/calc.ex" => @calc_ok
    }
  end

  defp spec(test_or_ac, base) do
    base_spec = %{"id" => "x", "kind" => "exunit", "suite" => "unit", "base" => base}

    case test_or_ac do
      {:test, test} ->
        [file, _name] = String.split(test, "::", parts: 2)
        Map.merge(base_spec, %{"test" => test, "file" => file})

      {:ac, ac} ->
        Map.put(base_spec, "ac", ac)
    end
  end

  defp criterion(observe) do
    %{
      "id" => "CALC-1/AC-1",
      "version" => 1,
      "item" => "CALC-1",
      "wording" => "The committed test passes.",
      "observe" => [observe]
    }
  end

  defp agent_run(check) do
    {:ok, run} =
      AgentRun.new(%{
        "id" => "run-1",
        "agent" => "coder",
        "version" => "v1",
        "status" => "completed",
        "checks" => [Map.put(check, "environment", "test")]
      })

    run
  end

  defp verdict(observe, check) do
    Criterion.verdict(criterion(observe), [agent_run(check)])["verdict"]
  end

  test "a passing check records a test check with the envelope and the criterion is met" do
    {repo, base} = project!(base_files())

    [check] =
      Checks.run(repo, [spec({:test, "test/calc_test.exs::adds"}, base)])

    assert check["kind"] == "test"
    assert check["exit"] == 0

    assert %{"format" => 1, "checks" => results} = check["results"]

    assert Enum.any?(results, fn r ->
             r["file"] == "test/calc_test.exs" and r["name"] == "adds" and r["suite"] == "unit" and
               r["status"] == "passed"
           end)

    observe = %{
      "type" => "exunit",
      "suite" => "unit",
      "test" => "test/calc_test.exs::adds",
      "check" => "x"
    }

    assert verdict(observe, check) == "met"
  end

  test "a test inside a describe is matched by file::describe name test name" do
    {repo, base} = project!(base_files())
    ref = "test/calc_test.exs::group inside"

    [check] = Checks.run(repo, [spec({:test, ref}, base)])
    assert check["exit"] == 0
    assert %{"checks" => results} = check["results"]
    assert Enum.any?(results, &(&1["name"] == "group inside" and &1["status"] == "passed"))

    observe = %{"type" => "exunit", "suite" => "unit", "test" => ref, "check" => "x"}
    assert verdict(observe, check) == "met"
  end

  test "an ac-tagged test is run by its tag and matched" do
    {repo, base} = project!(base_files())

    [check] = Checks.run(repo, [spec({:ac, "EXP-1/AC-2"}, base)])
    assert check["exit"] == 0
    assert %{"checks" => results} = check["results"]

    assert Enum.any?(results, fn r ->
             r["name"] == "tagged" and r["status"] == "passed" and r["tags"]["ac"] == "EXP-1/AC-2"
           end)

    observe = %{"type" => "exunit", "suite" => "unit", "ac" => "EXP-1/AC-2", "check" => "x"}
    assert verdict(observe, check) == "met"
  end

  test "an ac tag with a quote or parenthesis is passed quoted" do
    {repo, base} = project!(base_files())
    ac = "EXP-(1)/AC-2'x"

    [check] = Checks.run(repo, [spec({:ac, ac}, base)])
    assert check["exit"] == 0
    assert %{"checks" => results} = check["results"]

    assert Enum.any?(results, fn r ->
             r["name"] == "odd tag" and r["status"] == "passed" and r["tags"]["ac"] == ac
           end)

    observe = %{"type" => "exunit", "suite" => "unit", "ac" => ac, "check" => "x"}
    assert verdict(observe, check) == "met"
  end

  test "an ac tag with shell metacharacters is passed as one word, not run" do
    {repo, base} = project!(base_files())

    dir = Harness.TestTmp.dir("exunit-ac-injection")
    File.mkdir_p!(dir)
    marker = Path.join(dir, "marker")

    ac = "E;touch #{marker};true"
    [check] = Checks.run(repo, [spec({:ac, ac}, base)])
    refute File.exists?(marker)
    assert check["kind"] == "test"
  end

  test "the base test decides: a candidate test edit cannot hide a broken change" do
    {repo, base} = project!(base_files())
    File.write!(Path.join(repo, "lib/calc.ex"), @calc_wrong)

    File.write!(
      Path.join(repo, "test/calc_test.exs"),
      "defmodule CalcTest do\n  use ExUnit.Case\n  test \"adds\", do: assert(true)\nend\n"
    )

    [check] = Checks.run(repo, [spec({:test, "test/calc_test.exs::adds"}, base)])
    assert check["exit"] != 0
    assert %{"checks" => results} = check["results"]
    assert Enum.any?(results, &(&1["name"] == "adds" and &1["status"] == "failed"))

    observe = %{
      "type" => "exunit",
      "suite" => "unit",
      "test" => "test/calc_test.exs::adds",
      "check" => "x"
    }

    assert verdict(observe, check) == "not_met"
  end

  test "another failing test does not decide a passing named test" do
    files =
      Map.put(
        base_files(),
        "test/calc_test.exs",
        """
        defmodule CalcTest do
          use ExUnit.Case
          test "passes", do: assert(true)
          test "fails", do: assert(false)
        end
        """
      )

    {repo, base} = project!(files)
    [check] = Checks.run(repo, [spec({:test, "test/calc_test.exs::passes"}, base)])
    assert check["exit"] != 0
    assert %{"checks" => results} = check["results"]
    assert Enum.any?(results, &(&1["name"] == "passes" and &1["status"] == "passed"))
    assert Enum.any?(results, &(&1["name"] == "fails" and &1["status"] == "failed"))

    passing = %{
      "type" => "exunit",
      "suite" => "unit",
      "test" => "test/calc_test.exs::passes",
      "check" => "x"
    }

    failing = %{
      "type" => "exunit",
      "suite" => "unit",
      "test" => "test/calc_test.exs::fails",
      "check" => "x"
    }

    assert verdict(passing, check) == "met"
    assert verdict(failing, check) == "not_met"
  end

  test "a test file missing on the base leaves results out and the observation unknown" do
    {repo, base} = project!(base_files())
    ref = "test/nothere_test.exs::x"
    [check] = Checks.run(repo, [spec({:test, ref}, base)])
    assert check["kind"] == "test"
    refute Map.has_key?(check, "results")
    assert check["output"] =~ "not committed on the base commit"

    observe = %{"type" => "exunit", "suite" => "unit", "test" => ref, "check" => "x"}
    assert verdict(observe, check) == "insufficient"
  end

  test "each run writes a new envelope, so a later candidate is not judged on an old result" do
    {repo, base} = project!(base_files())
    ref = "test/calc_test.exs::adds"

    [passing] = Checks.run(repo, [spec({:test, ref}, base)])
    assert passing["exit"] == 0

    File.write!(Path.join(repo, "lib/calc.ex"), @calc_wrong)
    [failing] = Checks.run(repo, [spec({:test, ref}, base)])
    assert failing["exit"] != 0
    assert %{"checks" => results} = failing["results"]
    assert Enum.any?(results, &(&1["name"] == "adds" and &1["status"] == "failed"))
  end

  describe "task declaration" do
    @task """
    ---
    title: Make add
    scope:
      - lib/**
      - test/**
    exunit:
      suite: unit
      test: test/calc_test.exs::adds
    ---
    Make Calc.add return the sum.
    """

    test "to_item adds AC-exunit and checks_from_criteria derives its check spec" do
      assert {:ok, task} = Task.parse(@task)
      assert task.exunit == %{suite: "unit", test: "test/calc_test.exs::adds"}

      item = Task.to_item(task, "v1")
      criterion = Enum.find(item.criteria, &String.ends_with?(&1["id"], "/AC-exunit"))
      assert criterion
      assert [observation] = criterion["observe"]

      assert observation == %{
               "type" => "exunit",
               "suite" => "unit",
               "test" => "test/calc_test.exs::adds",
               "check" => "task-exunit"
             }

      specs = Catalogue.checks_from_criteria(item.criteria)
      assert [spec] = Enum.filter(specs, &(&1["kind"] == "exunit"))
      assert spec["id"] == "task-exunit"
      assert spec["suite"] == "unit"
      assert spec["test"] == "test/calc_test.exs::adds"
      assert spec["file"] == "test/calc_test.exs"
      assert Task.exunit_spec(task) == spec
    end

    test "ac form is accepted and names only the tag" do
      text =
        String.replace(
          @task,
          "  test: test/calc_test.exs::adds",
          "  ac: EXP-1/AC-2"
        )

      assert {:ok, task} = Task.parse(text)
      assert task.exunit == %{suite: "unit", ac: "EXP-1/AC-2"}
      item = Task.to_item(task, "v1")
      criterion = Enum.find(item.criteria, &String.ends_with?(&1["id"], "/AC-exunit"))
      assert [observation] = criterion["observe"]
      assert observation["type"] == "exunit"
      assert observation["suite"] == "unit"
      assert observation["ac"] == "EXP-1/AC-2"
      refute Map.has_key?(observation, "test")
    end

    test "invalid exunit declarations are refused" do
      bad = fn replacement ->
        text =
          String.replace(
            @task,
            "exunit:\n  suite: unit\n  test: test/calc_test.exs::adds",
            replacement
          )

        assert {:error, problems} = Task.parse(text)
        Enum.join(problems, " ")
      end

      assert bad.("exunit:\n  suite: unit\n  test: test/calc_test.exs") =~ "file::test name"
      assert bad.("exunit:\n  suite: unit\n  test: lib/calc_test.exs::adds") =~ "under test/"
      assert bad.("exunit:\n  suite: unit") =~ "needs a test"
      assert bad.("exunit:\n  suite: unit\n  test: test/a_test.exs::a\n  ac: X") =~ "not both"
      assert bad.("exunit:\n  test: test/a_test.exs::a") =~ "needs a suite"

      assert bad.("exunit:\n  suite: unit\n  test: test/a_test.exs::a\n  extra: x") =~
               "unknown exunit key"

      read_only =
        String.replace(@task, "title: Make add", "title: Make add\nread_only: true")

      assert {:error, problems} = Task.parse(read_only)
      assert Enum.any?(problems, &(&1 =~ "a read-only task has no exunit check"))

      both = String.replace(@task, "title: Make add", "title: Make add\ntest: mix test")

      assert {:error, problems} = Task.parse(both)
      assert Enum.any?(problems, &(&1 =~ "not both"))
    end
  end
end
