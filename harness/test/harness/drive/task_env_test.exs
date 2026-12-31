defmodule Harness.Drive.TaskEnvTest do
  @moduledoc """
  A task's declared environment names (`env:`): parsed, validated, carried into
  the approved `AC-check` criterion and its command check, and refusing to
  declare a harness variable by name without ever showing its value.
  """
  use ExUnit.Case, async: false

  alias Harness.Drive
  alias Harness.Drive.Task
  alias Harness.Mission.Catalogue

  @task """
  ---
  title: Add a greeting
  test: test -f lib/greeting.txt
  scope:
    - lib/**
  env:
    - PGPASSWORD
    - DECLARED_TOKEN
  ---
  Create lib/greeting.txt saying hello.
  """

  defp with_env(name, value, fun) do
    saved = System.get_env(name)
    System.put_env(name, value)

    try do
      fun.()
    after
      if saved, do: System.put_env(name, saved), else: System.delete_env(name)
    end
  end

  test "env names parse, ride on the AC-check observation and change the criterion lock" do
    assert {:ok, task} = Task.parse(@task)
    assert task.env == ["PGPASSWORD", "DECLARED_TOKEN"]

    item = Task.to_item(task, "v1")
    check = Enum.find(item.criteria, &String.ends_with?(&1["id"], "/AC-check"))
    assert [observation] = check["observe"]
    assert observation["env"] == ["PGPASSWORD", "DECLARED_TOKEN"]

    plain = Task.to_item(%{task | env: []}, "v1")
    check_plain = Enum.find(plain.criteria, &String.ends_with?(&1["id"], "/AC-check"))
    assert [obs_plain] = check_plain["observe"]
    refute Map.has_key?(obs_plain, "env")
    refute item.criteria_lock == plain.criteria_lock

    specs = Catalogue.checks_from_criteria(item.criteria)
    command = Enum.find(specs, &(&1["id"] == "task-test"))
    assert command["env"] == ["PGPASSWORD", "DECLARED_TOKEN"]
  end

  test "bad env declarations are refused" do
    assert {:error, problems} =
             Task.parse(String.replace(@task, "  - PGPASSWORD", "  - 9not-a-name"))

    assert Enum.any?(problems, &(&1 =~ "env names must be environment variable names"))

    map_form =
      String.replace(@task, "env:\n  - PGPASSWORD\n  - DECLARED_TOKEN", "env:\n  path: x")

    assert {:error, problems} = Task.parse(map_form)
    assert Enum.any?(problems, &(&1 =~ "env is a list of variable names"))

    read_only =
      String.replace(@task, "title: Add a greeting", "title: Add a greeting\nread_only: true")

    assert {:error, problems} = Task.parse(read_only)
    assert Enum.any?(problems, &(&1 =~ "a read-only task has no env"))
  end

  test "declaring a harness variable is refused by name, never by value" do
    with_env("HARNESS_MODEL_KEY", "synthetic-harness-value-42", fn ->
      text = """
      ---
      title: Add a greeting
      test: test -f lib/greeting.txt
      scope:
        - lib/**
      env:
        - HARNESS_MODEL_KEY
      ---
      Create lib/greeting.txt saying hello.
      """

      assert {:error, problems} = Drive.submit(text, repo: "/nonexistent-repo-for-this-test")
      reason = Enum.join(problems, " / ")
      assert reason =~ "HARNESS_MODEL_KEY"
      refute reason =~ "synthetic-harness-value-42"
    end)
  end

  test "a declared name that the harness does not hold is simply absent from the child" do
    entries =
      Harness.Execution.ChildEnv.for_child(
        closed_view: false,
        env: %{"PATH" => "/bin", "DECLARED_TOKEN" => "value"},
        allowed: ["DECLARED_TOKEN", "MISSING_DECLARED_TOKEN"]
      )
      |> Map.new()

    assert entries["DECLARED_TOKEN"] == "value"
    refute Map.has_key?(entries, "MISSING_DECLARED_TOKEN")
  end
end
