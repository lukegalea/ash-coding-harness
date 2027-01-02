defmodule Harness.DriveTest do
  @moduledoc """
  Driving the harness: the task contract, the diff, the `command` check, and one run from
  `submit` to a person's decision (scripted model, a real git worktree in a scratch directory).

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Run.Stepper
  alias Harness.Drive
  alias Harness.Drive.{Diff, StartingCheck, Task}
  alias Harness.Execution.{AgentVersion, Identity, Invocation, Run}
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

  # Evaluating this mixfile is how `mix deps.get` proves it ran: the marker it writes is
  # untracked, so a checkout without the ignore refuses, and one with it proceeds.
  @mix_exs """
  defmodule TaskRepo.MixProject do
    use Mix.Project

    def project do
      File.write!("mixfile_loaded", "deps.get evaluated this mixfile\\n")
      [app: :task_repo, version: "0.1.0", deps: []]
    end
  end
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

      # Landing to main is the owner's choice: the suites that land to main run
      # with the flag on, and its refusal has its own test. Landing to main is
      # signature-verified: the host's signing boundary is configured against
      # the suite's generated keypair (tests commit no keys), and accepted_run!
      # signs the way the owner signs on their machine.
      Application.put_env(:harness, :landing_to_main, true)

      signing_dir = Harness.TestTmp.dir("landing-signing")
      File.mkdir_p!(signing_dir)

      System.cmd(
        "ssh-keygen",
        [
          "-q",
          "-t",
          "ed25519",
          "-N",
          "",
          "-C",
          "landing-owner",
          "-f",
          Path.join(signing_dir, "owner_ed25519")
        ],
        stderr_to_stdout: true
      )

      File.write!(
        Path.join(signing_dir, "allowed_signers"),
        "landing-owner ssh-ed25519 " <>
          (Path.join(signing_dir, "owner_ed25519.pub")
           |> File.read!()
           |> String.split()
           |> Enum.at(1)) <> "\n"
      )

      File.chmod!(Path.join(signing_dir, "allowed_signers"), 0o400)
      File.chmod!(signing_dir, 0o500)

      Application.put_env(:harness, :acceptance_signing, %{
        allowed_signers: Path.join(signing_dir, "allowed_signers"),
        principal: "landing-owner",
        namespace: "harness-landing"
      })

      System.put_env("HARNESS_SIGNING_DIR", signing_dir)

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

      # Landing to main is signature-verified: the suite generates its own
      # keypair and configures the host's signing boundary against it (review:
      # tests commit no keys, and the config is host-only).
      signing_dir = Harness.TestTmp.dir("drive-signing")
      File.mkdir_p!(signing_dir)

      System.cmd(
        "ssh-keygen",
        [
          "-q",
          "-t",
          "ed25519",
          "-N",
          "",
          "-C",
          "suite-owner",
          "-f",
          Path.join(signing_dir, "owner_ed25519")
        ],
        stderr_to_stdout: true
      )

      File.write!(
        Path.join(signing_dir, "allowed_signers"),
        "suite-owner ssh-ed25519 " <>
          (Path.join(signing_dir, "owner_ed25519.pub")
           |> File.read!()
           |> String.split()
           |> Enum.at(1)) <> "\n"
      )

      File.chmod!(Path.join(signing_dir, "allowed_signers"), 0o400)
      File.chmod!(signing_dir, 0o500)

      Application.put_env(:harness, :landing_to_main, true)

      Application.put_env(:harness, :acceptance_signing, %{
        allowed_signers: Path.join(signing_dir, "allowed_signers"),
        principal: "suite-owner",
        namespace: "harness-landing"
      })

      System.put_env("HARNESS_SIGNING_DIR", signing_dir)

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

    test "a mission admits the agents delegate_to names, at their latest published versions",
         %{repo: repo, key: key, workspace: workspace} do
      # an unknown key refuses the define before any approval exists
      assert {:error, [reason]} =
               Drive.submit(@task,
                 repo: repo,
                 key: "delegate-unknown",
                 delegate_to: ["no.such.agent"]
               )

      assert reason =~ "no published version"

      ScriptedModel.script!(["SYNTHETIC: done."])

      assert {:ok, %{mission_id: mission_id}} =
               Drive.submit(@task, workspace: workspace.id, agent: key, delegate_to: [key])

      assert {:ok, mission} = Ash.get(Harness.Execution.Mission, mission_id, actor: @owner)
      assert [%{"key" => ^key, "version_id" => version_id}] = mission.admitted_agents
      assert is_binary(version_id)
    end

    test "a run whose result passes its test completes; the diff, verdict and events read back",
         %{repo: repo, key: key, workspace: workspace} do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id, mission_id: mission_id}} =
               Drive.submit(@task, workspace: workspace.id, agent: key)

      File.write!(Path.join(repo, "lib/greeting.txt"), "hello\n")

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

      assert {:error, {:diff_changed, ^digest}} =
               Drive.decide(run_id, :accept, digest: "0", actor: @owner)

      assert {:ok, %{status: :completed, decision: :accept}} =
               Drive.decide(run_id, :accept, digest: digest, actor: @owner)
    end

    test "the verdict lists unformatted Elixir files the run changed", %{
      repo: repo,
      key: key,
      workspace: workspace
    } do
      File.write!(Path.join(repo, "mix.exs"), """
      defmodule TaskRepo.MixProject do
        use Mix.Project
        def project, do: [app: :task_repo, version: "0.1.0", deps: []]
      end
      """)

      File.write!(Path.join(repo, ".formatter.exs"), "[inputs: [\"lib/**/*.ex\"]]\n")
      git!(repo, ["add", "mix.exs", ".formatter.exs"])
      git!(repo, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "mix"])

      if Harness.Execution.ClosedChildView.available?() do
        ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

        assert {:ok, %{run_id: run_id}} =
                 Drive.submit(@task,
                   workspace: workspace.id,
                   agent: key,
                   variables: %{"_harness_child_view" => "closed"}
                 )

        File.mkdir_p!(Path.join(repo, "lib"))
        File.write!(Path.join(repo, "lib/greeting.txt"), "hello\n")

        File.write!(
          Path.join(repo, "lib/greeting.ex"),
          "defmodule Greeting do\n  def hi, do:  :hi\nend\n"
        )

        assert {:ok, %{formatting: %{result: "not_known", reason: "this run was not checked"}}} =
                 Drive.verdict(run_id)

        parent = self()
        handler = "format-count-#{System.unique_integer([:positive])}"

        :telemetry.attach(
          handler,
          [:harness, :drive, :formatting],
          fn _event, _measurements, _metadata, pid -> send(pid, :format_check) end,
          parent
        )

        on_exit(fn -> :telemetry.detach(handler) end)

        assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
        assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)
        assert_receive :format_check, 5_000
        refute_receive :format_check, 100

        assert {:ok,
                %{formatting: %{result: "not_formatted", unformatted: unformatted, unchecked: []}}} =
                 Drive.verdict(run_id)

        assert "lib/greeting.ex" in unformatted

        assert {:ok, %{formatting: %{result: "not_formatted"}}} = Drive.verdict(run_id)
        refute_receive :format_check, 100
      end
    end

    test "a run waiting for review shows formatting and its digest; a repair rechecks after the file is formatted",
         %{
           repo: repo,
           key: key,
           workspace: workspace
         } do
      done = Application.get_env(:harness, Harness.Mission.DoneCondition)

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs -> [] end
      )

      on_exit(fn ->
        if done,
          do: Application.put_env(:harness, Harness.Mission.DoneCondition, done),
          else: Application.delete_env(:harness, Harness.Mission.DoneCondition)
      end)

      File.write!(Path.join(repo, "mix.exs"), """
      defmodule TaskRepo.MixProject do
        use Mix.Project
        def project, do: [app: :task_repo, version: "0.1.0", deps: []]
      end
      """)

      File.write!(Path.join(repo, ".formatter.exs"), "[inputs: [\"lib/**/*.ex\"]]\n")
      git!(repo, ["add", "mix.exs", ".formatter.exs"])
      git!(repo, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "mix"])

      if Harness.Execution.ClosedChildView.available?() do
        ScriptedModel.script!([
          "SYNTHETIC: done.",
          "SYNTHETIC: done.",
          "SYNTHETIC: repaired.",
          "SYNTHETIC: repaired."
        ])

        assert {:ok, %{run_id: run_id}} =
                 Drive.submit(@task,
                   workspace: workspace.id,
                   agent: key,
                   variables: %{"_harness_child_view" => "closed"}
                 )

        File.mkdir_p!(Path.join(repo, "lib"))
        File.write!(Path.join(repo, "lib/greeting.txt"), "hello\n")

        File.write!(
          Path.join(repo, "lib/greeting.ex"),
          "defmodule Greeting do\n  def hi, do:  :hi\nend\n"
        )

        parent = self()
        handler = "format-wait-#{System.unique_integer([:positive])}"

        :telemetry.attach(
          handler,
          [:harness, :drive, :formatting],
          fn _event, _measurements, _metadata, pid -> send(pid, :format_check) end,
          parent
        )

        on_exit(fn -> :telemetry.detach(handler) end)

        assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
        assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)
        assert_receive :format_check, 5_000

        assert {:ok, %{status: :waiting, blocked_on: "review"}} = Drive.status(run_id)
        assert {:ok, %{digest: old_digest}} = Drive.diff(run_id)

        assert {:ok,
                %{
                  formatting: %{
                    result: "not_formatted",
                    unformatted: ["lib/greeting.ex"],
                    unchecked: [],
                    digest: ^old_digest
                  }
                }} = Drive.verdict(run_id)

        assert {:ok, %{status: :queued, decision: :repair}} =
                 Drive.decide(run_id, :repair, note: "format the greeting", actor: @owner)

        File.write!(
          Path.join(repo, "lib/greeting.ex"),
          "defmodule Greeting do\n  def hi, do: :hi\nend\n"
        )

        assert :ok = step_until_waiting(run_id, 20)
        assert_receive :format_check, 5_000
        assert {:ok, %{status: :waiting, blocked_on: "review"}} = Drive.status(run_id)
        assert {:ok, %{digest: new_digest}} = Drive.diff(run_id)
        assert new_digest != old_digest

        assert {:ok,
                %{
                  formatting: %{
                    result: "formatted",
                    unformatted: [],
                    unchecked: [],
                    digest: ^new_digest
                  }
                }} = Drive.verdict(run_id)

        assert {:ok, %{status: :completed}} =
                 Drive.decide(run_id, :accept, digest: new_digest, actor: @owner)

        refute_receive :format_check, 100

        assert {:ok, %{formatting: %{result: "formatted", digest: ^new_digest}}} =
                 Drive.verdict(run_id)
      end
    end

    test "a hanging formatter times out, the run ends and the verdict is unchanged", %{
      repo: repo,
      key: key,
      workspace: workspace
    } do
      old_timeout = Application.get_env(:harness, :format_timeout_ms)
      Application.put_env(:harness, :format_timeout_ms, 300)

      on_exit(fn ->
        if old_timeout,
          do: Application.put_env(:harness, :format_timeout_ms, old_timeout),
          else: Application.delete_env(:harness, :format_timeout_ms)
      end)

      File.write!(Path.join(repo, "mix.exs"), """
      defmodule TaskRepo.MixProject do
        use Mix.Project
        def project, do: [app: :task_repo, version: "0.1.0", deps: []]
      end
      """)

      File.write!(
        Path.join(repo, ".formatter.exs"),
        "Process.sleep(60_000)\n[inputs: [\"lib/**/*.ex\"]]\n"
      )

      git!(repo, ["add", "mix.exs", ".formatter.exs"])
      git!(repo, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "mix"])

      if Harness.Execution.ClosedChildView.available?() do
        ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

        assert {:ok, %{run_id: run_id}} =
                 Drive.submit(@task,
                   workspace: workspace.id,
                   agent: key,
                   variables: %{"_harness_child_view" => "closed"}
                 )

        File.mkdir_p!(Path.join(repo, "lib"))
        File.write!(Path.join(repo, "lib/greeting.txt"), "hello\n")

        File.write!(
          Path.join(repo, "lib/greeting.ex"),
          "defmodule Greeting do\n  def hi, do: :hi\nend\n"
        )

        assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
        assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)

        assert {:ok,
                %{
                  verdict: "met",
                  decision: nil,
                  formatting: %{result: "not_known", reason: reason}
                }} = Drive.verdict(run_id)

        assert reason =~ "timed out"
      end
    end

    test "records the starting-tree check and shows it in status, runs and the verdict", %{
      workspace: workspace,
      key: key
    } do
      assert {:ok, %{run_id: failed_id}} =
               Drive.submit(@task, workspace: workspace.id, agent: key)

      assert {:ok, %{starting_check: %{result: "failed", message: failed_message}}} =
               Drive.status(failed_id)

      assert failed_message == "this check did not pass before the change"

      assert {:ok, %{starting_check: %{result: "failed"}}} = Drive.verdict(failed_id)

      rows =
        case Drive.list_runs(limit: 500) do
          {:ok, %{runs: rows}} -> rows
        end

      assert %{starting_check: %{result: "failed"}} = Enum.find(rows, &(&1.run_id == failed_id))

      passed_task = String.replace(@task, "test -f lib/greeting.txt", "test -f lib/keep.txt")

      assert {:error, [message]} =
               Drive.submit(passed_task, workspace: workspace.id, agent: key)

      assert message ==
               "this check already passed before the change, so it cannot show that the change works"

      overridden_task =
        String.replace(
          passed_task,
          "title: Add a greeting",
          "title: Add a greeting\ncheck_already_passes: refactoring: tidy the greeting helper"
        )

      assert {:ok, %{run_id: passed_id}} =
               Drive.submit(overridden_task, workspace: workspace.id, agent: key)

      assert {:ok,
              %{
                starting_check: %{
                  result: "passed",
                  message:
                    "this check already passed before the change, so it cannot show that the change works",
                  override: %{kind: "refactoring", reason: "tidy the greeting helper"}
                }
              }} = Drive.status(passed_id)

      assert {:ok,
              %{
                starting_check: %{
                  message:
                    "this check already passed before the change, so it cannot show that the change works",
                  override: %{kind: "refactoring", reason: "tidy the greeting helper"}
                }
              }} = Drive.verdict(passed_id)

      {_stdout, stderr} =
        capture_both(fn -> Mix.Tasks.Harness.Acceptance.run(["text", passed_id]) end)

      assert stderr =~ "# override declared: refactoring: tidy the greeting helper"

      failed_override =
        String.replace(
          @task,
          "title: Add a greeting",
          "title: Add a greeting\ncheck_already_passes: documentation: explain the failing check"
        )

      assert {:ok, %{run_id: failed_override_id}} =
               Drive.submit(failed_override, workspace: workspace.id, agent: key)

      {_stdout, failed_stderr} =
        capture_both(fn -> Mix.Tasks.Harness.Acceptance.run(["text", failed_override_id]) end)

      assert failed_stderr =~ "# starting check: this check did not pass before the change"
      assert failed_stderr =~ "# override declared: documentation: explain the failing check"
      refute failed_stderr =~ "# check already passed:"

      missing_task = String.replace(@task, "test -f lib/greeting.txt", "no_such_command_xyz")

      assert {:ok, %{run_id: unknown_id}} =
               Drive.submit(missing_task, workspace: workspace.id, agent: key)

      assert {:ok, %{starting_check: %{result: "not_known"}}} = Drive.status(unknown_id)
      assert StartingCheck.view(%{variables: %{}}) |> Map.get(:result) == "not_known"
    end

    test "a regressed gate is declared, not run before the change, and still runs at acceptance",
         %{workspace: workspace, key: key} do
      gate_task =
        @task
        |> String.replace("test -f lib/greeting.txt", "test -f lib/keep.txt")
        |> String.replace(
          "title: Add a greeting",
          "title: Add a greeting\ncheck_already_passes: regression: the repository gate is the done check; a person accepts the diff"
        )

      assert {:ok, %{run_id: regression_id}} =
               Drive.submit(gate_task, workspace: workspace.id, agent: key)

      assert {:ok,
              %{
                starting_check: %{
                  result: "not_run",
                  message:
                    "this check was not run before the change; the task declares that it already passes",
                  override: %{
                    kind: "regression",
                    reason: "the repository gate is the done check; a person accepts the diff"
                  }
                }
              }} = Drive.status(regression_id)

      assert {:ok,
              %{
                starting_check: %{
                  result: "not_run",
                  override: %{kind: "regression"}
                }
              }} = Drive.verdict(regression_id)

      {_stdout, stderr} =
        capture_both(fn -> Mix.Tasks.Harness.Acceptance.run(["text", regression_id]) end)

      assert stderr =~ "# starting check: this check was not run before the change"
      assert stderr =~ "# override declared: regression: the repository gate is the done check"
    end

    test "a run the checks cannot decide waits for review; accept is bound to the diff the person read",
         %{repo: repo, key: key, workspace: workspace} do
      # No check records: the test criterion is unknown, and unknown never passes.
      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs -> [] end
      )

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      File.write!(Path.join(repo, "lib/greeting.txt"), "hello\n")
      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)

      assert {:ok, %{status: :waiting, blocked_on: "review"}} = Drive.status(run_id)

      # The criterion the checks could not decide says why.
      assert {:ok, %{verdict: verdict, criteria: criteria}} = Drive.verdict(run_id)
      assert verdict in ["insufficient", "review"]
      assert %{reasons: [_ | _]} = Enum.find(criteria, &(&1.verdict != "met"))

      assert {:ok, %{digest: digest}} = Drive.diff(run_id)

      # No digest, a stale digest: refused, the run still waits.
      assert {:error, {:actor_required, _}} = Drive.decide(run_id, :accept)

      assert {:error, :digest_required} =
               Drive.decide(run_id, :accept, actor: @owner)

      assert {:error, {:diff_changed, ^digest}} =
               Drive.decide(run_id, :accept, digest: "0", actor: @owner)

      assert {:ok, %{blocked_on: "review"}} = Drive.status(run_id)

      # The worktree moves after the person read the diff: the digest they hold no longer binds.
      File.write!(Path.join(repo, "lib/greeting.txt"), "hello, world\n")

      assert {:error, {:diff_changed, new}} =
               Drive.decide(run_id, :accept, digest: digest, actor: @owner)

      assert new != digest

      assert {:ok, %{status: :completed, decision: :accept}} =
               Drive.decide(run_id, :accept, digest: new, actor: @owner)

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
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)

      assert {:error, :reason_required} = Drive.decide(run_id, :reject)
      assert {:ok, %{status: :failed}} = Drive.decide(run_id, :reject, reason: "not what I asked")

      assert {:error, {:not_decidable, "cannot go from failed to failed"}} =
               Drive.decide(run_id, :reject, reason: "again")

      assert {:ok, %{run_id: second}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      assert {:ok, %{status: :cancelled}} = Drive.cancel(second)

      assert {:error, {:not_cancellable, "cannot go from cancelled to cancelled"}} =
               Drive.cancel(second)
    end

    test "a run that keeps meeting the same failure parks for a person; resume with a note lets it on",
         %{workspace: workspace} do
      previous = Application.fetch_env(:harness, :supervision)
      Application.put_env(:harness, :supervision, :stop)
      key = "drive-park-#{System.unique_integer([:positive])}"
      version = publish!(key, [%{"target" => "Harness.ToolCall.kit_apply_edit"}])

      on_exit(fn ->
        case previous do
          {:ok, value} -> Application.put_env(:harness, :supervision, value)
          :error -> Application.delete_env(:harness, :supervision)
        end

        Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
          Ecto.UUID.dump!(version.id)
        ])
      end)

      edit = fn i ->
        {:tools,
         [
           {"c#{i}", "apply_edit",
            %{
              "input" => %{
                "path" => "lib/missing#{i}.txt",
                "digest" => "sha256:" <> String.duplicate("0", 64),
                "old_text" => "a#{i}",
                "new_text" => "b#{i}"
              }
            }}
         ]}
      end

      ScriptedModel.script!(for(i <- 1..8, do: edit.(i)) ++ ["SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, workspace: workspace.id, agent: key)

      parked = step_until(run_id, &(&1.blocked_on == "stuck"), 60)
      assert %{status: :waiting, blocked_on: "stuck", parks: 1, blocked_reason: reason} = parked
      assert reason =~ "dead_end: the same failing result came back 6 times"

      # Nothing wakes a parked run: its deadline is a person's pending decision, and it claims no step.
      assert Harness.Execution.DeadlineReaper.reap(DateTime.add(DateTime.utc_now(), 7200)) == []
      assert {:ok, %{status: :waiting}} = Drive.status(run_id)

      assert {:error, :note_required} = Drive.resume(run_id, note: " ")

      assert {:ok, %{status: :queued}} =
               Drive.resume(run_id, note: "The path was wrong: lib/missing does not exist.")

      # The note starts the count again: the run takes its next step instead of parking at once.
      assert %{status: status, blocked_on: blocked} = step_until(run_id, &(&1.tool_calls > 6), 60)
      assert status != :waiting or blocked != "stuck"
      assert {:error, {:not_resumable, _}} = Drive.resume(run_id, note: "again")
    end

    test "a typed stop tool call parks the run for a person, never as a pass or a failure",
         %{workspace: workspace} do
      key = "drive-stop-#{System.unique_integer([:positive])}"
      version = publish!(key, [%{"target" => "Harness.ToolCall.stop"}])

      on_exit(fn ->
        Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
          Ecto.UUID.dump!(version.id)
        ])
      end)

      ScriptedModel.script!([
        {:tools,
         [
           {"c1", "stop",
            %{
              "kind" => "environment_broken",
              "detail" => "the dependency service is not reachable from the workspace"
            }}
         ]},
        "SYNTHETIC: done."
      ])

      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, workspace: workspace.id, agent: key)

      parked = step_until(run_id, &(&1.blocked_on == "stuck"), 60)

      assert %{
               status: :waiting,
               blocked_on: "stuck",
               parks: 1,
               blocked_reason: detail,
               park_kind: :environment_broken,
               park_evidence: ["tool_call:c1"]
             } = parked

      assert detail == "the dependency service is not reachable from the workspace"

      # Neither a pass nor a failed attempt: the run waits, with no verdict, and no reaper touches it.
      assert {:ok, %{status: :waiting}} = Drive.status(run_id)
      assert {:ok, %{verdict: nil}} = Drive.verdict(run_id)
      assert Harness.Execution.DeadlineReaper.reap(DateTime.add(DateTime.utc_now(), 7200)) == []

      # A person reads the reason and lets the run go on with a note; the old stop is not read again.
      assert {:error, :note_required} = Drive.resume(run_id, note: " ")
      assert {:ok, %{status: :queued}} = Drive.resume(run_id, note: "The service is back.")

      status =
        step_until(
          run_id,
          &(&1.status in [:completed, :waiting, :failed] and &1.blocked_on != "stuck"),
          30
        )

      assert status.park_kind == nil
      refute status.blocked_on == "stuck"
    end

    test "structured capability request is shown, listed, sanitized in the CLI, and resume changes nothing",
         %{workspace: workspace} do
      key = "drive-park-req-#{System.unique_integer([:positive])}"
      version = publish!(key, [%{"target" => "Harness.ToolCall.stop"}])
      name = "acme-migrate-#{System.unique_integer([:positive])}"
      why = "the task needs a command this run was not given" <> <<27, 7>> <> "\u202E"
      needed = [%{"what" => "command", "name" => name, "why" => why}]

      ScriptedModel.script!([
        {:tools,
         [
           {"c1", "stop",
            %{
              "kind" => "capability_missing",
              "detail" => "needs a migration command\nline two",
              "needed" => needed
            }}
         ]},
        "SYNTHETIC: done."
      ])

      assert {:ok, %{run_id: run_id, mission_id: mission_id}} =
               Drive.submit(@task, workspace: workspace.id, agent: key)

      on_exit(fn ->
        Ecto.Adapters.SQL.query(Repo, "DELETE FROM park_requests WHERE run_id = $1", [
          Ecto.UUID.dump!(run_id)
        ])

        Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
          Ecto.UUID.dump!(version.id)
        ])
      end)

      snapshot = fn ->
        run = Ash.get!(Run, run_id, actor: @owner)
        mission = Ash.get!(Harness.Execution.Mission, mission_id, actor: @owner)
        ws = Ash.get!(Workspace, workspace.id, actor: @owner)

        Jason.encode!(%{
          toolset: version.toolset,
          write_scope: mission.write_scope,
          child_view: Harness.Execution.ClosedChildView.view(run),
          variables: run.variables,
          workspace: %{path: ws.path, base: ws.base, branch: ws.branch}
        })
      end

      before_stop = snapshot.()

      parked = step_until(run_id, &(&1.blocked_on == "stuck"), 60)
      assert parked.park_kind == :capability_missing
      assert parked.needed == [%{what: "command", name: name, why: why}]

      assert {:ok, %{requests: groups}} = Drive.open_requests()
      group = Enum.find(groups, &(&1.what == "command" and &1.name == name))
      assert group != nil
      assert run_id in group.run_ids
      assert group.count >= 1

      assert {0, status_json} = Harness.Drive.CLI.run(["status", run_id])
      status = Jason.decode!(status_json)

      assert status["needed"] == [
               %{
                 "what" => "command",
                 "name" => name,
                 "why" => "the task needs a command this run was not given"
               }
             ]

      assert status["blocked_reason"] == "needs a migration command\nline two"
      refute status_json =~ "\\u0007"
      refute status_json =~ "202E"

      assert {0, requests_json} = Harness.Drive.CLI.run(["requests"])
      assert %{"requests" => listed} = Jason.decode!(requests_json)

      assert Enum.any?(
               listed,
               &(&1["what"] == "command" and &1["name"] == name and run_id in &1["run_ids"])
             )

      assert {:error, {:approval_required, "capability_missing"}} = Drive.resume(run_id)

      assert {:ok, %{status: :queued}} =
               Drive.resume(run_id,
                 note: "Person reviewed the request; run under the old approval."
               )

      assert snapshot.() == before_stop

      assert {:ok, %{requests: after_groups}} = Drive.open_requests()
      refute Enum.any?(after_groups, &(&1.what == "command" and &1.name == name))
    end

    test "empty and JSON-string needed values are parked through a submitted run",
         %{workspace: workspace} do
      key = "drive-park-forms-#{System.unique_integer([:positive])}"
      version = publish!(key, [%{"target" => "Harness.ToolCall.stop"}])
      on_exit(fn -> :ok end)

      assert {:ok, %{run_id: r1}} = Drive.submit(@task, workspace: workspace.id, agent: key)

      ScriptedModel.script_for!(r1, [
        {:tools,
         [
           {"c1", "stop",
            %{
              "kind" => "environment_broken",
              "detail" => "db down",
              "needed" => []
            }}
         ]}
      ])

      parked1 = step_until(r1, &(&1.blocked_on == "stuck"), 60)
      assert parked1.park_kind == :environment_broken
      assert parked1.needed == []

      assert {:ok, %{run_id: r2}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      name = "json-need-#{System.unique_integer([:positive])}"

      needed_string =
        Jason.encode!([%{"what" => "command", "name" => name, "why" => "needs a command"}])

      ScriptedModel.script_for!(r2, [
        {:tools,
         [
           {"c1", "stop",
            %{
              "kind" => "capability_missing",
              "detail" => "needs a command",
              "needed" => needed_string
            }}
         ]}
      ])

      parked2 = step_until(r2, &(&1.blocked_on == "stuck"), 60)
      assert parked2.park_kind == :capability_missing
      assert parked2.needed == [%{what: "command", name: name, why: "needs a command"}]

      for id <- [r1, r2] do
        Ecto.Adapters.SQL.query(Repo, "DELETE FROM park_requests WHERE run_id = $1", [
          Ecto.UUID.dump!(id)
        ])
      end

      Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
        Ecto.UUID.dump!(version.id)
      ])
    end

    test "open requests group two runs by (what, name) and drop a resumed one",
         %{workspace: workspace} do
      key = "drive-park-two-#{System.unique_integer([:positive])}"
      version = publish!(key, [%{"target" => "Harness.ToolCall.stop"}])
      name = "two-runs-#{System.unique_integer([:positive])}"

      needed = [
        %{"what" => "data", "name" => name, "why" => "the task needs the same external data"}
      ]

      stop = fn run_id ->
        ScriptedModel.script_for!(run_id, [
          {:tools,
           [
             {"c1", "stop",
              %{
                "kind" => "capability_missing",
                "detail" => "needs data",
                "needed" => needed
              }}
           ]}
        ])
      end

      assert {:ok, %{run_id: r1}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      stop.(r1)
      step_until(r1, &(&1.blocked_on == "stuck"), 60)

      assert {:ok, %{run_id: r2}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      stop.(r2)
      step_until(r2, &(&1.blocked_on == "stuck"), 60)

      on_exit(fn ->
        for id <- [r1, r2] do
          Ecto.Adapters.SQL.query(Repo, "DELETE FROM park_requests WHERE run_id = $1", [
            Ecto.UUID.dump!(id)
          ])
        end

        Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
          Ecto.UUID.dump!(version.id)
        ])
      end)

      assert {:ok, %{requests: groups}} = Drive.open_requests()
      group = Enum.find(groups, &(&1.what == "data" and &1.name == name))
      assert group != nil
      assert Enum.sort(group.run_ids) == Enum.sort([r1, r2])
      assert group.count == 2

      assert {:ok, %{status: :queued}} =
               Drive.resume(r1, note: "Person resumed r1 under the old approval.")

      assert {:ok, %{requests: after_groups}} = Drive.open_requests()
      after_group = Enum.find(after_groups, &(&1.what == "data" and &1.name == name))
      assert after_group != nil
      assert after_group.run_ids == [r2]
      assert after_group.count == 1
    end

    test "a provider-shaped typed stop parks at the next step with no repair turn or extra model call",
         %{workspace: workspace} do
      key = "drive-stop-wrapped-#{System.unique_integer([:positive])}"
      version = publish!(key, [%{"target" => "Harness.ToolCall.stop"}])
      detail = "the task needs config/required.txt, which is outside lib/**"

      on_exit(fn ->
        Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
          Ecto.UUID.dump!(version.id)
        ])
      end)

      ScriptedModel.script!([
        {:tools,
         [
           {"c1", "stop",
            %{
              "input" => %{"kind" => "scope_must_change", "detail" => detail}
            }}
         ]}
      ])

      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
      execute_ready(run_id)
      assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)

      run = Ash.get!(Run, run_id, actor: @owner)

      assert run.status == :waiting
      assert run.blocked_on == :needs_person
      assert run.park_kind == :scope_must_change
      assert run.blocked_reason == detail
      assert run.repair_count == 0
      assert run.verdict == nil
      assert length(ScriptedModel.calls(run_id)) == 1

      assert {:ok,
              %{
                status: :waiting,
                blocked_on: "stuck",
                repairs: 0,
                park_kind: :scope_must_change,
                blocked_reason: ^detail
              }} = Drive.status(run_id)

      assert {:error, {:approval_required, "scope_must_change"}} = Drive.resume(run_id)

      assert {:ok, %{status: :queued}} =
               Drive.resume(run_id, note: "I approve widening the scope for this run.")
    end

    test "a person closes a parked run with a reason; the refused outcome is distinct from a cancel",
         %{workspace: workspace} do
      key = "drive-close-#{System.unique_integer([:positive])}"
      version = publish!(key, [%{"target" => "Harness.ToolCall.stop"}])

      on_exit(fn ->
        Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
          Ecto.UUID.dump!(version.id)
        ])
      end)

      ScriptedModel.script!([
        {:tools,
         [
           {"c1", "stop", %{"kind" => "environment_broken", "detail" => "the service is missing"}}
         ]}
      ])

      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      assert %{blocked_on: "stuck"} = step_until(run_id, &(&1.blocked_on == "stuck"), 60)

      assert {:error, :reason_required} = Drive.close(run_id, reason: " ")

      actor = Harness.Execution.Identity.owner_actor()

      # A record that fails must leave the run parked and close retryable.
      assert {:error, _reason} = Drive.close(run_id, reason: "bad\0reason", actor: actor)
      assert {:ok, %{status: :waiting, closed: false}} = Drive.status(run_id)

      assert {:error, :actor_required} =
               Drive.close(run_id, reason: "no actor id", actor: %{type: "person"})

      assert {:ok, %{status: :waiting, closed: false}} = Drive.status(run_id)

      assert {:ok,
              %{
                run_id: ^run_id,
                status: :cancelled,
                outcome: "refused",
                reason: "not the right task",
                actor: "owner"
              }} = Drive.close(run_id, reason: "not the right task", actor: actor)

      assert {:ok,
              %{
                status: :cancelled,
                blocked_on: "none",
                closed: true,
                outcome: "refused",
                closed_reason: "not the right task",
                closed_by: "owner"
              }} = Drive.status(run_id)

      assert {:error, :already_closed} = Drive.close(run_id, reason: "again")
    end

    test "closed child view is recorded on the run and reported; an unavailable host or a database task is refused",
         %{workspace: workspace} do
      saved =
        {Application.get_env(:harness, :closed_child_view),
         Application.get_env(:harness, :closed_child_view_probe)}

      Application.put_env(:harness, :closed_child_view, true)

      Application.put_env(:harness, :closed_child_view_probe, %{
        available: true,
        mechanism: "bwrap --unshare-net (allow-list)",
        reason: nil
      })

      on_exit(fn ->
        {view, probe} = saved
        Application.put_env(:harness, :closed_child_view, view)
        Application.put_env(:harness, :closed_child_view_probe, probe)
      end)

      key = "drive-closed-#{System.unique_integer([:positive])}"
      version = publish!(key, [])

      on_exit(fn ->
        Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
          Ecto.UUID.dump!(version.id)
        ])
      end)

      ScriptedModel.script!(["SYNTHETIC: done."])
      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      run = Ash.get!(Run, run_id, actor: @owner)
      assert run.variables["_harness_child_view"] == "closed"

      assert {:ok,
              %{
                child_view: "closed",
                child_isolation: %{view: "closed"}
              }} = Drive.status(run_id)

      db_task = String.replace(@task, "title:", "env:\n  - PGHOST\ntitle:")
      assert {:error, [message]} = Drive.submit(db_task, workspace: workspace.id, agent: key)
      assert message =~ "closed child view provides no database"

      Application.put_env(:harness, :closed_child_view, "required")

      for value <- ["open", "Open", "none", nil, true] do
        assert {:error, [message]} =
                 Drive.submit(@task,
                   workspace: workspace.id,
                   agent: key,
                   variables: %{"_harness_child_view" => value}
                 )

        assert message =~ "closed child view is required"
      end

      ScriptedModel.script!(["SYNTHETIC: done."])

      assert {:ok, %{run_id: required_id}} =
               Drive.submit(@task, workspace: workspace.id, agent: key)

      assert Ash.get!(Run, required_id, actor: @owner).variables["_harness_child_view"] ==
               "closed"

      {:ok, parsed_task} = Task.parse(@task)
      item = Task.to_item(parsed_task, key)
      assert {:ok, mission} = Harness.Mission.Missions.define_and_approve_item(item, agent: key)

      assert {:ok, mission_run} =
               Harness.Mission.Missions.start(mission, %{
                 input: "SYNTHETIC: mission",
                 variables: %{"_harness_child_view" => "Open"}
               })

      assert Ash.get!(Run, mission_run.id, actor: @owner).variables["_harness_child_view"] ==
               "closed"

      Application.put_env(:harness, :closed_child_view, true)

      Application.put_env(:harness, :closed_child_view_probe, %{
        available: false,
        mechanism: nil,
        reason: "synthetic refusal"
      })

      assert {:error, [message]} = Drive.submit(@task, workspace: workspace.id, agent: key)
      assert message =~ "closed child view is not available"
    end

    test "a completed run is carried on with a note, in a new run; once, and only with a note",
         %{repo: repo, key: key, workspace: workspace} do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done.", "SYNTHETIC: again."])

      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, workspace: workspace.id, agent: key)
      File.write!(Path.join(repo, "lib/greeting.txt"), "hello\n")
      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)

      assert {:error, :note_required} = Drive.continue(run_id, note: "")

      assert {:ok, %{run_id: second, continued_from: ^run_id, status: :queued}} =
               Drive.continue(run_id, note: "The greeting should end with an exclamation mark.")

      assert second != run_id
      assert {:ok, %{status: :completed}} = Drive.status(run_id)
      assert {:error, {:not_continuable, _}} = Drive.continue(run_id, note: "a second time")
      assert {:error, {:not_resumable, _}} = Drive.resume(run_id, note: "not parked")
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

      # Landing to main is the owner's choice: the suites that land to main run
      # with the flag on, and its refusal has its own test. Landing to main is
      # signature-verified: the host's signing boundary is configured against
      # the suite's generated keypair (tests commit no keys), and accepted_run!
      # signs the way the owner signs on their machine.
      Application.put_env(:harness, :landing_to_main, true)

      signing_dir = Harness.TestTmp.dir("landing-signing")
      File.mkdir_p!(signing_dir)

      System.cmd(
        "ssh-keygen",
        [
          "-q",
          "-t",
          "ed25519",
          "-N",
          "",
          "-C",
          "landing-owner",
          "-f",
          Path.join(signing_dir, "owner_ed25519")
        ],
        stderr_to_stdout: true
      )

      File.write!(
        Path.join(signing_dir, "allowed_signers"),
        "landing-owner ssh-ed25519 " <>
          (Path.join(signing_dir, "owner_ed25519.pub")
           |> File.read!()
           |> String.split()
           |> Enum.at(1)) <> "\n"
      )

      File.chmod!(Path.join(signing_dir, "allowed_signers"), 0o400)
      File.chmod!(signing_dir, 0o500)

      Application.put_env(:harness, :acceptance_signing, %{
        allowed_signers: Path.join(signing_dir, "allowed_signers"),
        principal: "landing-owner",
        namespace: "harness-landing"
      })

      System.put_env("HARNESS_SIGNING_DIR", signing_dir)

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

    test "a Mix checkout with no declared setup fetches its dependencies first, and refuses when that dirties the worktree",
         %{repo: repo, key: key} do
      File.write!(Path.join(repo, "mix.exs"), @mix_exs)
      System.cmd("git", ["-C", repo, "add", "."], stderr_to_stdout: true)

      System.cmd(
        "git",
        [
          "-C",
          repo,
          "-c",
          "user.email=t@example.com",
          "-c",
          "user.name=t",
          "commit",
          "-q",
          "-m",
          "mix"
        ],
        stderr_to_stdout: true
      )

      assert {:error, errors} = Drive.submit(@task, repo: repo, agent: key)
      message = Enum.map_join(List.wrap(errors), " ", &to_string/1)
      assert message =~ "the default deps setup changed files git does not ignore"
      assert message =~ "mixfile_loaded"
    end

    test "a Mix checkout whose default deps setup is ignored proceeds to a queued run",
         %{repo: repo, key: key} do
      File.write!(Path.join(repo, "mix.exs"), @mix_exs)
      File.write!(Path.join(repo, ".gitignore"), "mixfile_loaded\n")
      System.cmd("git", ["-C", repo, "add", "."], stderr_to_stdout: true)

      System.cmd(
        "git",
        [
          "-C",
          repo,
          "-c",
          "user.email=t@example.com",
          "-c",
          "user.name=t",
          "commit",
          "-q",
          "-m",
          "mix"
        ],
        stderr_to_stdout: true
      )

      assert {:ok, %{run_id: _run_id}} = Drive.submit(@task, repo: repo, agent: key)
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
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{blocked_on: "review"}} = Drive.status(run_id)

      assert {:ok, %{digest: digest, files: [%{"path" => "lib/greeting.txt"}]}} =
               Drive.diff(run_id)

      assert {:ok, %{status: :completed, branch: ^branch, commit: commit}} =
               Drive.decide(run_id, :accept, digest: digest, actor: @owner)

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
               Drive.decide(run_id, :accept, digest: digest, actor: @owner)

      assert is_binary(commit)
      assert git!(repo, ["rev-list", "--count", workspace.base <> ".." <> branch]) == "1"

      # An acceptance is recorded once: the second call is refused, same digest
      # included. A caller that may ask twice reads the record instead.
      assert {:error, {:acceptance_not_recorded, reason}} =
               Drive.decide(run_id, :accept, digest: digest, actor: @owner)

      assert reason =~ "recorded once"
    end

    test "an automation actor cannot record an acceptance", %{repo: repo, key: key} do
      Application.delete_env(:harness, Harness.Mission.DoneCondition)
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id, workspace_id: wid}} =
               Drive.submit(@task, repo: repo, agent: key)

      workspace = Ash.get!(Workspace, wid, actor: @owner)
      File.write!(Path.join(workspace.path, "lib/greeting.txt"), "hello\n")

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{digest: digest}} = Drive.diff(run_id)

      # What a bench driver or an agent session holds is refused: a person
      # records an acceptance, and an automation identity is not one.
      # Refused BEFORE anything is written: the waiting run's decision stays
      # unwritten and no acceptance is recorded.
      assert {:error, {:actor_refused, reason}} =
               Drive.decide(run_id, :accept,
                 digest: digest,
                 actor: Harness.Execution.Identity.automation_actor("bench-driver")
               )

      assert reason =~ "automation identity cannot accept"

      run = Ash.get!(Harness.Execution.Run, run_id, actor: @owner)
      assert is_nil(run.accepted_at)
      refute match?(%{verdict: %{"decision" => _}}, run)

      run = Ash.get!(Harness.Execution.Run, run_id, actor: @owner)
      assert is_nil(run.accepted_at)
    end

    test "release deletes the branch of a task nobody accepted, and only a finished task is released",
         %{repo: repo, key: key} do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id, branch: branch, workspace_id: wid}} =
               Drive.submit(@task, repo: repo, agent: key)

      path = Ash.get!(Workspace, wid, actor: @owner).path
      assert {:error, {:not_ended, :queued}} = Drive.release(run_id)

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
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

  describe "landing a change" do
    setup do
      {:ok, _} = Application.ensure_all_started(:harness)

      # The suite must never depend on the machine's git identity: the harness
      # commits (accept commit, landing rebase) carry their own committer, and
      # these make sure nothing else quietly does.
      prior_global = System.get_env("GIT_CONFIG_GLOBAL")
      prior_system = System.get_env("GIT_CONFIG_SYSTEM")
      System.put_env("GIT_CONFIG_GLOBAL", "/dev/null")
      System.put_env("GIT_CONFIG_SYSTEM", "/dev/null")

      # Landing to main is the owner's choice: the suites that land to main run
      # with the flag on, and its refusal has its own test. Landing to main is
      # signature-verified: the host's signing boundary is configured against
      # the suite's generated keypair (tests commit no keys), and accepted_run!
      # signs the way the owner signs on their machine.
      Application.put_env(:harness, :landing_to_main, true)

      signing_dir = Harness.TestTmp.dir("landing-signing")
      File.mkdir_p!(signing_dir)

      System.cmd(
        "ssh-keygen",
        [
          "-q",
          "-t",
          "ed25519",
          "-N",
          "",
          "-C",
          "landing-owner",
          "-f",
          Path.join(signing_dir, "owner_ed25519")
        ],
        stderr_to_stdout: true
      )

      File.write!(
        Path.join(signing_dir, "allowed_signers"),
        "landing-owner ssh-ed25519 " <>
          (Path.join(signing_dir, "owner_ed25519.pub")
           |> File.read!()
           |> String.split()
           |> Enum.at(1)) <> "\n"
      )

      File.chmod!(Path.join(signing_dir, "allowed_signers"), 0o400)
      File.chmod!(signing_dir, 0o500)

      Application.put_env(:harness, :acceptance_signing, %{
        allowed_signers: Path.join(signing_dir, "allowed_signers"),
        principal: "landing-owner",
        namespace: "harness-landing"
      })

      System.put_env("HARNESS_SIGNING_DIR", signing_dir)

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

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs -> [] end
      )

      repo = git_repo!()
      worktrees = Harness.TestTmp.dir("drive-landing-worktrees")
      System.put_env("HARNESS_DRIVE_WORKTREES", worktrees)
      key = "drive-land-#{System.unique_integer([:positive])}"
      version = publish!(key)

      on_exit(fn ->
        System.delete_env("HARNESS_DRIVE_WORKTREES")
        Application.put_env(:harness, Harness.AgentRuntime, runtime)

        if done,
          do: Application.put_env(:harness, Harness.Mission.DoneCondition, done),
          else: Application.delete_env(:harness, Harness.Mission.DoneCondition)

        if prior_global,
          do: System.put_env("GIT_CONFIG_GLOBAL", prior_global),
          else: System.delete_env("GIT_CONFIG_GLOBAL")

        if prior_system,
          do: System.put_env("GIT_CONFIG_SYSTEM", prior_system),
          else: System.delete_env("GIT_CONFIG_SYSTEM")

        cleanup_repo_task(version.id)
        File.rm_rf!(repo)
        File.rm_rf!(worktrees)
      end)

      %{repo: repo, key: key, worktrees: worktrees}
    end

    # Landing review, point 10: the gate needs the task's own setup in its
    # throwaway worktree (deps/ready is ignored, so no copy could provide it).
    test "a task declaring an exunit check evaluates base tests against candidate code and lands",
         %{repo: repo, key: key, worktrees: wts} do
      mix_files = %{
        "mix.exs" => """
        defmodule Calc.MixProject do
          use Mix.Project
          def project, do: [app: :calc, version: "0.1.0", elixir: "~> 1.18", deps: []]
        end
        """,
        "test/test_helper.exs" => "ExUnit.start()\n",
        "test/calc_test.exs" => """
        defmodule CalcTest do
          use ExUnit.Case
          test "adds" do
            assert Calc.add(1, 2) == 3
          end
        end
        """,
        "lib/calc.ex" => "defmodule Calc do\n  def add(_, _), do: 0\nend\n"
      }

      for {path, content} <- mix_files do
        file = Path.join(repo, path)
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, content)
        git!(repo, ["add", path])

        git!(repo, [
          "-c",
          "user.name=t",
          "-c",
          "user.email=t@example.com",
          "commit",
          "-qm",
          "base " <> path
        ])
      end

      task = """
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

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn wt, specs -> Harness.Mission.Checks.run(wt, specs) end
      )

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: run_id}} = Drive.submit(task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib"))

      File.write!(
        Path.join(wt, "lib/calc.ex"),
        "defmodule Calc do\n  def add(a, b), do: a + b\nend\n"
      )

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{digest: digest}} = Drive.diff(run_id)
      sig = suite_sign!(run_id, digest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(run_id, :accept, digest: digest, signature: sig, actor: @owner)

      run = Ash.get!(Run, run_id, actor: @owner)
      assert run.verdict["verdict"] == "met"
      row = Harness.Mission.Evidence.latest(run_id)
      check = Enum.find(row.checks || [], &(&1["id"] == "task-exunit"))
      assert check
      assert check["kind"] == "test"
      assert check["results"]["format"] == 1

      assert Enum.any?(
               check["results"]["checks"],
               &(&1["name"] == "adds" and &1["status"] == "passed")
             )

      assert {:ok, %{branch: "main"}} = Drive.land(run_id, task: task)
      assert git!(repo, ["show", "main:lib/calc.ex"]) =~ "def add"
      assert [%{gate: "ran", base_gate: "red"}] = Harness.Drive.Landing.for_run(run_id)
    end

    test "an exunit landing refuses when main now has the named test skipped", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      commit_files!(repo, exunit_mix_files(exunit_single_test()), "base")
      task = exunit_task()
      run_id = exunit_accept!(repo, wts, key, task, %{"lib/calc.ex" => exunit_calc(:ok)})

      commit_files!(repo, %{"test/calc_test.exs" => exunit_skipped_test()}, "skip adds")

      assert {:error, reason} = Drive.land(run_id, task: task)
      assert reason =~ "could not decide"
      assert reason =~ "skipped"
      refute git!(repo, ["ls-tree", "-r", "--name-only", "main"]) =~ "lib/calc.ex"
      assert Harness.Drive.Landing.for_run(run_id) == []
    end

    test "an exunit landing refuses when main renamed the named test away", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      commit_files!(repo, exunit_mix_files(exunit_single_test()), "base")
      task = exunit_task()
      run_id = exunit_accept!(repo, wts, key, task, %{"lib/calc.ex" => exunit_calc(:ok)})

      commit_files!(repo, %{"test/calc_test.exs" => exunit_renamed_test()}, "rename adds")

      assert {:error, reason} = Drive.land(run_id, task: task)
      assert reason =~ "could not decide"
      assert reason =~ "no recorded result matches"
      assert reason =~ "test/calc_test.exs::adds"
      refute git!(repo, ["ls-tree", "-r", "--name-only", "main"]) =~ "lib/calc.ex"
      assert Harness.Drive.Landing.for_run(run_id) == []
    end

    test "an exunit base gate is green when the named test passes and another test fails", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      commit_files!(
        repo,
        exunit_mix_files(exunit_two_tests(), %{"lib/calc.ex" => exunit_calc(:bad)}),
        "base"
      )

      task =
        String.replace(
          exunit_task(),
          "scope:\n",
          "check_already_passes: refactoring: exercise the landing gate on a named test that already passes\nscope:\n"
        )

      run_id = exunit_accept!(repo, wts, key, task, %{"lib/calc.ex" => exunit_calc(:ok)})

      assert {:ok, %{branch: "main"}} = Drive.land(run_id, task: task)
      assert [%{gate: "ran", base_gate: "green"}] = Harness.Drive.Landing.for_run(run_id)
      assert git!(repo, ["show", "main:lib/calc.ex"]) =~ ":ok"
    end

    test "an exunit landing passes the gate when the named test passes and another test fails",
         %{repo: repo, key: key, worktrees: wts} do
      commit_files!(
        repo,
        exunit_mix_files(exunit_two_tests(), %{"lib/calc.ex" => exunit_calc(:ok)}),
        "base"
      )

      task =
        String.replace(
          exunit_task(),
          "scope:\n",
          "check_already_passes: refactoring: exercise the landing gate on a named test that already passes\nscope:\n"
        )

      run_id = exunit_accept!(repo, wts, key, task, %{"lib/calc.ex" => exunit_calc(:bad)})

      assert {:ok, %{branch: "main"}} = Drive.land(run_id, task: task)
      assert [%{gate: "ran", base_gate: "green"}] = Harness.Drive.Landing.for_run(run_id)
      assert git!(repo, ["show", "main:lib/calc.ex"]) =~ ":bad"
    end

    test "an unreadable base test tree refuses an exunit landing with the observation's reason",
         %{repo: repo, key: key, worktrees: wts} do
      commit_files!(repo, exunit_mix_files(exunit_single_test()), "base")
      task = exunit_task()
      run_id = exunit_accept!(repo, wts, key, task, %{"lib/calc.ex" => exunit_calc(:ok)})

      git!(repo, ["rm", "-q", "test/test_helper.exs"])

      git!(repo, [
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@example.com",
        "commit",
        "-qm",
        "drop helper"
      ])

      assert {:error, reason} = Drive.land(run_id, task: task)
      assert reason =~ "could not decide"
      assert reason =~ "no recorded result matches"
      refute git!(repo, ["ls-tree", "-r", "--name-only", "main"]) =~ "lib/calc.ex"
      assert Harness.Drive.Landing.for_run(run_id) == []
    end

    test "the gate runs the task's setup in its throwaway worktree", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      File.write!(Path.join(repo, ".gitignore"), "deps/\n_build/\n")
      git!(repo, ["add", "-A"])
      git!(repo, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "gitignore deps"])

      task =
        String.replace(
          @task,
          "---\n",
          "---\nsetup:\n  command: mkdir -p deps && echo ready > deps/ready\n  timeout: 60\n",
          global: false
        )

      task =
        String.replace(
          task,
          "test: test -f lib/greeting.txt",
          "test: test -f lib/greeting.txt && test -f deps/ready"
        )

      id = accepted_run!(repo, wts, key, task)

      assert {:ok, %{branch: "main"}} = Drive.land(id, task: task)
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
    end

    # Landing review, point 10: a setup failure is a refusal, not a red gate.
    test "a setup failure in the gate worktree refuses the landing", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      # The setup succeeds at submit (the change does not exist yet) and fails
      # on the candidate tree at land: a refusal, not a red gate.
      task =
        String.replace(
          @task,
          "---\n",
          "---\nsetup:\n  command: test ! -f lib/greeting.txt\n  timeout: 30\n",
          global: false
        )

      id = accepted_run!(repo, wts, key, task)
      before = git!(repo, ["rev-parse", "main"])

      assert {:error, reason} = Drive.land(id, task: task)
      assert reason =~ "setup failed"
      assert git!(repo, ["rev-parse", "main"]) == before
    end

    # Landing review, point 11: a cache-shaped path the run adds is kept out
    # of the candidate tree and the accept commit — it never reaches the
    # reviewed diff, the list or main (the old rule hid it from the list while
    # still landing it).
    test "a cache-shaped path the run adds never reaches the reviewed diff", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib"))
      File.write!(Path.join(wt, "lib/greeting.txt"), "hello\n")
      File.mkdir_p!(Path.join(wt, "secret/__pycache__"))
      File.write!(Path.join(wt, "secret/__pycache__/run.sh"), "x\n")
      assert {:ok, :queued} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, id, actor: @owner)

      assert {:ok, %{files: files, outside_scope: outside}} = Drive.diff(id)
      refute Enum.any?(files, &(&1["path"] == "secret/__pycache__/run.sh"))
      assert Enum.map(files, & &1["path"]) == ["lib/greeting.txt"]
      assert outside == []

      # The accept commit does not carry it either.
      assert {:ok, %{digest: digest}} = Drive.diff(id)

      assert {:ok, %{status: :completed}} =
               Drive.decide(id, :accept, digest: digest, actor: @owner)

      branch = git!(wt, ["rev-parse", "--abbrev-ref", "HEAD"])
      files_in_head = git!(repo, ["ls-tree", "-r", "--name-only", branch])
      refute String.contains?(files_in_head, "secret/")
    end

    # Landing review, point 11 again: the AGENT COMMITS a cache file itself
    # during the run (so it is in HEAD, not just the worktree). It must not
    # reach main, and what is landed is exactly the accepted candidate tree
    # (the accept commit drops new caches against the BASE tree, and the tree
    # guard refuses any disagreement).
    test "a cache file the agent commits itself never lands (in scope)", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      ScriptedModel.script!(List.duplicate("SYNTHETIC: done.", 8))
      assert {:ok, %{run_id: id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib/__pycache__"))
      File.write!(Path.join(wt, "lib/greeting.txt"), "hello\n")
      File.write!(Path.join(wt, "lib/__pycache__/run.sh"), "cache\n")
      git!(wt, ["add", "-A"])
      git!(wt, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "run work"])

      assert {:ok, :queued} = Stepper.step(Run, id, actor: @owner)
      assert :ok = step_until_waiting(id, 6)

      assert {:ok, %{files: files, digest: digest}} = Drive.diff(id)
      assert Enum.map(files, & &1["path"]) == ["lib/greeting.txt"]

      sig = suite_sign!(id, digest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(id, :accept, digest: digest, signature: sig, actor: @owner)

      assert {:ok, %{branch: "main"}} = Drive.land(id, task: @task)

      tree = git!(repo, ["ls-tree", "-r", "--name-only", "main"])
      assert tree =~ "lib/greeting.txt"
      refute String.contains?(tree, "__pycache__")
    end

    # The same cache committed outside the task's scope: the candidate tree
    # hides it (the reviewed diff lists only lib/greeting.txt, outside_scope
    # stays empty), and the run itself does not pass its scope footprint — it
    # never reaches a person as an acceptable change. Either way main is
    # untouched.
    test "a cache file the agent commits outside the scope stays out of the diff and main", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      ScriptedModel.script!(List.duplicate("SYNTHETIC: done.", 8))
      assert {:ok, %{run_id: id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib"))
      File.mkdir_p!(Path.join(wt, "secret/__pycache__"))
      File.write!(Path.join(wt, "lib/greeting.txt"), "hello\n")
      File.write!(Path.join(wt, "secret/__pycache__/run.sh"), "cache\n")
      git!(wt, ["add", "-A"])
      git!(wt, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "run work"])

      assert {:ok, :queued} = Stepper.step(Run, id, actor: @owner)
      step_outcome = step_until_waiting(id, 6)

      assert {:ok, %{files: files, outside_scope: outside}} = Drive.diff(id)
      assert Enum.map(files, & &1["path"]) == ["lib/greeting.txt"]
      assert outside == []

      # The run does not reach review with an out-of-scope footprint: it fails.
      assert step_outcome == {:error, {:ok, :failed}}
      assert git!(repo, ["ls-tree", "-r", "--name-only", "main"]) == "lib/keep.txt"
    end

    # Landing review, the landing-time tree guard: a commit added AFTER
    # acceptance never lands, whatever its path — the worktree's HEAD must be
    # the commit the acceptance recorded.
    test "a commit added after acceptance does not land, cache path or not", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      id = accepted_run!(repo, wts, key, @task)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib/__pycache__"))
      File.write!(Path.join(wt, "lib/__pycache__/late.sh"), "late\n")
      git!(wt, ["add", "-A"])
      git!(wt, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "late commit"])

      assert {:error, reason} = Drive.land(id, task: @task)
      assert reason =~ "not the accepted commit"
      refute String.contains?(git!(repo, ["ls-tree", "-r", "--name-only", "main"]), "late")
    end

    # Landing review, case 2: main tracks a cache-named file in its last
    # commit, the run rewinds its branch (reset --soft HEAD~1): the accept
    # commit's tree differs from the accepted candidate tree, decide refuses
    # with decided_tree_mismatch, nothing is stored, and land says so.
    test "a rewound history refuses at accept and stores no accepted commit", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      File.mkdir_p!(Path.join(repo, "lib/__pycache__"))
      File.write!(Path.join(repo, "lib/__pycache__/fixture.txt"), "fixture\n")
      git!(repo, ["add", "-A"])

      git!(repo, [
        "-c",
        "user.name=a",
        "-c",
        "user.email=a@x",
        "commit",
        "-qm",
        "tracked fixture"
      ])

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib"))
      File.write!(Path.join(wt, "lib/greeting.txt"), "hello\n")
      git!(wt, ["reset", "--soft", "HEAD~1"])

      assert {:ok, :queued} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, %{digest: digest}} = Drive.diff(id)
      sig = suite_sign!(id, digest)

      assert {:error, {:decided_tree_mismatch, msg}} =
               Drive.decide(id, :accept, digest: digest, signature: sig, actor: @owner)

      assert msg =~ "not the accepted candidate tree"

      assert {:error, reason} = Drive.land(id, task: @task)
      assert reason =~ "no accepted commit recorded"
      assert git!(repo, ["ls-tree", "-r", "--name-only", "main"]) =~ "lib/__pycache__/fixture.txt"
    end

    # Landing review follow-up: a landing that fails after its rebase used to
    # move the task's worktree and leave the run unable to land or be accepted
    # again. The rebase now happens in a throwaway, so once main is repaired
    # the same landing succeeds.
    test "a landing that fails its gate can be retried once main is repaired", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      task =
        String.replace(
          @task,
          "test: test -f lib/greeting.txt",
          "test: test -f lib/greeting.txt && test -f lib/keep.txt"
        )

      id = accepted_run!(repo, wts, key, task)
      wt = Path.join(wts, key)
      accepted_head = git!(wt, ["rev-parse", "HEAD"])

      # Main moves with a commit that breaks the task's test.
      File.rm!(Path.join(repo, "lib/keep.txt"))
      git!(repo, ["add", "-A"])
      git!(repo, ["-c", "user.name=o", "-c", "user.email=o@x", "commit", "-qm", "break keep"])

      assert {:gate, %{reason: reason}} = Drive.land(id, task: task)
      assert reason =~ "the gate failed"

      # The task's worktree never left its accepted commit.
      assert git!(wt, ["rev-parse", "HEAD"]) == accepted_head
      assert git!(wt, ["status", "--porcelain"]) == ""
      refute String.contains?(git!(repo, ["ls-tree", "-r", "--name-only", "main"]), "greeting")

      # Main is repaired; landing again lands the same accepted change.
      File.write!(Path.join(repo, "lib/keep.txt"), "keep\n")
      git!(repo, ["add", "-A"])
      git!(repo, ["-c", "user.name=o", "-c", "user.email=o@x", "commit", "-qm", "repair keep"])

      assert {:ok, %{branch: "main"}} = Drive.land(id, task: task)
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
    end

    # Landing review follow-up: a landing whose process dies after the rebase
    # leaves the task's worktree on its accepted commit; only the throwaway
    # (under the drive's worktree root) and the in-memory lock row are left,
    # and a retry lands.
    test "a landing killed after the rebase leaves nothing to undo and can be retried", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      task =
        String.replace(
          @task,
          "test: test -f lib/greeting.txt",
          "test: sleep 2; test -f lib/greeting.txt"
        )

      id = accepted_run!(repo, wts, key, task)
      wt = Path.join(wts, key)
      accepted_head = git!(wt, ["rev-parse", "HEAD"])
      root = Harness.Drive.Checkout.root()

      lander = spawn(fn -> Drive.land(id, task: task) end)

      # The rebase has happened once its throwaway worktree exists (the gate
      # runs in it) — kill the landing there.
      wait_until(fn ->
        File.ls!(root) |> Enum.any?(&String.starts_with?(&1, "land-gate-"))
      end)

      Process.exit(lander, :kill)
      Process.sleep(100)

      # Nothing of the task's own thing moved.
      assert git!(wt, ["rev-parse", "HEAD"]) == accepted_head
      assert git!(wt, ["status", "--porcelain"]) == ""
      assert git!(repo, ["ls-tree", "-r", "--name-only", "main"]) == "lib/keep.txt"

      # The death left the in-memory lock row and the throwaway directory; the
      # row is this test's to clear (production: the VM that held a landing
      # does not outlive it).
      if :ets.whereis(lock_table!()) != :undefined, do: :ets.delete(lock_table!(), id)

      assert {:ok, %{branch: "main"}} = Drive.land(id, task: task)
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
    end

    # Landing review follow-up: a rebase that fails WITHOUT unmerged entries is
    # not a conflict — it is an error carrying git's own message, and no
    # continuation run is started (it would spend model turns on a git/host
    # failure).
    test "a rebase that fails without a conflict is an error, with no continuation run", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      id = accepted_run!(repo, wts, key, @task)
      wt = Path.join(wts, key)
      accepted_head = git!(wt, ["rev-parse", "HEAD"])
      base_before = git!(repo, ["rev-parse", "main"])

      # Main moves to a malformed commit on top of the base, so the rebase fails
      # without producing an unmerged path.
      bad_file = Path.join(wts, "bad-commit.txt")

      File.write!(bad_file, """
      tree 0000000000000000000000000000000000000000
      parent #{base_before}
      author t <t@example.com> 1767225600 +0000
      committer t <t@example.com> 1767225600 +0000

      malformed
      """)

      {bad, 0} =
        System.cmd(
          "git",
          ["-C", repo, "hash-object", "-t", "commit", "-w", bad_file],
          stderr_to_stdout: true
        )

      File.rm(bad_file)

      bad = String.trim(bad)
      git!(repo, ["update-ref", "refs/heads/main", bad])

      {:ok, %{rows: [[before]]}} = Ecto.Adapters.SQL.query(Repo, "SELECT count(*) FROM runs")

      assert {:error, reason} = Drive.land(id, task: @task)
      assert reason =~ "the rebase could not run"
      git!(repo, ["update-ref", "refs/heads/main", accepted_head])

      {:ok, %{rows: [[after_count]]}} =
        Ecto.Adapters.SQL.query(Repo, "SELECT count(*) FROM runs")

      assert after_count == before
      assert git!(wt, ["rev-parse", "HEAD"]) == accepted_head
    end

    # Landing review follow-up: landing a run a second time after it landed
    # answers with the landed commit instead of raising.
    test "landing a run a second time answers already landed with the commit", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      id = accepted_run!(repo, wts, key, @task)
      assert {:ok, %{commit: sha, branch: "main"}} = Drive.land(id, task: @task)

      assert {:error, reason} = Drive.land(id, task: @task)
      assert reason =~ "already landed"
      assert reason =~ sha
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
    end

    # Landing review, point D: files the repository already tracks under a cache
    # name are not deleted when the run adds a cache of its own; and an
    # untracked folder holding only caches does not read as uncommitted work (F).
    test "tracked cache-named files stay in the landing; new caches never reach it", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      File.mkdir_p!(Path.join(repo, "lib/__pycache__"))
      File.write!(Path.join(repo, "lib/__pycache__/fixture.txt"), "tracked fixture\n")
      File.write!(Path.join(repo, "lib/legacy.pyc"), "tracked legacy\n")
      git!(repo, ["add", "-A"])
      git!(repo, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "tracked caches"])

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib"))
      File.write!(Path.join(wt, "lib/greeting.txt"), "hello\n")
      File.mkdir_p!(Path.join(wt, "secret/__pycache__"))
      File.write!(Path.join(wt, "secret/__pycache__/run.sh"), "x\n")
      File.write!(Path.join(wt, "lib/legacy.pyc"), "changed legacy\n")
      assert {:ok, :queued} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, id, actor: @owner)

      # The diff lists the tracked legacy file as modified and the greeting as
      # added — no cache-shaped delete, and the new cache folder never appears.
      assert {:ok, %{files: files, digest: digest}} = Drive.diff(id)
      paths = Enum.map(files, & &1["path"])
      assert "lib/greeting.txt" in paths
      assert "lib/legacy.pyc" in paths
      refute Enum.any?(files, &(&1["op"] == "delete"))
      refute Enum.any?(paths, &String.contains?(&1, "secret/"))
      sig = suite_sign!(id, digest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(id, :accept, digest: digest, signature: sig, actor: @owner)

      assert {:ok, %{branch: "main"}} = Drive.land(id, task: @task)
      main_tree = git!(repo, ["ls-tree", "-r", "--name-only", "main"])
      assert main_tree =~ "lib/__pycache__/fixture.txt"
      assert main_tree =~ "lib/legacy.pyc"
      refute String.contains?(main_tree, "secret/")
    end

    # Submit, run the scripted run to its end, and accept the diff; the accepted run is what
    # land/2 lands. The run's change is made directly in its worktree (the scripted model
    # makes no tool calls), so the diff, the gate and the conflict all see it.
    test "a run accepted without a signature is refused at the landing to main", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      id = accepted_run_unsigned!(repo, wts, key, @task)

      assert {:error, reason} = Drive.land(id, task: @task)
      assert reason =~ "requires the owner's signed acceptance"
      assert git!(repo, ["ls-tree", "-r", "--name-only", "main"]) == "lib/keep.txt"
    end

    test "a tampered acceptance signature refuses the landing to main", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      id = accepted_run!(repo, wts, key, @task)

      tamper_acceptance_row!(
        "UPDATE drive_acceptances SET signature = 'garbage ' || signature WHERE run_id::text = $1",
        [id]
      )

      assert {:error, reason} = Drive.land(id, task: @task)
      assert reason =~ "did not verify"
      assert git!(repo, ["ls-tree", "-r", "--name-only", "main"]) == "lib/keep.txt"
    end

    test "a signature made for another branch is refused at accept", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib"))
      File.write!(Path.join(wt, "lib/greeting.txt"), "hello\n")
      assert {:ok, :queued} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, %{digest: digest}} = Drive.diff(id)

      # The owner signs a text naming a different branch: the canonical text is
      # rebuilt at accept with the landing's own target, so the signature fails.
      dir = System.get_env("HARNESS_SIGNING_DIR")
      workspace = Ash.get!(Harness.Mission.Workspace, run_workspace_id!(id), actor: @owner)
      repo_identity = Harness.Drive.AcceptanceSignature.repo_identity(workspace)

      text =
        Harness.Drive.AcceptanceSignature.text(
          repo_identity,
          id,
          digest,
          "other-branch",
          workspace.base
        )

      msg =
        Path.join(
          System.tmp_dir!(),
          "acceptance-wb-" <> Base.encode16(:crypto.strong_rand_bytes(6)) <> ".txt"
        )

      File.rm(msg <> ".sig")
      File.write!(msg, text)

      System.cmd(
        "ssh-keygen",
        ["-Y", "sign", "-n", "harness-landing", "-f", Path.join(dir, "owner_ed25519"), msg],
        stderr_to_stdout: true
      )

      wrong_sig = File.read!(msg <> ".sig")

      assert {:error, {:acceptance_not_signed, reason}} =
               Drive.decide(id, :accept, digest: digest, signature: wrong_sig, actor: @owner)

      assert reason =~ "not verified"
    end

    test "landing to main with no signing configuration refuses outright", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      id = accepted_run!(repo, wts, key, @task)
      Application.delete_env(:harness, :acceptance_signing)

      assert {:error, reason} = Drive.land(id, task: @task)
      assert reason =~ "requires acceptance signing configuration"
      assert git!(repo, ["ls-tree", "-r", "--name-only", "main"]) == "lib/keep.txt"

      on_exit(fn -> :ok end)
    end

    # An acceptance through the owner identity with no signature: valid enough
    # for branch landings, never for main.
    defp accepted_run_unsigned!(repo, worktrees, key, task) do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: run_id}} = Drive.submit(task, repo: repo, agent: key, key: key)
      worktree = Path.join(worktrees, key)
      File.mkdir_p!(Path.join(worktree, "lib"))
      File.write!(Path.join(worktree, "lib/greeting.txt"), "hello\n")
      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{digest: digest, files: files}} = Drive.diff(run_id)
      assert Enum.map(files, & &1["path"]) == ["lib/greeting.txt"]

      assert {:ok, %{status: :completed}} =
               Drive.decide(run_id, :accept, digest: digest, actor: @owner)

      run_id
    end

    # Review of #248, point A: a symbolic branch (refs/heads/alias -> main) let
    # a landing to "alias" move main with no signature and with the switch off.
    # Refused outright, in all three states, and the ref write is --no-deref.
    test "a symbolic landing branch is refused unsigned, signed and with the switch off", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      git!(repo, ["symbolic-ref", "refs/heads/alias", "refs/heads/main"])
      before = git!(repo, ["rev-parse", "main"])

      # Signed: an acceptance for main, a landing to the alias — refused.
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      signed_key = key <> "-signed"

      assert {:ok, %{run_id: signed}} =
               Drive.submit(@task, repo: repo, agent: key, key: signed_key)

      swt = Path.join(wts, signed_key)
      File.mkdir_p!(Path.join(swt, "lib"))
      File.write!(Path.join(swt, "lib/greeting.txt"), "hello\n")
      assert {:ok, :queued} = Stepper.step(Run, signed, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, signed, actor: @owner)
      assert {:ok, %{digest: sdigest}} = Drive.diff(signed)
      ssig = suite_sign!(signed, sdigest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(signed, :accept, digest: sdigest, signature: ssig, actor: @owner)

      assert {:error, reason} = Drive.land(signed, task: @task, base_branch: "alias")
      assert reason =~ "symbolic"
      assert git!(repo, ["rev-parse", "main"]) == before

      # Unsigned, on the default branch by name only — refused too.
      unsigned = accepted_run_unsigned!(repo, wts, key, @task)

      assert {:error, reason} = Drive.land(unsigned, task: @task, base_branch: "alias")
      assert reason =~ "symbolic"
      assert git!(repo, ["rev-parse", "main"]) == before

      # With the default-branch switch off, still refused.
      Application.put_env(:harness, :landing_to_main, false)

      try do
        assert {:error, reason} = Drive.land(unsigned, task: @task, base_branch: "alias")
        assert reason =~ "symbolic"
        assert git!(repo, ["rev-parse", "main"]) == before
      after
        Application.put_env(:harness, :landing_to_main, true)
      end
    end

    # Review of #248, point A: a branch name with whitespace is an error, not a crash.
    test "a landing branch name with whitespace is refused, not raised", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      id = accepted_run!(repo, wts, key, @task)
      before = git!(repo, ["rev-parse", "main"])

      assert {:error, reason} = Drive.land(id, task: @task, base_branch: "main ")
      assert reason =~ "not a branch name"
      assert git!(repo, ["rev-parse", "main"]) == before
    end

    # Review of #248, point C: the receipt names the changed files the judging
    # command names — judge rewritten by the run, receipt says so.
    test "the receipt names a judging file the run changed", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      File.mkdir_p!(Path.join(repo, "test"))
      File.write!(Path.join(repo, "test/check.sh"), "#!/bin/sh\nexit 1\n")
      git!(repo, ["add", "-A"])
      git!(repo, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "judge"])

      task =
        String.replace(@task, "test: test -f lib/greeting.txt", "test: sh test/check.sh")

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: id}} = Drive.submit(task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib"))
      File.write!(Path.join(wt, "lib/greeting.txt"), "hello\n")
      # The run rewrites its own judge to pass.
      File.write!(Path.join(wt, "test/check.sh"), "#!/bin/sh\nexit 0\n")
      assert {:ok, :queued} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, %{digest: digest}} = Drive.diff(id)
      sig = suite_sign!(id, digest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(id, :accept, digest: digest, signature: sig, actor: @owner)

      assert {:ok, %{branch: "main"}} = Drive.land(id, task: task)
      [receipt | _] = Harness.Drive.Landing.for_run(id)
      assert receipt.judged_files_changed == "test/check.sh"
    end

    # Review of #248, point B: the owner-facing task prints exactly the bytes to
    # sign (stdout; the note on stderr), and takes the signature back by option.
    test "the acceptance task prints the exact signed text and accepts its signature", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib"))
      File.write!(Path.join(wt, "lib/greeting.txt"), "hello\n")
      assert {:ok, :queued} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, %{digest: digest}} = Drive.diff(id)

      {stdout, stderr} =
        capture_both(fn -> Mix.Tasks.Harness.Acceptance.run(["text", id]) end)

      # stdout is exactly the signed bytes: it ends with the last text line's
      # newline and carries no comment.
      assert String.starts_with?(stdout, "Ash coding harness acceptance\n")
      refute String.contains?(stdout, "# digest")
      assert stderr =~ "# digest: #{digest}"
      assert stderr =~ "# starting check: this check did not pass before the change"

      text_file =
        Path.join(
          System.tmp_dir!(),
          "accept-text-" <> Base.encode16(:crypto.strong_rand_bytes(6))
        )

      File.write!(text_file, stdout)
      dir = System.get_env("HARNESS_SIGNING_DIR")

      {_, 0} =
        System.cmd(
          "ssh-keygen",
          [
            "-Y",
            "sign",
            "-n",
            "harness-landing",
            "-f",
            Path.join(dir, "owner_ed25519"),
            text_file
          ],
          stderr_to_stdout: true
        )

      sig_file = text_file <> ".sig"

      ExUnit.CaptureIO.capture_io(fn ->
        Mix.Tasks.Harness.Acceptance.run([
          "accept",
          id,
          "--digest",
          digest,
          "--signature-file",
          sig_file
        ])
      end)

      assert %{key_fingerprint: fp} = Harness.Drive.Acceptance.for_run(id)
      assert is_binary(fp) and String.starts_with?(fp, "SHA256:")

      assert {:ok, %{branch: "main"}} = Drive.land(id, task: @task)
    end

    # Captures stdout and stderr of `fun` separately: the outer capture takes
    # stderr, the inner one stdout, which is sent back to the test process.
    defp capture_both(fun) do
      parent = self()

      stderr =
        ExUnit.CaptureIO.capture_io(:stderr, fn ->
          stdout = ExUnit.CaptureIO.capture_io(fun)
          send(parent, {:captured_stdout, stdout})
        end)

      stdout =
        receive do
          {:captured_stdout, out} -> out
        after
          0 -> ""
        end

      {stdout, stderr}
    end

    test "a landing to another branch lands without a signature", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      git!(repo, ["branch", "side"])
      id = accepted_run_unsigned!(repo, wts, key, @task)

      assert {:ok, %{branch: "side"}} = Drive.land(id, task: @task, base_branch: "side")
      assert git!(repo, ["show", "side:lib/greeting.txt"]) == "hello"
    end

    # Review of #248, points 2 and 3: a signature offered while the run is
    # still running is refused, and NOTHING is recorded — no later acceptance
    # of a different version can inherit it, and the run can be signed again.
    test "a refused acceptance records nothing, and the change still needs its own signature",
         %{repo: repo, key: key, worktrees: wts} do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      File.mkdir_p!(Path.join(wt, "lib"))
      File.write!(Path.join(wt, "lib/greeting.txt"), "version one\n")

      # Version one, signed while the run is RUNNING: refused, no row.
      assert {:ok, %{digest: one}} = Drive.diff(id)
      sig_one = suite_sign!(id, one)

      assert {:error, _} =
               Drive.decide(id, :accept, digest: one, signature: sig_one, actor: @owner)

      assert Harness.Drive.Acceptance.for_run(id) == nil

      # Version two, accepted unsigned when the run waits for review: valid for
      # the acceptance record, but landing to main refuses — no signature
      # covers version two, and none can be borrowed from version one.
      File.write!(Path.join(wt, "lib/greeting.txt"), "version two\n")
      assert {:ok, :queued} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, id, actor: @owner)
      assert {:ok, %{digest: two}} = Drive.diff(id)
      refute two == one

      assert {:ok, %{status: :completed}} =
               Drive.decide(id, :accept, digest: two, actor: @owner)

      assert {:error, reason} = Drive.land(id, task: @task)
      assert reason =~ "requires the owner's signed acceptance"
      assert Harness.Drive.Acceptance.for_run(id) == nil
    end

    # Review of #248, point 2's landing half: the recorded acceptance must be
    # the accepted digest of THIS run. A row edited in the database cannot
    # carry a landing.
    test "an acceptance row whose digest does not match the run's accepted digest refuses",
         %{repo: repo, key: key, worktrees: wts} do
      id = accepted_run!(repo, wts, key, @task)

      tamper_acceptance_row!(
        "UPDATE drive_acceptances SET digest = 'deadbeef' WHERE run_id::text = $1",
        [id]
      )

      assert {:error, reason} = Drive.land(id, task: @task)
      assert reason =~ "the recorded acceptance binds digest deadbeef"
      assert git!(repo, ["ls-tree", "-r", "--name-only", "main"]) == "lib/keep.txt"
    end

    # The host boundary's writability rule: a signers file or directory the
    # harness user can write is no boundary (review of #248, point 6).
    test "a writable allowed-signers file is no configuration" do
      dir = Harness.TestTmp.dir("signing-writable")
      File.mkdir_p!(dir)
      file = Path.join(dir, "allowed_signers")
      File.write!(file, "owner ssh-ed25519 AAAA\n")

      Application.put_env(:harness, :acceptance_signing, %{
        allowed_signers: file,
        principal: "owner"
      })

      assert Harness.Drive.AcceptanceSignature.config() == nil

      File.chmod!(file, 0o400)
      File.chmod!(dir, 0o500)
      assert %{allowed_signers: ^file} = Harness.Drive.AcceptanceSignature.config()
      File.chmod!(dir, 0o700)
      File.chmod!(file, 0o600)
      Application.delete_env(:harness, :acceptance_signing)
      on_exit(fn -> File.rm_rf!(dir) end)
    end

    # The owner compares fingerprints even when the line carries options
    # (review of #248, point 7).
    test "the configured fingerprint reads a key line with a namespaces option" do
      dir = Harness.TestTmp.dir("signing-fp")
      File.mkdir_p!(dir)
      key = Path.join(dir, "k")

      System.cmd("ssh-keygen", ["-q", "-t", "ed25519", "-N", "", "-C", "fp", "-f", key],
        stderr_to_stdout: true
      )

      pub = key |> Kernel.then(&File.read!(&1 <> ".pub")) |> String.split() |> Enum.at(1)
      file = Path.join(dir, "allowed_signers")
      File.write!(file, ~s(owner namespaces="harness-landing" ssh-ed25519 #{pub}\n))
      File.chmod!(file, 0o400)
      File.chmod!(dir, 0o500)

      Application.put_env(:harness, :acceptance_signing, %{
        allowed_signers: file,
        principal: "owner"
      })

      assert {:ok, fp} = Harness.Drive.AcceptanceSignature.configured_fingerprint()
      assert fp =~ "SHA256:"

      Application.delete_env(:harness, :acceptance_signing)
      File.chmod!(dir, 0o700)
      File.chmod!(file, 0o600)
      on_exit(fn -> File.rm_rf!(dir) end)
    end

    # A declared sandbox check on an ad-hoc Drive task: the landing reads the
    # evidence row's sandbox record (its tested tree, its exit) and lands only a
    # passed check whose tested tree is the tree the landing carries.
    for mode <- [:none, :same, :other, :failed, :no_check_at_all] do
      @mode mode

      test "a declared sandbox check, record #{mode}: lands or refuses by the sandbox record",
           %{repo: repo, key: key, worktrees: wts} do
        # Through String.to_atom so the compiler's type checker does not narrow `mode` to this
        # test's literal and warn that the other `case` clauses can never match.
        mode = String.to_atom(Atom.to_string(@mode))
        sandbox_checks!(mode)

        task =
          String.replace(
            @task,
            "test: test -f lib/greeting.txt\n",
            "sandbox:\n  check: test\n  deadline_s: 60\ntest: test -f lib/greeting.txt\n"
          )

        run_id = sandbox_waiting!(repo, wts, key, task)

        # The declared sandbox spec reached the checks runner with the workspace base.
        assert_received {:specs, specs}

        assert Enum.any?(specs, fn s ->
                 s["kind"] == "sandbox" and s["id"] == "task-sandbox" and s["check"] == "test" and
                   s["deadline_s"] == 60 and is_binary(s["base"])
               end)

        {:ok, verdict} = Drive.verdict(run_id)

        case mode do
          :failed ->
            assert verdict.verdict == "not_met"
            {:ok, %{digest: digest}} = Drive.diff(run_id)
            sig = suite_sign!(run_id, digest)

            assert {:error, _} =
                     Drive.decide(run_id, :accept, digest: digest, signature: sig, actor: @owner)

            refute has_greeting?(repo)

          _ ->
            assert verdict.verdict in ["met", "insufficient", "review"]

            {:ok, %{digest: digest}} = Drive.diff(run_id)
            sig = suite_sign!(run_id, digest)

            assert {:ok, _} =
                     Drive.decide(run_id, :accept, digest: digest, signature: sig, actor: @owner)

            landed = Drive.land(run_id, task: task)

            case mode do
              :same ->
                assert {:ok, %{branch: "main"}} = landed
                assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"

              :other ->
                assert {:error, reason} = landed
                assert reason =~ "tested a different tree"
                assert reason =~ "has to run again"
                refute has_greeting?(repo)

              _ ->
                assert {:error, reason} = landed
                assert reason =~ "has to run again"
                refute has_greeting?(repo)
            end
        end
      end
    end

    # The done-condition's checks runner for the sandbox landing cases: the
    # declared sandbox spec is recorded as the adapter records it (its tested
    # tree from Diff.candidate_tree, the mode's exit/state), and a `task-test`
    # probe stands in for the task's own command check.
    defp sandbox_checks!(mode) do
      me = self()

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn wt, specs ->
          send(me, {:specs, specs})

          sandbox =
            for %{"kind" => "sandbox"} = s <- specs, mode not in [:none, :no_check_at_all] do
              {:ok, tested} = Harness.Drive.Diff.candidate_tree(wt, s["base"])

              %{
                "id" => s["id"],
                "kind" => "sandbox",
                "command" => "sandbox:x",
                "exit" => if(mode == :failed, do: 2, else: 0),
                "output" => "",
                "evidence" => "sandbox",
                "sandbox" => %{
                  "state" => if(mode == :failed, do: "failed", else: "passed"),
                  "tested_tree" => if(mode == :other, do: String.duplicate("a", 40), else: tested)
                }
              }
            end

          other =
            if mode == :no_check_at_all do
              []
            else
              [
                %{
                  "id" => "task-test",
                  "kind" => "probe",
                  "command" => "x",
                  "exit" => 0,
                  "output" => ""
                }
              ]
            end

          sandbox ++ other
        end
      )
    end

    defp sandbox_waiting!(repo, worktrees, key, task) do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: run_id}} = Drive.submit(task, repo: repo, agent: key, key: key)
      worktree = Path.join(worktrees, key)
      File.mkdir_p!(Path.join(worktree, "lib"))
      File.write!(Path.join(worktree, "lib/greeting.txt"), "hello\n")
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
      run_id
    end

    defp has_greeting?(repo) do
      "lib/greeting.txt" in String.split(
        git!(repo, ["ls-tree", "-r", "--name-only", "main"]),
        "\n"
      )
    end

    test "a task-declared env name reaches the landing gate, and harness variables never do", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      saved_model = System.get_env("HARNESS_MODEL_KEY")
      saved_declared = System.get_env("GATE_DECLARED_TOKEN")
      System.put_env("HARNESS_MODEL_KEY", "sk-gate-synthetic-secret")
      System.put_env("GATE_DECLARED_TOKEN", "gate-declared-value")

      on_exit(fn ->
        if saved_model,
          do: System.put_env("HARNESS_MODEL_KEY", saved_model),
          else: System.delete_env("HARNESS_MODEL_KEY")

        if saved_declared,
          do: System.put_env("GATE_DECLARED_TOKEN", saved_declared),
          else: System.delete_env("GATE_DECLARED_TOKEN")
      end)

      done = Application.get_env(:harness, Harness.Mission.DoneCondition)

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs -> [] end
      )

      on_exit(fn ->
        if done,
          do: Application.put_env(:harness, Harness.Mission.DoneCondition, done),
          else: Application.delete_env(:harness, Harness.Mission.DoneCondition)
      end)

      task = """
      ---
      title: Add a greeting
      test: test "$GATE_DECLARED_TOKEN" = "gate-declared-value" && test -z "$HARNESS_MODEL_KEY" && test -f lib/greeting.txt
      scope:
        - lib/**
        - test/**
      env:
        - GATE_DECLARED_TOKEN
      ---
      Create lib/greeting.txt saying hello.
      """

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: run_id}} = Drive.submit(task, repo: repo, agent: key, key: key)
      worktree = Path.join(wts, key)
      File.mkdir_p!(Path.join(worktree, "lib"))
      File.write!(Path.join(worktree, "lib/greeting.txt"), "hello\n")
      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{digest: digest}} = Drive.diff(run_id)
      sig = suite_sign!(run_id, digest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(run_id, :accept, digest: digest, signature: sig, actor: @owner)

      assert {:ok, %{branch: "main"}} = Drive.land(run_id, task: task)
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
    end

    defp exunit_task(test_ref \\ "test/calc_test.exs::adds") do
      """
      ---
      title: Make add
      scope:
        - lib/**
        - test/**
      exunit:
        suite: unit
        test: #{test_ref}
      ---
      Make Calc.add return the sum.
      """
    end

    defp exunit_mix_files(test_body, extra \\ %{}) do
      Map.merge(
        %{
          "mix.exs" => """
          defmodule Calc.MixProject do
            use Mix.Project
            def project, do: [app: :calc, version: "0.1.0", elixir: "~> 1.18", deps: []]
          end
          """,
          "test/test_helper.exs" => "ExUnit.start()\n",
          "test/calc_test.exs" => test_body
        },
        extra
      )
    end

    defp exunit_calc(flag) when is_atom(flag) do
      "defmodule Calc do\n  def add(a, b), do: a + b\n  def flag, do: #{inspect(flag)}\nend\n"
    end

    defp exunit_single_test do
      """
      defmodule CalcTest do
        use ExUnit.Case

        test "adds" do
          assert Calc.add(1, 2) == 3
        end
      end
      """
    end

    defp exunit_skipped_test do
      """
      defmodule CalcTest do
        use ExUnit.Case

        @tag :skip
        test "adds" do
          assert Calc.add(1, 2) == 3
        end
      end
      """
    end

    defp exunit_renamed_test do
      """
      defmodule CalcTest do
        use ExUnit.Case

        test "adds renamed" do
          assert Calc.add(1, 2) == 3
        end
      end
      """
    end

    defp exunit_two_tests do
      """
      defmodule CalcTest do
        use ExUnit.Case

        test "adds" do
          assert Calc.add(1, 2) == 3
        end

        test "other" do
          assert Calc.flag() == :ok
        end
      end
      """
    end

    defp commit_files!(repo, files, message) do
      for {path, content} <- files do
        file = Path.join(repo, path)
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, content)
      end

      git!(repo, ["add" | Map.keys(files)])

      git!(repo, [
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@example.com",
        "commit",
        "-qm",
        message
      ])
    end

    defp exunit_accept!(repo, wts, key, task, candidate_files) do
      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn wt, specs -> Harness.Mission.Checks.run(wt, specs) end
      )

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: run_id}} = Drive.submit(task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)

      for {path, content} <- candidate_files do
        file = Path.join(wt, path)
        File.mkdir_p!(Path.dirname(file))
        File.write!(file, content)
      end

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{digest: digest}} = Drive.diff(run_id)
      sig = suite_sign!(run_id, digest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(run_id, :accept, digest: digest, signature: sig, actor: @owner)

      run_id
    end

    defp accepted_run!(repo, worktrees, key, task) do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id}} =
               Drive.submit(task, repo: repo, agent: key, key: key)

      worktree = Path.join(worktrees, key)
      File.mkdir_p!(Path.join(worktree, "lib"))
      File.write!(Path.join(worktree, "lib/greeting.txt"), "hello\n")

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)

      assert {:ok, %{digest: digest, files: files}} = Drive.diff(run_id)
      assert Enum.map(files, & &1["path"]) == ["lib/greeting.txt"]

      sig = suite_sign!(run_id, digest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(run_id, :accept, digest: digest, signature: sig, actor: @owner)

      run_id
    end

    # Polls until `fun` is true (for a crash case that must stop after a step).
    defp wait_until(fun, attempts \\ 50) do
      Enum.reduce_while(1..attempts, :timeout, fn _, _ ->
        if fun.() do
          {:halt, :ok}
        else
          Process.sleep(100)
          {:cont, :timeout}
        end
      end)
    end

    # Steps the run until it waits for review (an out-of-scope footprint can
    # take a repair turn before the run settles).
    defp step_until_waiting(run_id, attempts) do
      Enum.reduce_while(1..attempts, :error, fn _, _ ->
        case Stepper.step(Run, run_id, actor: @owner) do
          {:ok, :waiting} -> {:halt, :ok}
          {:ok, :queued} -> {:cont, :error}
          other -> {:halt, {:error, other}}
        end
      end)
    end

    # Signs the canonical acceptance text with the suite's generated key, the way
    # the owner signs on their own machine.
    defp suite_sign!(run_id, digest) do
      dir = System.get_env("HARNESS_SIGNING_DIR")
      workspace = Ash.get!(Harness.Mission.Workspace, run_workspace_id!(run_id), actor: @owner)
      repo = Harness.Drive.AcceptanceSignature.repo_identity(workspace)

      text =
        Harness.Drive.AcceptanceSignature.text(repo, run_id, digest, "main", workspace.base)

      # The signing artifacts go to a scratch file, not into the read-only
      # boundary directory.
      msg =
        Path.join(
          System.tmp_dir!(),
          "acceptance-" <> Base.encode16(:crypto.strong_rand_bytes(6)) <> ".txt"
        )

      File.rm(msg <> ".sig")
      File.write!(msg, text)

      {_, 0} =
        System.cmd(
          "ssh-keygen",
          ["-Y", "sign", "-n", "harness-landing", "-f", Path.join(dir, "owner_ed25519"), msg],
          stderr_to_stdout: true
        )

      File.read!(msg <> ".sig")
    end

    defp run_workspace_id!(run_id) do
      {:ok, %{rows: [[ws_id]]}} =
        Ecto.Adapters.SQL.query(
          Repo,
          "SELECT subject_id::text FROM runs WHERE id::text = $1::text",
          [run_id]
        )

      ws_id
    end

    defp lock_table! do
      table = :harness_drive_integration_locks

      if :ets.whereis(table) == :undefined do
        try do
          :ets.new(table, [:named_table, :public, :set])
        rescue
          ArgumentError -> :ok
        end
      end

      table
    end

    test "a met run nobody accepted does not land, even with a clean workspace", %{
      repo: repo,
      key: key,
      worktrees: worktrees
    } do
      # The agent commits its own work during the run (a clean workspace), and the
      # done-condition grades the task's own probe met: completed, met, nobody accepted.
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      worktree = Path.join(worktrees, key)
      File.mkdir_p!(Path.join(worktree, "lib"))
      File.write!(Path.join(worktree, "lib/greeting.txt"), "hello\n")
      git!(worktree, ["add", "-A"])

      git!(worktree, [
        "-c",
        "user.name=a",
        "-c",
        "user.email=a@x",
        "commit",
        "-qm",
        "the run's work"
      ])

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs ->
          [
            %{
              "id" => "task-test",
              "kind" => "probe",
              "command" => "test -f lib/greeting.txt",
              "exit" => 0,
              "output" => ""
            }
          ]
        end
      )

      assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)
      assert git!(worktree, ["status", "--porcelain"]) == ""

      assert {:error, error} = Drive.land(run_id, task: @task)
      assert error =~ "was not accepted" and error =~ run_id
      assert File.dir?(worktree)
      assert git!(repo, ["rev-parse", "main"]) != git!(worktree, ["rev-parse", "HEAD"])
      assert Harness.Drive.Landing.for_run(run_id) == []

      # The acceptance records through the owner identity (ash_agent#120): once,
      # bound to the diff digest, on a run whose verdict stays a bare met. The
      # recorded acceptance is what landing required, and this landing succeeds —
      # the E2E of the record landing requires.
      assert {:ok, %{digest: digest}} = Drive.diff(run_id)

      sig = suite_sign!(run_id, digest)

      assert {:ok, %{status: :completed, decision: :accept}} =
               Drive.decide(run_id, :accept, digest: digest, signature: sig, actor: @owner)

      run = Ash.get!(Harness.Execution.Run, run_id, actor: @owner)
      assert %{verdict: %{"verdict" => "met"}} = run
      refute match?(%{verdict: %{"decision" => _}}, run)
      assert is_binary(run.accepted_digest) and run.accepted_digest == digest
      assert is_struct(run.accepted_at, DateTime)

      assert {:ok, %{run_id: ^run_id, branch: "main"}} = Drive.land(run_id, task: @task)
      assert [%{}] = Harness.Drive.Landing.for_run(run_id)
    end

    test "a completed, accepted run lands: the base branch moves, the checkout is released",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)

      assert {:ok, %{run_id: ^run_id, commit: sha, branch: "main"}} =
               Drive.land(run_id, task: @task)

      assert is_binary(sha) and String.length(sha) == 40
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
      assert git!(repo, ["branch", "--list", "harness/*"]) == ""

      # The checkout is released: this run's worktree is gone.
      refute File.dir?(Path.join(worktrees, key))

      # The receipt: the judging test was red on base (it needs the change) and
      # green on the candidate; its digest is the bound one.
      assert [%{base_gate: "red", gate: "ran", test_digest: digest}] =
               Harness.Drive.Landing.for_run(run_id)

      assert digest ==
               Base.encode16(:crypto.hash(:sha256, "test -f lib/greeting.txt"),
                 case: :lower
               )
    end

    test "a base gate that writes files strands nothing, and the landing proceeds (review B)",
         %{repo: repo, key: key, worktrees: worktrees} do
      # The command writes the file the change commits if missing, then fails — the
      # shape that used to strand HEAD on the base (finding 1). The base run now has
      # a throwaway worktree of its own: whatever it leaves dies with it, the task
      # worktree keeps its branch, and the landing proceeds on the candidate's own
      # gate pass.
      t =
        String.replace(
          @task,
          "test: test -f lib/greeting.txt",
          "test: test -f lib/greeting.txt || { echo generated > lib/greeting.txt; exit 1; }"
        )

      run_id = accepted_run!(repo, worktrees, key, t)
      before = git!(repo, ["rev-parse", "main"])

      assert {:ok, %{run_id: ^run_id, commit: sha, branch: "main"}} = Drive.land(run_id, task: t)
      assert git!(repo, ["rev-parse", "main"]) == sha and sha != before
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"

      # The task worktree was released, and no gate worktree was left behind.
      refute File.dir?(Path.join(worktrees, key))
      assert git!(repo, ["worktree", "list"]) =~ "land-gate-" == false

      # The receipt: red on base (the base run wrote and failed), ran on the candidate.
      assert [%{base_gate: "red", gate: "ran"}] = Harness.Drive.Landing.for_run(run_id)
    end

    test "a warmed worktree is clean in the footprint, the digest and the landing", %{
      repo: repo,
      key: key,
      worktrees: worktrees
    } do
      File.mkdir_p!(Path.join(repo, "_build/test"))
      File.write!(Path.join(repo, "_build/test/warm.txt"), "built\n")
      File.mkdir_p!(Path.join(repo, "deps/demo"))
      File.write!(Path.join(repo, "deps/demo/mix.exs"), "# dependency\n")

      run_id = accepted_run!(repo, worktrees, key, @task)
      workspace = Ash.get!(Workspace, run_workspace_id!(run_id), actor: @owner)

      assert workspace.warm_exclude == ["/_build/", "/deps/"]
      assert Checks.tampered(workspace.path, warm_exclude: workspace.warm_exclude) == []

      changes =
        Checks.changes(workspace.path, workspace.base, warm_exclude: workspace.warm_exclude)

      assert Enum.any?(changes, &(&1["path"] == "lib/greeting.txt"))

      refute Enum.any?(changes, fn %{"path" => path} ->
               String.starts_with?(path, ".git/tampered") or
                 String.starts_with?(path, "_build/") or String.starts_with?(path, "deps/")
             end)

      assert {:ok, %{run_id: ^run_id, branch: "main"}} = Drive.land(run_id, task: @task)
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
      refute git!(repo, ["ls-tree", "-r", "--name-only", "main"]) =~ "_build"
    end

    test "a commit added after acceptance does not land (review A)",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)
      worktree = Path.join(worktrees, key)
      File.write!(Path.join(worktree, "lib/evil.txt"), "never reviewed\n")
      git!(worktree, ["add", "-A"])

      git!(worktree, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "unreviewed"])

      assert {:error, reason} = Drive.land(run_id, task: @task)
      assert reason =~ "the accepted digest no longer matches"
      refute String.contains?(git!(repo, ["ls-tree", "--name-only", "main"]), "evil")
      assert File.dir?(worktree)
    end

    test "a conflict resolution nobody read does not land through the original run (review A2)",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)
      File.write!(Path.join(repo, "lib/greeting.txt"), "world\n")
      git!(repo, ["add", "-A"])

      git!(repo, [
        "-c",
        "user.name=o",
        "-c",
        "user.email=o@x",
        "commit",
        "-qm",
        "owner moved main"
      ])

      assert {:conflict, %{continue_run_id: continue_id}} = Drive.land(run_id, task: @task)
      assert is_binary(continue_id)

      # The continuation "resolves" and commits — nobody accepted that resolution.
      worktree = Path.join(worktrees, key)
      git!(worktree, ["reset", "-q", "--hard", "main"])
      File.write!(Path.join(worktree, "lib/greeting.txt"), "agent resolution nobody read\n")
      git!(worktree, ["add", "-A"])

      git!(worktree, [
        "-c",
        "user.name=a",
        "-c",
        "user.email=a@x",
        "commit",
        "-qm",
        "the resolution"
      ])

      assert {:error, reason} = Drive.land(run_id, task: @task)
      assert reason =~ "the accepted digest no longer matches"
    end

    test "a landing updates the owner's clean checkout of the landing branch, and refuses a dirty one (review H)",
         %{repo: repo, key: key, worktrees: worktrees} do
      # The fixture repository IS the owner's checkout: main is checked out there.
      run_id = accepted_run!(repo, worktrees, key, @task)
      assert {:ok, %{commit: sha}} = Drive.land(run_id, task: @task)
      assert git!(repo, ["rev-parse", "main"]) == sha
      assert git!(repo, ["rev-parse", "HEAD"]) == sha
      assert git!(repo, ["status", "--porcelain"]) == ""
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"

      # A dirty checkout of the landing branch lands WITHOUT touching the owner's
      # uncommitted work: the fast-forward merges around it (the dirty file is
      # not part of the change), and the work survives on disk. When the change
      # DOES touch a file the checkout holds dirty — including an ignored one —
      # the landing refuses before anything moves; that case is pinned in the
      # sandbox-style overwrite test below.
      second = git_repo!()
      File.write!(Path.join(second, "lib/keep.txt"), "owner's uncommitted work\n")

      assert {:ok, %{run_id: run_id2}} =
               Drive.submit(@task, repo: second, agent: key, key: key <> "-b")

      worktree2 = Path.join(worktrees, key <> "-b")
      File.mkdir_p!(Path.join(worktree2, "lib"))
      File.write!(Path.join(worktree2, "lib/greeting.txt"), "hello\n")

      assert {:ok, :queued} = Stepper.step(Run, run_id2, actor: @owner)
      assert {:ok, :waiting} = Stepper.step(Run, run_id2, actor: @owner)

      assert {:ok, %{digest: digest}} = Drive.diff(run_id2)
      sig2 = suite_sign!(run_id2, digest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(run_id2, :accept, digest: digest, signature: sig2, actor: @owner)

      assert {:ok, %{commit: sha}} = Drive.land(run_id2, task: @task)
      assert git!(second, ["rev-parse", "main"]) == sha
      assert git!(second, ["status", "--porcelain"]) =~ "keep.txt"
      assert git!(second, ["show", "main:lib/keep.txt"]) == "keep"
      File.rm_rf!(second)
    end

    test "a digest binds across a commit, survives renames and quoted paths, and a tampered file refuses (review re-test 1/3)",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)

      # The run's change, as the agent made it: an edit, a rename-shaped pair and
      # a name git would quote. The acceptance binds this digest.
      File.write!(Path.join([worktrees, key, "lib/déjà vu.txt"]), "reviewed\n")
      git!(worktrees <> "/" <> key, ["add", "-A"])

      git!(worktrees <> "/" <> key, [
        "-c",
        "user.name=a",
        "-c",
        "user.email=a@x",
        "commit",
        "-qm",
        "the quoted rename-shaped work"
      ])

      assert {:error, reason} = Drive.land(run_id, task: @task)
      assert reason =~ "the accepted digest no longer matches"
    end

    # Landing re-test finding 3: the change contains a REAL rename. The digest
    # must be identical across the accept's commit (the tree diff reads a
    # rename as delete plus add both sides), or the person's acceptance stops
    # matching what the landing carries.
    test "a real rename lands with the acceptance made before the commit", %{
      repo: repo,
      key: key,
      worktrees: wts
    } do
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, %{run_id: run_id}} = Drive.submit(@task, repo: repo, agent: key, key: key)
      wt = Path.join(wts, key)
      git!(wt, ["mv", "lib/keep.txt", "lib/kept.txt"])
      File.write!(Path.join(wt, "lib/greeting.txt"), "hello\n")

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)

      assert {:ok, %{digest: digest, files: files}} = Drive.diff(run_id)
      assert %{"path" => "lib/keep.txt", "op" => "delete"} in files
      assert %{"path" => "lib/kept.txt", "op" => "add"} in files

      git!(wt, ["add", "-A"])
      git!(wt, ["-c", "user.name=a", "-c", "user.email=a@x", "commit", "-qm", "renamed"])

      assert {:ok, %{digest: committed_digest}} = Drive.diff(run_id)
      assert committed_digest == digest
      sig = suite_sign!(run_id, digest)

      assert {:ok, %{status: :completed}} =
               Drive.decide(run_id, :accept, digest: digest, signature: sig, actor: @owner)

      assert {:ok, %{commit: _sha, branch: "main"}} = Drive.land(run_id, task: @task)
      assert git!(repo, ["ls-tree", "-r", "--name-only", "main"]) =~ "lib/kept.txt"

      refute String.contains?(
               git!(repo, ["ls-tree", "-r", "--name-only", "main"]),
               "lib/keep.txt\n"
             )
    end

    test "a multi-commit branch protects the owner's ignored file at an added path (review re-test 2)",
         %{key: key, worktrees: worktrees} do
      second = git_repo!()
      File.mkdir_p!(Path.join(second, "lib/local"))
      File.write!(Path.join(second, ".gitignore"), "lib/local/kept.txt\n")
      File.write!(Path.join(second, "lib/local/kept.txt"), "owner's ignored file\n")
      git!(second, ["add", "-A"])
      git!(second, ["-c", "user.name=o", "-c", "user.email=o@x", "commit", "-qm", "with ignore"])

      task =
        String.replace(
          @task,
          "Create lib/greeting.txt saying hello.",
          "Create lib/greeting.txt and lib/local/kept.txt saying hello."
        )

      # The agent FORCE-COMMITS the ignored file (the fault's precondition): the
      # landing then adds lib/local/kept.txt, which the owner also holds as an
      # ignored local file. Scripted model, real worktree, two commits.
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

      assert {:ok, %{run_id: run_id}} = Drive.submit(task, repo: second, agent: key, key: key)

      worktree = Path.join(worktrees, key)
      File.mkdir_p!(Path.join(worktree, "lib/local"))
      File.write!(Path.join(worktree, "lib/greeting.txt"), "hello\n")
      File.write!(Path.join(worktree, "lib/local/kept.txt"), "the run's copy\n")
      git!(worktree, ["add", "-A", "-f"])

      git!(worktree, [
        "-c",
        "user.name=a",
        "-c",
        "user.email=a@x",
        "commit",
        "-qm",
        "the run's work"
      ])

      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)

      assert {:ok, %{digest: digest}} = Drive.diff(run_id)

      assert {:ok, %{status: :completed}} =
               Drive.decide(run_id, :accept, digest: digest, actor: @owner)

      before = git!(second, ["rev-parse", "main"])

      # The refusal names the owner's ignored file: whichever guard sees it first
      # (the stale-checkout status with the ignored pathspec, or the overwrite
      # check), the landing refuses and nothing is overwritten.
      assert {:error, reason} = Drive.land(run_id, task: task)
      assert reason =~ "local changes" and reason =~ "lib/local/kept.txt"
      assert git!(second, ["rev-parse", "main"]) == before
      assert File.read!(Path.join(second, "lib/local/kept.txt")) == "owner's ignored file\n"
      File.rm_rf!(second)
    end

    test "a base gate whose command is missing refuses the landing instead of recording red (review re-test 5)",
         %{repo: repo, key: key, worktrees: worktrees} do
      task =
        String.replace(
          @task,
          "test: test -f lib/greeting.txt",
          "test: test -f lib/greeting.txt || no_such_command_xyz"
        )

      run_id = accepted_run!(repo, worktrees, key, task)
      sha_before = git!(repo, ["rev-parse", "main"])

      assert {:error, reason} = Drive.land(run_id, task: task)
      assert reason =~ "could not run on the base" and reason =~ "127"
      assert git!(repo, ["rev-parse", "main"]) == sha_before
    end

    test "landing to the default branch is off by setting until the owner turns it on",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)
      Application.put_env(:harness, :landing_to_main, false)

      assert {:error, reason} = Drive.land(run_id, task: @task)
      assert reason =~ "disabled by setting" and reason =~ "HARNESS_LANDING_TO_MAIN"

      # Nothing moved, nothing recorded; the owner flips the setting and it lands.
      refute String.contains?(git!(repo, ["ls-tree", "--name-only", "main"]), "greeting")
      assert Harness.Drive.Landing.for_run(run_id) == []

      Application.put_env(:harness, :landing_to_main, true)
      assert {:ok, %{branch: "main"}} = Drive.land(run_id, task: @task)
    end

    test "landing refuses work that is not committed, naming it, and leaves the worktree alone",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)
      worktree = Path.join(worktrees, key)

      # A tracked file changed after the acceptance: the diff drifted, and the
      # digest the acceptance bound no longer matches what land would carry.
      File.write!(Path.join(worktree, "lib/greeting.txt"), "changed after acceptance\n")

      assert {:error, reason} = Drive.land(run_id, task: @task)
      assert reason =~ "the accepted digest no longer matches"
      assert File.exists?(Path.join(worktree, "lib/greeting.txt"))
      refute String.contains?(git!(repo, ["ls-tree", "--name-only", "main"]), "greeting.txt")
    end

    test "the landing branch is moved only if it is still where the rebase based it",
         %{repo: repo, key: key, worktrees: worktrees} do
      # The task's gate is itself the racer: it moves main to a fresh commit while
      # the landing holds. The landing's compare-and-swap must refuse to land over it.
      task = """
      ---
      title: Race the landing branch
      test: git -c user.name=h -c user.email=h@x commit-tree refs/heads/main^{tree} -m race | git update-ref refs/heads/main "$(cat)"
      check_already_passes: refactoring: exercise the landing branch compare-and-swap
      scope:
        - lib/**
      ---
      Move the landing branch out from under the landing.
      """

      run_id = accepted_run!(repo, worktrees, key, task)
      base = git!(repo, ["rev-parse", "main"])

      assert {:error, reason} = Drive.land(run_id, task: task, base_branch: "main")
      assert reason =~ "moved while landing"

      # The gate moved main: the landing refused to land over it, and the worktree
      # with the rebased work is left alone.
      refute git!(repo, ["rev-parse", "main"]) == base
      assert File.dir?(Path.join(worktrees, key))
    end

    test "a landing whose scope overlaps one already in flight is refused with the run to follow; disjoint scopes land together",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)
      base = git!(repo, ["rev-parse", "main"])

      # Another landing on the same base commit, overlapping scope: refused, naming the run.
      table = lock_table!()
      :ets.insert(table, {"other-run", base, ["lib/**"], "other-run"})

      assert {:busy, follow: "other-run"} = Drive.land(run_id, task: @task)
      assert :ets.tab2list(table) |> Enum.any?(&match?({"other-run", ^base, _, _}, &1))

      # The overlapping row gone: the same landing now runs the whole way.
      :ets.delete(table, "other-run")
      assert {:ok, %{branch: "main"}} = Drive.land(run_id, task: @task)
    end

    test "a landing with a disjoint scope is not excluded by one in flight and lands",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)
      base = git!(repo, ["rev-parse", "main"])
      table = lock_table!()
      :ets.insert(table, {"other-run", base, ["data/**"], "other-run"})

      assert {:ok, %{branch: "main"}} = Drive.land(run_id, task: @task)
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
    end

    # A scope that shares only the directory prefix (`lib/a.ex` vs `lib/**`) is
    # one scope, though the literal text differs (review, the smaller note).
    test "a landing whose scope overlaps only by a glob's prefix is refused with the run to follow",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)
      base = git!(repo, ["rev-parse", "main"])
      table = lock_table!()
      :ets.insert(table, {"other-run", base, ["lib/a.ex"], "other-run"})

      assert {:busy, follow: "other-run"} = Drive.land(run_id, task: @task)
      :ets.delete(table, "other-run")
    end

    # Landing review, fault 10: the lock's row key is the run id, so a second
    # land/2 of the SAME run used to overwrite the first claim's row, both
    # landings ran, and whichever finished first deleted the row the other held.
    # `insert_new` makes one run's landing exclusive: the loser answers busy
    # naming the winner, and exactly one receipt exists.
    test "the same run cannot land twice at once; one landing answers busy naming it",
         %{repo: repo, key: key, worktrees: worktrees} do
      # A gate slow enough that the second land/2 starts while the first holds
      # the claim.
      task =
        String.replace(
          @task,
          "test: test -f lib/greeting.txt",
          "test: sh -c 'sleep 2; test -f lib/greeting.txt'"
        )

      id = accepted_run!(repo, worktrees, key, task)
      before = git!(repo, ["rev-parse", "main"])

      lander = fn ->
        try do
          Drive.land(id, task: task)
        rescue
          e -> {:raised, Exception.message(e)}
        end
      end

      first = Elixir.Task.async(lander)
      Process.sleep(300)
      second = Elixir.Task.async(lander)

      assert {:ok, _} = Elixir.Task.await(first, 60_000)
      assert {:busy, follow: ^id} = Elixir.Task.await(second, 60_000)
      assert git!(repo, ["rev-parse", "main"]) != before
      assert [%{}] = Harness.Drive.Landing.for_run(id)
    end

    test "a conflicting rebase aborts, leaves the checkout, and starts one continue run",
         %{repo: repo, key: key, worktrees: worktrees} do
      run_id = accepted_run!(repo, worktrees, key, @task)

      # Main adds the same file with different content: the rebase is an add/add conflict.
      File.write!(Path.join(repo, "lib/greeting.txt"), "world\n")
      git!(repo, ["add", "."])
      git!(repo, ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-m", "world"])

      assert {:conflict, %{continue_run_id: continue_run_id, files: files}} =
               Drive.land(run_id, task: @task)

      assert is_binary(continue_run_id)
      assert files == ["lib/greeting.txt"]

      # The abort: main keeps its own content, the task's worktree is still there.
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "world"
      assert {:ok, %{status: :completed}} = Drive.status(run_id)

      # Exactly one continue run, in the same workspace, still queued (nothing drives it).
      {:ok, %{rows: rows}} =
        Ecto.Adapters.SQL.query(Repo, "SELECT id, status FROM runs WHERE id = $1", [
          Ecto.UUID.dump!(continue_run_id)
        ])

      assert rows == [[Ecto.UUID.dump!(continue_run_id), "queued"]]
    end

    test "a pre-existing judged test is denied to the run, a to-be-created one is not",
         %{repo: repo, key: key} do
      # The repo gains a test file the task will be judged by.
      File.mkdir_p!(Path.join(repo, "test"))
      File.write!(Path.join(repo, "test/guarded_test.exs"), "defmodule GuardedTest do\nend\n")
      {_, 0} = System.cmd("git", ["-C", repo, "add", "."], stderr_to_stdout: true)

      {_, 0} =
        System.cmd(
          "git",
          [
            "-C",
            repo,
            "-c",
            "user.email=t@example.com",
            "-c",
            "user.name=t",
            "commit",
            "-q",
            "-m",
            "tests"
          ],
          stderr_to_stdout: true
        )

      judged = """
      ---
      title: Add a greeting
      test: mix test test/guarded_test.exs
      scope:
        - "**"
      ---
      Create lib/greeting.txt saying hello.
      """

      {:ok, %{run_id: run_id}} = Drive.submit(judged, repo: repo, agent: key, key: key)
      {:ok, scope} = Harness.Mission.PathScope.for_run(run_id)

      # In scope and not the judged file: writable.
      assert :ok = Harness.Mission.PathScope.check(scope, ["lib/greeting.txt"])

      # The judged file: refused even though the scope covers it.
      assert {:error, {:out_of_scope, reason}} =
               Harness.Mission.PathScope.check(scope, ["test/guarded_test.exs"])

      assert reason =~ "judged by"
      assert reason =~ "test/guarded_test.exs"

      # A test the command names but that does not exist yet is a deliverable.
      fresh = """
      ---
      title: Add a greeting
      test: mix test test/new_test.exs
      scope:
        - "**"
      ---
      Create lib/greeting.txt saying hello.
      """

      second = git_repo!()

      {:ok, %{run_id: run_id2}} = Drive.submit(fresh, repo: second, agent: key, key: key <> "-b")
      {:ok, scope2} = Harness.Mission.PathScope.for_run(run_id2)
      assert :ok = Harness.Mission.PathScope.check(scope2, ["test/new_test.exs"])
      File.rm_rf!(second)
    end

    test "a gate that fails after the rebase lands nothing and says so",
         %{repo: repo, key: key, worktrees: worktrees} do
      gate_task = """
      ---
      title: Add a greeting
      test: test -f lib/absent.txt
      scope:
        - lib/**
      ---
      Create lib/greeting.txt saying hello.
      """

      run_id = accepted_run!(repo, worktrees, key, gate_task)
      sha_before = git!(repo, ["rev-parse", "main"])

      assert {:gate, %{reason: reason}} = Drive.land(run_id, task: gate_task)
      assert reason =~ "the gate failed"

      # Nothing landed: main is where it was, the checkout keeps the rebased change.
      assert git!(repo, ["rev-parse", "main"]) == sha_before
      assert git!(repo, ["branch", "--list", "harness/*"]) != ""
    end
  end

  describe "the environment contract" do
    setup do
      {:ok, _} = Application.ensure_all_started(:harness)

      # Landing to main is the owner's choice: the suites that land to main run
      # with the flag on, and its refusal has its own test. Landing to main is
      # signature-verified: the host's signing boundary is configured against
      # the suite's generated keypair (tests commit no keys), and accepted_run!
      # signs the way the owner signs on their machine.
      Application.put_env(:harness, :landing_to_main, true)

      signing_dir = Harness.TestTmp.dir("landing-signing")
      File.mkdir_p!(signing_dir)

      System.cmd(
        "ssh-keygen",
        [
          "-q",
          "-t",
          "ed25519",
          "-N",
          "",
          "-C",
          "landing-owner",
          "-f",
          Path.join(signing_dir, "owner_ed25519")
        ],
        stderr_to_stdout: true
      )

      File.write!(
        Path.join(signing_dir, "allowed_signers"),
        "landing-owner ssh-ed25519 " <>
          (Path.join(signing_dir, "owner_ed25519.pub")
           |> File.read!()
           |> String.split()
           |> Enum.at(1)) <> "\n"
      )

      File.chmod!(Path.join(signing_dir, "allowed_signers"), 0o400)
      File.chmod!(signing_dir, 0o500)

      Application.put_env(:harness, :acceptance_signing, %{
        allowed_signers: Path.join(signing_dir, "allowed_signers"),
        principal: "landing-owner",
        namespace: "harness-landing"
      })

      System.put_env("HARNESS_SIGNING_DIR", signing_dir)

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

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs -> [] end
      )

      repo = git_repo!()
      worktrees = Harness.TestTmp.dir("drive-contract-worktrees")
      System.put_env("HARNESS_DRIVE_WORKTREES", worktrees)
      key = "drive-contract-#{System.unique_integer([:positive])}"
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

    test "a repository contract is provisioned before the run and a failing ready check refuses the submit",
         %{repo: repo, key: key} do
      File.write!(Path.join(repo, "harness.repo.yml"), "ready: test -f MISSING_ENV_MARKER\n")
      git!(repo, ["add", "."])

      git!(repo, [
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        "contract"
      ])

      assert {:error, errors} = Drive.submit(@task, repo: repo, agent: key)
      message = Enum.map_join(List.wrap(errors), " ", &to_string/1)
      assert message =~ "the ready check failed"
      assert message =~ "MISSING_ENV_MARKER"
      assert nothing_left!(repo, Harness.TestTmp.dir("drive-contract-worktrees"))
    end

    test "a passing contract proceeds to a queued run and the worktree is warm",
         %{repo: repo, key: key} do
      File.write!(Path.join(repo, "harness.repo.yml"), "ready: test -f lib/keep.txt\n")
      git!(repo, ["add", "."])

      git!(repo, [
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        "contract"
      ])

      # The repository's warm build dirs land in the checkout before anything runs.
      File.mkdir_p!(Path.join(repo, "_build/warm"))
      File.write!(Path.join(repo, "_build/warm/marker"), "warm\n")

      assert {:ok, %{run_id: _run_id, workspace_id: wid}} =
               Drive.submit(@task, repo: repo, agent: key)

      workspace = Ash.get!(Workspace, wid, actor: @owner)
      assert File.read!(Path.join(workspace.path, "_build/warm/marker")) == "warm\n"

      # The repository keeps its own `_build`; the copy never moves it.
      assert File.dir?(Path.join(repo, "_build"))
      assert File.read!(Path.join(repo, "_build/warm/marker")) == "warm\n"
    end

    test "a contract whose prepare changes an unignored file refuses with the change named",
         %{repo: repo, key: key} do
      File.write!(Path.join(repo, "harness.repo.yml"), "prepare: touch stray_artifact.txt\n")
      git!(repo, ["add", "."])

      git!(repo, [
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        "contract"
      ])

      assert {:error, errors} = Drive.submit(@task, repo: repo, agent: key)
      message = Enum.map_join(List.wrap(errors), " ", &to_string/1)
      assert message =~ "prepare changed files git does not ignore"
      assert message =~ "stray_artifact.txt"
    end

    test "a malformed contract refuses the submit and names the problem",
         %{repo: repo, key: key} do
      File.write!(Path.join(repo, "harness.repo.yml"), "timeout: nope\nready: \"true\"\n")
      git!(repo, ["add", "."])

      git!(repo, [
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        "contract"
      ])

      assert {:error, errors} = Drive.submit(@task, repo: repo, agent: key)
      message = Enum.map_join(List.wrap(errors), " ", &to_string/1)
      assert message =~ "timeout must be a whole number"
    end
  end

  describe "a task over staged data, with its setup, envelope and base" do
    setup do
      {:ok, _} = Application.ensure_all_started(:harness)

      # Landing to main is the owner's choice: the suites that land to main run
      # with the flag on, and its refusal has its own test. Landing to main is
      # signature-verified: the host's signing boundary is configured against
      # the suite's generated keypair (tests commit no keys), and accepted_run!
      # signs the way the owner signs on their machine.
      Application.put_env(:harness, :landing_to_main, true)

      signing_dir = Harness.TestTmp.dir("landing-signing")
      File.mkdir_p!(signing_dir)

      System.cmd(
        "ssh-keygen",
        [
          "-q",
          "-t",
          "ed25519",
          "-N",
          "",
          "-C",
          "landing-owner",
          "-f",
          Path.join(signing_dir, "owner_ed25519")
        ],
        stderr_to_stdout: true
      )

      File.write!(
        Path.join(signing_dir, "allowed_signers"),
        "landing-owner ssh-ed25519 " <>
          (Path.join(signing_dir, "owner_ed25519.pub")
           |> File.read!()
           |> String.split()
           |> Enum.at(1)) <> "\n"
      )

      File.chmod!(Path.join(signing_dir, "allowed_signers"), 0o400)
      File.chmod!(signing_dir, 0o500)

      Application.put_env(:harness, :acceptance_signing, %{
        allowed_signers: Path.join(signing_dir, "allowed_signers"),
        principal: "landing-owner",
        namespace: "harness-landing"
      })

      System.put_env("HARNESS_SIGNING_DIR", signing_dir)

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

      Application.put_env(:harness, Harness.Mission.DoneCondition,
        checks: fn _worktree, _specs -> [] end
      )

      repo = git_repo!()
      File.write!(Path.join(repo, ".gitignore"), "/data/\n")
      git!(repo, ["add", "."])

      git!(repo, [
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        "ignore data"
      ])

      scratch = Harness.TestTmp.dir("drive-data-src")
      data = Path.join(scratch, "slice")
      File.mkdir_p!(Path.join(data, "events"))
      File.write!(Path.join(data, "items.csv"), "id,qty\n1,2\n")
      File.write!(Path.join(data, "events/e.csv"), "case,activity\nA,create\n")
      {:ok, digest} = Harness.Drive.Data.digest(data)

      worktrees = Harness.TestTmp.dir("drive-worktrees")
      System.put_env("HARNESS_DRIVE_WORKTREES", worktrees)
      key = "drive-data-#{System.unique_integer([:positive])}"
      version = publish!(key)

      on_exit(fn ->
        System.delete_env("HARNESS_DRIVE_WORKTREES")
        Application.put_env(:harness, Harness.AgentRuntime, runtime)

        if done,
          do: Application.put_env(:harness, Harness.Mission.DoneCondition, done),
          else: Application.delete_env(:harness, Harness.Mission.DoneCondition)

        cleanup_repo_task(version.id)

        for dir <- [repo, scratch, worktrees] do
          System.cmd("chmod", ["-R", "u+w", dir], stderr_to_stdout: true)
          File.rm_rf!(dir)
        end
      end)

      %{repo: repo, key: key, worktrees: worktrees, data: data, digest: digest, scratch: scratch}
    end

    test "a task with data and no data given is refused, leaving nothing", %{
      repo: repo,
      key: key,
      worktrees: worktrees,
      digest: digest
    } do
      assert {:error, [msg]} = Drive.submit(data_task(digest), repo: repo, agent: key)
      assert msg =~ "data"
      assert msg =~ "not staged"
      nothing_left!(repo, worktrees)
    end

    test "data whose digest is not the task's is refused, leaving nothing", %{
      repo: repo,
      key: key,
      worktrees: worktrees,
      data: data
    } do
      other = "sha256:" <> String.duplicate("0", 64)

      assert {:error, [msg]} =
               Drive.submit(data_task(other), repo: repo, data: data, agent: key)

      assert msg =~ "digest"
      assert msg =~ other
      nothing_left!(repo, worktrees)
    end

    test "data git does not ignore is refused: its files would count as the run's changes", %{
      repo: repo,
      key: key,
      worktrees: worktrees,
      data: data,
      digest: digest
    } do
      task = String.replace(data_task(digest), "path: data/dev", "path: lib-data")
      assert {:error, [msg]} = Drive.submit(task, repo: repo, data: data, agent: key)
      assert msg =~ "ignored"
      nothing_left!(repo, worktrees)
    end

    test "data given to a task that declares none is refused", %{
      repo: repo,
      key: key,
      worktrees: worktrees,
      data: data
    } do
      assert {:error, [msg]} = Drive.submit(@task, repo: repo, data: data, agent: key)
      assert msg =~ "declares no data"
      nothing_left!(repo, worktrees)
    end

    test "a setup that fails, runs out of time or changes the repository is refused, leaving nothing",
         %{repo: repo, key: key, worktrees: worktrees, data: data, digest: digest} do
      for {setup, expect} <- [
            {"setup:\n  command: exit 3\n  timeout: 30", "exited 3"},
            {"setup:\n  command: sleep 5\n  timeout: 1", "timeout"},
            {"setup:\n  command: echo x > lib/stray.txt\n  timeout: 30", "lib/stray.txt"}
          ] do
        assert {:error, [msg]} =
                 Drive.submit(data_task(digest, setup), repo: repo, data: data, agent: key)

        assert msg =~ "setup", setup
        assert msg =~ expect, setup
        nothing_left!(repo, worktrees)
      end
    end

    test "a base the task names and submit contradicts is refused", %{
      repo: repo,
      key: key,
      worktrees: worktrees,
      data: data,
      digest: digest
    } do
      assert {:error, [msg]} =
               Drive.submit(data_task(digest, "base: main"),
                 repo: repo,
                 base: "HEAD~1",
                 data: data,
                 agent: key
               )

      assert msg =~ "base"
      nothing_left!(repo, worktrees)
    end

    test "a met task stages its data read-only, runs its setup, takes its envelope and base, and releases",
         %{repo: repo, key: key, data: data, digest: digest} do
      first = git!(repo, ["rev-parse", "HEAD~1"])

      extra = """
      setup:
        command: test -f data/dev/items.csv && mkdir -p _build && touch _build/landed
        timeout: 30
      envelope:
        max_tool_calls: 400
        deadline: 7200
      base: #{first}
      """

      # The first commit has no .gitignore: the base the task names is the one used.
      assert {:error, [msg]} =
               Drive.submit(data_task(digest, extra), repo: repo, data: data, agent: key)

      assert msg =~ "ignored"

      head = git!(repo, ["rev-parse", "HEAD"])
      File.write!(Path.join(repo, ".gitignore"), "/data/\n/_build/\n")
      git!(repo, ["add", "."])

      git!(repo, [
        "-c",
        "user.email=t@example.com",
        "-c",
        "user.name=t",
        "commit",
        "-q",
        "-m",
        "ignore build"
      ])

      base = git!(repo, ["rev-parse", "HEAD"])
      refute base == head
      task = data_task(digest, String.replace(extra, "base: " <> first, "base: main"))

      assert {:ok, %{run_id: run_id, workspace_id: wid, mission_id: mid}} =
               Drive.submit(task, repo: repo, data: data, agent: key)

      workspace = Ash.get!(Workspace, wid, actor: @owner)
      assert workspace.base == base
      staged = Path.join(workspace.path, "data/dev")
      assert File.read!(Path.join(staged, "items.csv")) == "id,qty\n1,2\n"
      # Root ignores file modes, so the write probe only holds for a non-root worker.
      uid = System.cmd("id", ["-u"]) |> elem(0) |> String.trim()

      if uid != "0" do
        assert {:error, _} = File.write(Path.join(staged, "items.csv"), "x")
      end

      assert File.exists?(Path.join(workspace.path, "_build/landed"))

      mission = Ash.get!(Harness.Execution.Mission, mid, actor: @owner)
      assert mission.max_tool_calls == 400
      assert mission.deadline == 7200
      assert Enum.any?(mission.criteria, &(&1["id"] =~ "AC-data"))

      # The data criterion's own command passes on the staged data, and fails once it changes.
      [command] =
        for c <- mission.criteria,
            %{"check" => "task-data", "command" => cmd} <- c["observe"],
            do: cmd

      assert {_, 0} = System.cmd("/bin/sh", ["-c", command], cd: workspace.path)
      System.cmd("chmod", ["-R", "u+w", staged])
      File.write!(Path.join(staged, "items.csv"), "id,qty\n1,9\n")
      assert {_, code} = System.cmd("/bin/sh", ["-c", command], cd: workspace.path)
      refute code == 0
      System.cmd("chmod", ["-R", "a-w", staged])

      # Nothing staged or set up counts as the run's change.
      assert {:ok, %{files: []}} = Drive.diff(run_id)

      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, run_id, actor: @owner)
      assert {:ok, %{status: :failed}} = Drive.decide(run_id, :reject, reason: "no")
      assert {:ok, %{branch_kept: false}} = Drive.release(run_id)
      refute File.exists?(workspace.path)
    end
  end

  test "blocked_on/2 maps every waiting reason to the closed set" do
    values = Drive.blocked_on_values()

    for {run, reading} <- [
          {%{status: :waiting, blocked_on: :review}, nil},
          {%{status: :waiting, blocked_on: :limit}, nil},
          {%{status: :waiting, blocked_on: :budget}, nil},
          {%{status: :waiting, blocked_on: :human}, nil},
          {%{status: :waiting, blocked_on: :needs_person}, nil},
          {%{status: :waiting, blocked_on: :tools}, nil},
          {%{status: :failed, error_code: "park_limit"}, nil},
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
    assert Drive.blocked_on(%{status: :waiting, blocked_on: :needs_person}, nil) == "stuck"
    assert Drive.blocked_on(%{status: :failed, error_code: "park_limit"}, nil) == "stuck"
    assert Drive.blocked_on(%{status: :failed, error_code: "dead_end"}, nil) == "stuck"
  end

  # -- fixtures --------------------------------------------------------------

  defp step_until(run_id, _done?, 0), do: flunk("never settled: #{inspect(Drive.status(run_id))}")

  defp step_until(run_id, done?, n) do
    {:ok, status} = Drive.status(run_id)

    if done?.(status) do
      status
    else
      Stepper.step(Run, run_id, actor: @owner)
      execute_ready(run_id)
      step_until(run_id, done?, n - 1)
    end
  end

  # The tool calls a step queued run here, as the executor would between two steps.
  defp execute_ready(run_id) do
    require Ash.Query

    Invocation
    |> Ash.Query.filter(run_id == ^run_id and status == :ready)
    |> Ash.read!(actor: @owner)
    |> Enum.each(&AshAgent.Invocation.Executor.execute(Invocation, &1.id, actor: @owner))
  end

  # Simulates a database owner tampering with a signed acceptance: when the
  # deployment guard is installed in the test database, the owner disables it
  # for this setup update and re-enables it afterwards. Landing must still
  # refuse the tampered row.
  defp tamper_acceptance_row!(sql, params) do
    trigger? =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT 1 FROM pg_trigger WHERE tgname = 'ash_harness_append_only_guard' " <>
          "AND tgrelid = 'drive_acceptances'::regclass",
        []
      ).rows != []

    if trigger? do
      Ecto.Adapters.SQL.query!(
        Repo,
        "ALTER TABLE drive_acceptances DISABLE TRIGGER ash_harness_append_only_guard",
        []
      )
    end

    try do
      Ecto.Adapters.SQL.query!(Repo, sql, params)
    after
      if trigger? do
        Ecto.Adapters.SQL.query!(
          Repo,
          "ALTER TABLE drive_acceptances ENABLE TRIGGER ash_harness_append_only_guard",
          []
        )
      end
    end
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

  defp data_task(digest, extra \\ "") do
    """
    ---
    title: Model the slice
    kind: ontology
    test: test -f lib/model.txt
    scope:
      - lib/**
    data:
      path: data/dev
      digest: #{digest}
    #{extra}
    ---
    Model the slice in data/dev.
    """
  end

  defp nothing_left!(repo, worktrees) do
    assert not File.dir?(worktrees) or File.ls!(worktrees) == []
    assert git!(repo, ["branch", "--list", "harness/*"]) == ""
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

  defp publish!(key, toolset \\ []) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: do the task.",
          model_profile: "default",
          toolset: toolset,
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
