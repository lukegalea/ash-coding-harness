defmodule Harness.DriveTest do
  @moduledoc """
  Driving the harness: the task contract, the diff, the `command` check, and one run from
  `submit` to a person's decision (scripted model, a real git worktree in a scratch directory).

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Run.Stepper
  alias Harness.Drive
  alias Harness.Drive.{Diff, Task}
  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Mission.{Checks, Workspace}
  alias Harness.Repo
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()

  @task """
  ---
  title: Add a greeting
  test: test -f lib/greeting.txt
  scope:
    - lib/**
    - test/**
  ---
  Create lib/greeting.txt saying hello.
  """

  describe "Task.parse/1" do
    test "reads the front matter and the goal" do
      assert {:ok, task} = Task.parse(@task)
      assert task.test == "test -f lib/greeting.txt"
      assert task.scope == ["lib/**", "test/**"]
      assert task.goal == "Create lib/greeting.txt saying hello."
      assert task.read_only == false
    end

    test "refuses a task that changes files with no test command and no scope, naming both" do
      assert {:error, problems} = Task.parse("---\ntitle: x\n---\nDo it.\n")
      assert Enum.any?(problems, &(&1 =~ "test command"))
      assert Enum.any?(problems, &(&1 =~ "scope"))
    end

    test "a read-only task needs neither, and refuses both" do
      assert {:ok, %{read_only: true, scope: []}} =
               Task.parse("---\nread_only: true\n---\nWhat is X?\n")

      assert {:error, [problem]} =
               Task.parse("---\nread_only: true\ntest: mix test\n---\nWhat?\n")

      assert problem =~ "no test command"
    end

    test "refuses a scope that leaves the repository, an unknown key and a missing front matter" do
      assert {:error, [problem]} = Task.parse("---\ntest: true\nscope:\n  - ../x\n---\nDo.\n")
      assert problem =~ "inside the repository"

      assert {:error, [problem]} =
               Task.parse("---\ntest: true\nscope:\n  - lib/**\nfoo: 1\n---\nDo.\n")

      assert problem =~ "unknown key"
      assert {:error, [problem]} = Task.parse("just text")
      assert problem =~ "front matter"
    end

    test "the item's criteria carry the test command, so the approved lock covers it" do
      {:ok, task} = Task.parse(@task)
      item = Task.to_item(task, "k")
      assert [check, scope] = item.criteria

      assert [%{"command" => "test -f lib/greeting.txt", "check" => "task-test"}] =
               check["observe"]

      assert [%{"type" => "footprint", "within" => ["lib/**", "test/**"]}] = scope["observe"]

      {:ok, other} = Task.parse(String.replace(@task, "test -f", "test -d"))
      refute item.criteria_lock == Task.to_item(other, "k").criteria_lock
    end
  end

  describe "Diff.outside_scope/2" do
    test "globs: * stays in a segment, ** crosses them" do
      files =
        for p <- ["lib/a.ex", "lib/x/b.ex", "mix.exs", "test/a_test.exs"], do: %{"path" => p}

      assert Diff.outside_scope(files, ["lib/*.ex", "test/**"]) == ["lib/x/b.ex", "mix.exs"]
      assert Diff.outside_scope(files, ["lib/**", "test/**"]) == ["mix.exs"]
    end
  end

  describe "the command check" do
    setup do
      dir = Harness.TestTmp.dir("drive-cmd")
      File.mkdir_p!(Path.join(dir, "sub"))
      File.write!(Path.join(dir, "sub/ok.txt"), "x")
      on_exit(fn -> File.rm_rf!(dir) end)
      %{dir: dir}
    end

    test "records the exit status, in a directory under the worktree", %{dir: dir} do
      specs = [
        %{"id" => "a", "kind" => "command", "command" => "test -f ok.txt", "cwd" => "sub"},
        %{"id" => "b", "kind" => "command", "command" => "exit 3"}
      ]

      assert [%{"id" => "a", "kind" => "probe", "exit" => 0}, %{"id" => "b", "exit" => 3}] =
               Checks.run(dir, specs)
    end

    test "a directory outside the worktree is not run", %{dir: dir} do
      assert [] ==
               Checks.run(dir, [
                 %{"id" => "a", "kind" => "command", "command" => "true", "cwd" => ".."}
               ])
    end
  end

  describe "a run from submit to decision" do
    setup do
      {:ok, _} = Application.ensure_all_started(:harness)

      unless table?("agent_missions"),
        do: raise("harness test database is not migrated (agent_missions missing)")

      runtime = Application.get_env(:harness, Harness.AgentRuntime, [])
      done = Application.get_env(:harness, Harness.Mission.DoneCondition)

      Application.put_env(
        :harness,
        Harness.AgentRuntime,
        runtime
        |> Keyword.put(:req_llm, ScriptedModel)
        |> Keyword.put_new(:model, "openai:gpt-4o-mini")
      )

      repo = git_repo!()
      key = "drive-test-#{System.unique_integer([:positive])}"
      version = publish!(key)
      workspace = workspace!(repo)

      on_exit(fn ->
        Application.put_env(:harness, Harness.AgentRuntime, runtime)

        if done,
          do: Application.put_env(:harness, Harness.Mission.DoneCondition, done),
          else: Application.delete_env(:harness, Harness.Mission.DoneCondition)

        cleanup(version.id, workspace.id)
        File.rm_rf!(repo)
      end)

      %{repo: repo, key: key, workspace: workspace}
    end

    test "a run whose result passes its test completes; the diff, verdict and events read back",
         %{repo: repo, key: key, workspace: workspace} do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      File.write!(Path.join(repo, "lib/greeting.txt"), "hello\n")

      assert {:ok, %{run_id: run_id, mission_id: mission_id}} =
               Drive.submit(@task, workspace: workspace.id, agent: key)

      assert is_binary(mission_id)
      assert {:ok, %{status: :queued, blocked_on: "none"}} = Drive.status(run_id)

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)

      assert {:ok, %{status: :completed, blocked_on: "none"}} = Drive.status(run_id)

      assert {:ok, %{verdict: "met", criteria: criteria, ended: %{status: :completed}}} =
               Drive.verdict(run_id)

      assert Enum.all?(criteria, &(&1.verdict == "met" and is_list(&1.reasons)))

      # What the run said: a read-only task's reply is read from here.
      assert {:ok, %{answer: answer}} = Drive.verdict(run_id)
      assert is_binary(answer) and answer =~ "done"

      assert {:ok, %{files: [%{"path" => "lib/greeting.txt"}], patch: patch, outside_scope: []}} =
               Drive.diff(run_id)

      assert patch =~ "+hello"
      assert {:ok, %{events: [], cursor: 0}} = Drive.events(run_id, 0)

      # A met run is completed already; accepting it is the person's act over the diff, bound to its digest.
      assert {:ok, %{digest: digest}} = Drive.diff(run_id)
      assert {:error, {:diff_changed, ^digest}} = Drive.decide(run_id, :accept, digest: "0")

      assert {:ok, %{status: :completed, decision: :accept}} =
               Drive.decide(run_id, :accept, digest: digest)
    end

    test "a run the checks cannot decide waits for review; accept is bound to the diff the person read",
         %{repo: repo, key: key, workspace: workspace} do
      # No check records: the test criterion is unknown, and unknown never passes.
      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs -> [] end
      )

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      File.write!(Path.join(repo, "lib/greeting.txt"), "hello\n")

      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)

      assert {:ok, %{status: :waiting, blocked_on: "review"}} = Drive.status(run_id)

      # The criterion the checks could not decide says why.
      assert {:ok, %{verdict: verdict, criteria: criteria}} = Drive.verdict(run_id)
      assert verdict in ["insufficient", "review"]
      assert %{reasons: [_ | _]} = Enum.find(criteria, &(&1.verdict != "met"))

      assert {:ok, %{digest: digest}} = Drive.diff(run_id)

      # No digest, a stale digest: refused, the run still waits.
      assert {:error, :digest_required} = Drive.decide(run_id, :accept)
      assert {:error, {:diff_changed, ^digest}} = Drive.decide(run_id, :accept, digest: "0")
      assert {:ok, %{blocked_on: "review"}} = Drive.status(run_id)

      # The worktree moves after the person read the diff: the digest they hold no longer binds.
      File.write!(Path.join(repo, "lib/greeting.txt"), "hello, world\n")
      assert {:error, {:diff_changed, new}} = Drive.decide(run_id, :accept, digest: digest)
      assert new != digest

      assert {:ok, %{status: :completed, decision: :accept}} =
               Drive.decide(run_id, :accept, digest: new)

      assert {:ok, %{blocked_on: "none", status: :completed}} = Drive.status(run_id)
    end

    test "reject needs a reason and fails the run; a run that has not finished can be cancelled",
         %{key: key, workspace: workspace} do
      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs -> [] end
      )

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)

      assert {:error, :reason_required} = Drive.decide(run_id, :reject)
      assert {:ok, %{status: :failed}} = Drive.decide(run_id, :reject, reason: "not what I asked")
      assert {:error, {:not_decidable, _}} = Drive.decide(run_id, :reject, reason: "again")

      assert {:ok, %{run_id: second}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      assert {:ok, %{status: :cancelled}} = Drive.cancel(second)
      assert {:error, {:not_cancellable, _}} = Drive.cancel(second)
    end

    test "a task is refused for a model the runtime does not run, and for a workspace that is not ready",
         %{key: key, workspace: workspace} do
      assert {:error, [msg]} =
               Drive.submit(String.replace(@task, "title:", "model: nope\ntitle:"),
                 workspace: workspace.id,
                 agent: key
               )

      assert msg =~ "model"
      assert {:error, [msg]} = Drive.submit(@task, workspace: Ecto.UUID.generate(), agent: key)
      assert msg =~ "no workspace"
      assert {:error, [msg]} = Drive.submit(@task, agent: key)
      assert msg =~ "needs one"
    end
  end

  describe "a task in a repository of its own" do
    setup do
      {:ok, _} = Application.ensure_all_started(:harness)

      unless table?("agent_missions"),
        do: raise("harness test database is not migrated (agent_missions missing)")

      runtime = Application.get_env(:harness, Harness.AgentRuntime, [])
      done = Application.get_env(:harness, Harness.Mission.DoneCondition)

      Application.put_env(
        :harness,
        Harness.AgentRuntime,
        runtime
        |> Keyword.put(:req_llm, ScriptedModel)
        |> Keyword.put_new(:model, "openai:gpt-4o-mini")
      )

      # No check records: the test criterion is unknown, so the run waits for a person.
      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs -> [] end
      )

      repo = git_repo!()
      worktrees = Harness.TestTmp.dir("drive-worktrees")
      System.put_env("HARNESS_DRIVE_WORKTREES", worktrees)
      key = "drive-repo-#{System.unique_integer([:positive])}"
      version = publish!(key)

      on_exit(fn ->
        System.delete_env("HARNESS_DRIVE_WORKTREES")
        Application.put_env(:harness, Harness.AgentRuntime, runtime)

        if done,
          do: Application.put_env(:harness, Harness.Mission.DoneCondition, done),
          else: Application.delete_env(:harness, Harness.Mission.DoneCondition)

        cleanup_repo_task(version.id)
        File.rm_rf!(repo)
        File.rm_rf!(worktrees)
      end)

      %{repo: repo, key: key, worktrees: worktrees}
    end

    test "accept commits the reviewed diff to the task's branch and touches nothing of the repository's",
         %{repo: repo, key: key} do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      main_before = git!(repo, ["rev-parse", "main"])

      assert {:ok, %{run_id: run_id, branch: "harness/" <> _ = branch, workspace_id: wid}} =
               Drive.submit(@task, repo: repo, agent: key)

      workspace = Ash.get!(Workspace, wid, actor: @owner)
      assert workspace.base == main_before
      assert File.dir?(workspace.path)
      assert File.read!(Path.join(workspace.path, "lib/keep.txt")) == "keep\n"

      # The test plays the agent: it writes in the task's checkout, not in the repository.
      File.write!(Path.join(workspace.path, "lib/greeting.txt"), "hello\n")
      refute File.exists?(Path.join(repo, "lib/greeting.txt"))

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{blocked_on: "review"}} = Drive.status(run_id)

      assert {:ok, %{digest: digest, files: [%{"path" => "lib/greeting.txt"}]}} =
               Drive.diff(run_id)

      assert {:ok, %{status: :completed, branch: ^branch, commit: commit}} =
               Drive.decide(run_id, :accept, digest: digest)

      assert is_binary(commit)
      assert git!(repo, ["rev-parse", "main"]) == main_before
      assert git!(repo, ["show", branch <> ":lib/greeting.txt"]) == "hello"
      refute File.exists?(Path.join(repo, "lib/greeting.txt"))
      # The commit does not move the diff the person accepted.
      assert {:ok, %{digest: ^digest}} = Drive.diff(run_id)

      assert {:ok, %{branch_kept: true}} = Drive.release(run_id)
      refute File.exists?(workspace.path)
      assert git!(repo, ["show", branch <> ":lib/greeting.txt"]) == "hello"
    end

    test "a met run's change stays uncommitted until the person accepts its diff", %{
      repo: repo,
      key: key
    } do
      Application.delete_env(:harness, Harness.Mission.DoneCondition)
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id, branch: branch, workspace_id: wid}} =
               Drive.submit(@task, repo: repo, agent: key)

      workspace = Ash.get!(Workspace, wid, actor: @owner)
      File.write!(Path.join(workspace.path, "lib/greeting.txt"), "hello\n")

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{verdict: "met"}} = Drive.verdict(run_id)

      # Completed, and nothing is on the branch: the diff is waiting for a person.
      assert git!(repo, ["rev-list", "--count", workspace.base <> ".." <> branch]) == "0"
      assert {:ok, %{digest: digest}} = Drive.diff(run_id)

      assert {:ok, %{commit: commit, branch: ^branch}} =
               Drive.decide(run_id, :accept, digest: digest)

      assert is_binary(commit)
      assert git!(repo, ["rev-list", "--count", workspace.base <> ".." <> branch]) == "1"

      # Accepting twice commits nothing more.
      assert {:ok, %{commit: nil}} = Drive.decide(run_id, :accept, digest: digest)
    end

    test "release deletes the branch of a task nobody accepted, and only a finished task is released",
         %{repo: repo, key: key} do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id, branch: branch, workspace_id: wid}} =
               Drive.submit(@task, repo: repo, agent: key)

      path = Ash.get!(Workspace, wid, actor: @owner).path
      assert {:error, {:not_ended, :queued}} = Drive.release(run_id)

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{status: :failed}} = Drive.decide(run_id, :reject, reason: "no")

      assert {:ok, %{branch_kept: false}} = Drive.release(run_id)
      refute File.exists?(path)

      assert {:error, _} =
               System.cmd("git", ["-C", repo, "rev-parse", "--verify", "-q", branch])
               |> as_result()
    end

    test "a path that is not a repository's top level, a bad base and both-or-neither are refused, leaving nothing",
         %{repo: repo, key: key, worktrees: worktrees} do
      assert {:error, [msg]} = Drive.submit(@task, repo: Path.join(repo, "lib"), agent: key)
      assert msg =~ "not the top level"
      assert {:error, [msg]} = Drive.submit(@task, repo: "/nonexistent-" <> key, agent: key)
      assert msg =~ "not a git repository"
      assert {:error, [msg]} = Drive.submit(@task, repo: repo, base: "no-such-ref", agent: key)
      assert msg =~ "not a commit"
      assert {:error, [msg]} = Drive.submit(@task, repo: repo, workspace: "x", agent: key)
      assert msg =~ "not both"
      assert {:error, [msg]} = Drive.submit(@task, agent: key)
      assert msg =~ "needs one"
      assert not File.dir?(worktrees) or File.ls!(worktrees) == []
    end

    test "a task whose mission cannot be defined leaves no checkout behind", %{
      repo: repo,
      worktrees: worktrees
    } do
      assert {:error, [_]} = Drive.submit(@task, repo: repo, agent: "no-such-agent-version")
      assert not File.dir?(worktrees) or File.ls!(worktrees) == []
      assert git!(repo, ["branch", "--list", "harness/*"]) == ""
    end
  end

  test "blocked_on/2 maps every waiting reason to the closed set" do
    values = Drive.blocked_on_values()

    for {run, reading} <- [
          {%{status: :waiting, blocked_on: :review}, nil},
          {%{status: :waiting, blocked_on: :limit}, nil},
          {%{status: :waiting, blocked_on: :budget}, nil},
          {%{status: :waiting, blocked_on: :human}, nil},
          {%{status: :waiting, blocked_on: :tools}, nil},
          {%{status: :failed, error_code: "deadline_passed"}, nil},
          {%{status: :failed, error_code: "timeout_connect"}, nil},
          {%{status: :failed, error_code: "other"}, nil},
          {%{status: :completed}, nil}
        ] do
      assert Drive.blocked_on(run, reading) in values
    end

    assert Drive.blocked_on(%{status: :failed, error_code: "deadline_passed"}, nil) == "deadline"

    assert Drive.blocked_on(%{status: :failed, error_code: "timeout_connect"}, nil) ==
             "model_unavailable"

    assert Drive.blocked_on(%{status: :waiting, blocked_on: :budget}, nil) == "limit"
  end

  # -- fixtures --------------------------------------------------------------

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

  defp as_result({out, 0}), do: {:ok, out}
  defp as_result({out, _}), do: {:error, out}

  defp cleanup_repo_task(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_missions WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end

  defp workspace!(repo) do
    {:ok, workspace} =
      Ash.create(Workspace, %{path: repo, base: "main"}, action: :provision, actor: @owner)

    {:ok, workspace} = Ash.update(workspace, %{}, action: :mark_ready, actor: @owner)
    workspace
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

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: do the task.",
          model_profile: "default",
          toolset: [],
          limits: %{
            max_steps: 20,
            max_tool_calls: 20,
            deadline: 600,
            token_budget: 100_000,
            max_repairs: 2
          },
          output_type: "string"
        },
        action: :create_draft,
        actor: @owner
      )

    {:ok, published} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: @owner
      )

    published
  end

  defp cleanup(version_id, workspace_id) do
    id = Ecto.UUID.dump!(version_id)

    for {sql, arg} <- [
          {"DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM runs WHERE agent_version_id = $1", id},
          {"DELETE FROM agent_missions WHERE agent_version_id = $1", id},
          {"DELETE FROM agent_versions WHERE id = $1", id},
          {"DELETE FROM workspaces WHERE id = $1", Ecto.UUID.dump!(workspace_id)}
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [arg])
    end
  end
end
