defmodule Harness.Drive.SandboxDeclarationTest do
  @moduledoc """
  A Drive task can declare a sandbox check (`sandbox:` front matter): the spec
  is derived from the approved criterion (so the check name and deadline are
  part of the criterion's lock), the sandbox check runs through the done-condition's
  checks (`Harness.Mission.Checks` → `Harness.Mission.Sandbox`), and the
  `AC-sandbox` criterion reads that check by id: exit 0 is met, a failed run is
  not_met, and a check that did not run never passes. No runner, no model.
  """
  use ExUnit.Case, async: false

  alias AshAcceptance.AgentRun
  alias Harness.Drive.Task
  alias Harness.Mission.Catalogue

  @task """
  ---
  title: Add a greeting
  test: test -f lib/greeting.txt
  scope:
    - lib/**
  sandbox:
    check: test
    deadline_s: 600
  ---
  Create lib/greeting.txt saying hello.
  """

  defp parse(text) do
    assert {:ok, task} = Task.parse(text)
    task
  end

  describe "the sandbox block" do
    test "is parsed and carried to the item's AC-sandbox criterion" do
      task = parse(@task)
      assert task.sandbox == %{check: "test", deadline_s: 600}

      item = Task.to_item(task, "greet")
      criterion = Enum.find(item.criteria, &(&1["id"] == "adhoc/greet/AC-sandbox"))
      assert criterion

      [observation] = criterion["observe"]

      assert observation == %{
               "type" => "probe",
               "check" => "task-sandbox",
               "sandbox" => %{"check" => "test", "deadline_s" => 600}
             }

      # The command check and the scope criterion are still there.
      assert Enum.any?(item.criteria, &(&1["id"] == "adhoc/greet/AC-check"))
      assert Enum.any?(item.criteria, &(&1["id"] == "adhoc/greet/AC-scope"))
    end

    test "defaults the deadline to 900 s and omits it only when the task does not declare sandbox" do
      task = parse(String.replace(@task, "  deadline_s: 600\n", ""))
      assert task.sandbox == %{check: "test", deadline_s: 900}

      item = Task.to_item(task, "greet")
      assert Catalogue.criteria_lock(item.criteria) =~ ~r/^[0-9a-f]{64}$/
    end

    test "a bare value, a missing check, an unknown key and an out-of-range deadline are refused" do
      assert {:error, reasons} =
               Task.parse(
                 String.replace(
                   @task,
                   "sandbox:\n  check: test\n  deadline_s: 600",
                   "sandbox: test"
                 )
               )

      assert Enum.any?(reasons, &(&1 =~ "sandbox needs a check"))

      assert {:error, reasons} = Task.parse(String.replace(@task, "  check: test\n", ""))
      assert Enum.any?(reasons, &(&1 =~ "sandbox needs a check"))

      assert {:error, reasons} =
               Task.parse(
                 String.replace(@task, "  deadline_s: 600", "  deadline_s: 600\n  runner: other")
               )

      assert Enum.any?(reasons, &(&1 =~ "unknown sandbox key"))

      for bad <- ["0", "3601", "ten"] do
        assert {:error, reasons} =
                 Task.parse(String.replace(@task, "deadline_s: 600", "deadline_s: #{bad}"))

        assert Enum.any?(reasons, &(&1 =~ "sandbox deadline_s"))
      end
    end

    test "a read-only task has no sandbox check" do
      read_only =
        """
        ---
        title: Answer
        read_only: true
        sandbox:
          check: test
        ---
        What does the module do?
        """

      assert {:error, reasons} = Task.parse(read_only)
      assert Enum.any?(reasons, &(&1 =~ "read-only task has no sandbox check"))
    end
  end

  describe "the check spec and the criterion" do
    test "checks_from_criteria derives the sandbox spec from the observation, alongside the command" do
      task = parse(@task)
      item = Task.to_item(task, "greet")

      specs = Catalogue.checks_from_criteria(item.criteria)

      assert %{
               "id" => "task-sandbox",
               "kind" => "sandbox",
               "check" => "test",
               "deadline_s" => 600
             } =
               Enum.find(specs, &(&1["id"] == "task-sandbox"))

      assert %{"id" => "task-test", "kind" => "command", "command" => "test -f lib/greeting.txt"} =
               Enum.find(specs, &(&1["id"] == "task-test"))

      # A sandbox observation without deadline_s carries none; a malformed map is ignored.
      criteria = [
        %{
          "id" => "adhoc/x/AC-sandbox",
          "version" => 1,
          "wording" => "w",
          "observe" => [
            %{"type" => "probe", "check" => "task-sandbox", "sandbox" => %{"check" => "test"}}
          ]
        },
        %{
          "id" => "adhoc/x/AC-bad",
          "version" => 1,
          "wording" => "w",
          "observe" => [%{"type" => "probe", "check" => "task-bad", "sandbox" => "test"}]
        }
      ]

      assert [%{"id" => "task-sandbox", "kind" => "sandbox", "check" => "test"}] =
               Catalogue.checks_from_criteria(criteria)
    end

    test "AC-sandbox is met only by a sandbox record that exited 0, and a missing record never passes" do
      task = parse(@task)
      item = Task.to_item(task, "greet")
      criterion = Enum.find(item.criteria, &(&1["id"] == "adhoc/greet/AC-sandbox"))

      run = fn checks ->
        AgentRun.new!(%{
          "id" => "run-1",
          "agent" => "coder",
          "status" => "completed",
          "checks" => checks,
          "changes" => [%{"op" => "modified", "path" => "lib/greeting.txt"}]
        })
      end

      passed = %{
        "id" => "task-sandbox",
        "kind" => "sandbox",
        "exit" => 0,
        "output" => "",
        "evidence" => "sandbox",
        "sandbox" => %{"state" => "passed", "tested_tree" => "abc"}
      }

      failed = %{
        passed
        | "exit" => 1,
          "sandbox" => %{"state" => "failed", "tested_tree" => "abc"}
      }

      # The acceptance run gets a sandbox record as a probe (the package's check
      # kinds are compile, test and probe); its criterion reads it by id.
      assert [%{"id" => "task-sandbox", "kind" => "probe", "evidence" => "sandbox"}] =
               Harness.Mission.Evidence.agent_run_checks([passed])

      mapped = fn check -> Harness.Mission.Evidence.agent_run_checks([check]) end

      assert %{"verdict" => "met"} =
               AshAcceptance.AgentRun.Criterion.verdict(criterion, [run.(mapped.(passed))])

      assert %{"verdict" => "not_met"} =
               AshAcceptance.AgentRun.Criterion.verdict(criterion, [run.(mapped.(failed))])

      # No sandbox record (no transport configured: the check is left out): unknown, never met.
      assert %{"verdict" => "insufficient"} =
               AshAcceptance.AgentRun.Criterion.verdict(criterion, [run.([])])
    end
  end
end
