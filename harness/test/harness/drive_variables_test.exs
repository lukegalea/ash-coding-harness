defmodule Harness.DriveVariablesTest do
  @moduledoc """
  `Drive.submit/2` starts an agent whose instructions name `{{variables}}`:
  the caller gives them in `variables:` (string keys), `goal` defaults to the
  task's goal, everything else is the caller's, and a missing name is refused
  before any worktree or mission is made.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Run.Stepper
  alias Harness.Drive
  alias Harness.Execution.{Identity, Run}
  alias Harness.Repo
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()

  @task """
  ---
  title: Review the change
  test: test -f lib/greeting.txt
  scope:
    - lib/**
  ---
  Review the change in the workspace.
  """

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)

    unless table?("agent_missions"),
      do: raise("harness test database is not migrated (agent_missions missing)")

    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    roles = Harness.Dev.Seeds.seed_roles()
    repo = git_repo!()
    key = "drive-vars-#{System.unique_integer([:positive])}"
    # The drive's worktree root: the same directory the checkouts land in, so
    # "nothing was made" is asserted against the real root.
    worktrees = Harness.TestTmp.dir("drive-vars-worktrees")
    System.put_env("HARNESS_DRIVE_WORKTREES", worktrees)

    on_exit(fn ->
      System.delete_env("HARNESS_DRIVE_WORKTREES")
      Application.put_env(:harness, Harness.AgentRuntime, runtime)
      cleanup_versions(Enum.map(roles, & &1.id))
      File.rm_rf!(repo)
      File.rm_rf!(worktrees)
    end)

    %{repo: repo, key: key}
  end

  # Each role agent's instructions name their own variables (the package's
  # role texts): the caller gives the non-goal ones, `goal` defaults to the
  # task's goal where the role names it, and submit starts the run.
  for {role, vars} <- [
        {"planner", %{"change_summary" => "lib/greeting.txt added"}},
        {"coder", %{"change_summary" => "lib/greeting.txt added", "task" => "Add the greeting"}},
        {"reviewer", %{"change_summary" => "lib/greeting.txt added"}},
        {"verifier",
         %{"change_summary" => "lib/greeting.txt added", "acceptance" => "test passes"}}
      ] do
    test "submit starts the #{role} role with its variables and the first step runs", %{
      repo: repo,
      key: key
    } do
      ScriptedModel.script!(["SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id}} =
               Drive.submit(@task,
                 repo: repo,
                 key: key,
                 agent: "harness.role.#{unquote(role)}",
                 variables: unquote(Macro.escape(vars))
               )

      run = Ash.get!(Run, run_id, actor: @owner)
      assert run.variables["change_summary"] == "lib/greeting.txt added"
      assert run.variables["_harness_calls_left"] == "on"

      if "goal" in AshAgent.AgentVersion.Definition.variables(run_instructions(run)) do
        assert run.variables["goal"] == "Review the change in the workspace."
      end

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)

      cleanup_run(run_id)
    end
  end

  defp run_instructions(run) do
    case Ash.get(Harness.Execution.AgentVersion, run.agent_version_id, authorize?: false) do
      {:ok, version} -> version.instructions
      _ -> nil
    end
  end

  test "a missing variable is refused before any worktree or mission is made", %{
    repo: repo,
    key: key
  } do
    before = git!(repo, ["branch", "--list"])
    worktrees = Harness.Drive.Checkout.root()
    File.mkdir_p!(worktrees)
    worktrees_before = File.ls!(worktrees)

    assert {:error, errors} =
             Drive.submit(@task,
               repo: repo,
               key: key,
               agent: "harness.role.reviewer",
               variables: %{}
             )

    assert is_list(errors) and Enum.any?(errors, &(&1 =~ "change_summary"))

    # Nothing was made: no worktree under the drive root, and no workspace row.
    made = worktrees |> File.ls!() |> Enum.reject(&(&1 in worktrees_before))

    assert made == []
    assert git!(repo, ["branch", "--list"]) == before

    {:ok, %{rows: [[0]]}} =
      Ecto.Adapters.SQL.query(
        Repo,
        "SELECT count(*) FROM workspaces WHERE branch LIKE '%#{key}%'"
      )
  end

  defp git_repo! do
    dir = Harness.TestTmp.dir("drive-repo")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/keep.txt"), "keep\n")

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "."],
          ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "base"]
        ] do
      {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    end

    dir
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(out)
  end

  defp cleanup_versions(ids) do
    for id <- ids do
      Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
        Ecto.UUID.dump!(id)
      ])
    end
  end

  defp cleanup_run(run_id) do
    for sql <- [
          "DELETE FROM agent_steps WHERE run_id = $1",
          "DELETE FROM runs WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [Ecto.UUID.dump!(run_id)])
    end
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end
end
