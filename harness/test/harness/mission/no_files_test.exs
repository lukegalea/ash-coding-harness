defmodule Harness.Drive.NoFilesTest do
  @moduledoc """
  A file-changing task with no files changed goes to review and cannot be accepted;
  mode changes and deletions are changes; read-only investigations and existing
  signatures keep their behaviour. SYNTHETIC rows only.
  """
  use ExUnit.Case, async: false
  import ExUnit.CaptureIO

  alias AshAgent.Run.Stepper
  alias Harness.Drive
  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Mission.{Catalogue, Delegation, DoneCondition, Workspace}
  alias Harness.Repo
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()

  @task """
  ---
  title: Create a greeting
  test: test -f lib/greeting.txt
  scope:
    - lib/**
  ---
  Create lib/greeting.txt saying hello.
  """

  @refactor_task """
  ---
  title: Refactor the note
  test: test -f lib/keep.txt
  scope:
    - lib/**
  check_already_passes: refactoring: reorganise without changing behaviour
  ---
  Refactor lib/keep.txt.
  """

  @mode_task """
  ---
  title: Make keep executable
  test: test -x lib/keep.txt
  scope:
    - lib/**
  ---
  Make lib/keep.txt executable.
  """

  @delete_task """
  ---
  title: Remove keep
  test: test ! -f lib/keep.txt
  scope:
    - lib/**
  ---
  Remove lib/keep.txt.
  """

  @question """
  ---
  read_only: true
  title: What is kept?
  ---
  What is in lib/keep.txt?
  """

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)

    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    repo = git_repo!()
    worktrees = Harness.TestTmp.dir("no-files-worktrees")
    System.put_env("HARNESS_DRIVE_WORKTREES", worktrees)
    key = "no-files-#{System.unique_integer([:positive])}"
    version = publish!(key)

    on_exit(fn ->
      System.delete_env("HARNESS_DRIVE_WORKTREES")
      Application.put_env(:harness, Harness.AgentRuntime, runtime)
      cleanup(version.id)
      File.rm_rf!(repo)
      File.rm_rf!(worktrees)
    end)

    %{repo: repo, key: key, worktrees: worktrees}
  end

  test "a non-read-only run with an empty diff waits for review and cannot be accepted", %{
    repo: repo,
    key: key
  } do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
    {:ok, %{run_id: run_id}} = Drive.submit(@refactor_task, repo: repo, agent: key)

    assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)

    assert {:ok, %{status: :waiting, blocked_on: "review"}} = Drive.status(run_id)

    assert {:ok, %{verdict: "review", reasons: reasons, criteria: criteria}} =
             Drive.verdict(run_id)

    assert "no files changed" in reasons
    assert Enum.any?(criteria, &(&1.id == "no-files" and "no files changed" in &1.reasons))
    assert {:ok, %{files: [], digest: digest}} = Drive.diff(run_id)

    assert {:error, {:no_files_changed, message}} =
             Drive.decide(run_id, :accept, digest: digest, actor: @owner)

    assert message =~ "no files changed"
    assert message =~ "read_only: true"

    stdout =
      capture_io(fn ->
        assert_raise Mix.Error, ~r/no_files_changed/, fn ->
          Mix.Tasks.Harness.Acceptance.run(["text", run_id])
        end
      end)

    assert stdout == ""

    # Reject and repair still work on an empty change.
    assert {:ok, %{status: :failed, decision: :reject}} =
             Drive.decide(run_id, :reject, reason: "nothing changed", actor: @owner)
  end

  test "repair of an empty change still works", %{repo: repo, key: key} do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done.", "SYNTHETIC: again."])
    {:ok, %{run_id: run_id}} = Drive.submit(@refactor_task, repo: repo, agent: key)
    assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)

    assert {:ok, %{status: :queued, decision: :repair}} =
             Drive.decide(run_id, :repair, note: "please change a file", actor: @owner)
  end

  test "a diff with only a mode change is a change and is accepted", %{repo: repo, key: key} do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

    assert {:ok, %{run_id: run_id, workspace_id: wid}} =
             Drive.submit(@mode_task, repo: repo, agent: key)

    workspace = Ash.get!(Workspace, wid, actor: @owner)
    File.chmod!(Path.join(workspace.path, "lib/keep.txt"), 0o755)

    assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)

    assert {:ok, %{verdict: "met", criteria: criteria}} = Drive.verdict(run_id)
    refute Enum.any?(criteria, &(&1.id == "no-files"))

    assert {:ok, %{files: [%{"path" => "lib/keep.txt"}], digest: digest}} = Drive.diff(run_id)

    assert {:ok, %{status: :completed, decision: :accept}} =
             Drive.decide(run_id, :accept, digest: digest, actor: @owner)
  end

  test "a diff with only a deletion is a change and is accepted", %{repo: repo, key: key} do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

    assert {:ok, %{run_id: run_id, workspace_id: wid}} =
             Drive.submit(@delete_task, repo: repo, agent: key)

    workspace = Ash.get!(Workspace, wid, actor: @owner)
    File.rm!(Path.join(workspace.path, "lib/keep.txt"))

    assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)

    assert {:ok, %{verdict: "met", criteria: criteria}} = Drive.verdict(run_id)
    refute Enum.any?(criteria, &(&1.id == "no-files"))

    assert {:ok, %{files: [%{"path" => "lib/keep.txt", "op" => "delete"}], digest: digest}} =
             Drive.diff(run_id)

    assert {:ok, %{status: :completed, decision: :accept}} =
             Drive.decide(run_id, :accept, digest: digest, actor: @owner)
  end

  test "edits made and then reverted leave an empty diff and wait for review", %{
    repo: repo,
    key: key
  } do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

    {:ok, %{run_id: run_id, workspace_id: wid}} =
      Drive.submit(@refactor_task, repo: repo, agent: key)

    workspace = Ash.get!(Workspace, wid, actor: @owner)
    path = Path.join(workspace.path, "lib/greeting.txt")
    File.write!(path, "hello\n")
    File.rm!(path)

    assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)

    assert {:ok, %{verdict: "review", reasons: reasons}} = Drive.verdict(run_id)
    assert "no files changed" in reasons
    assert {:ok, %{files: [], digest: digest}} = Drive.diff(run_id)

    assert {:error, {:no_files_changed, _}} =
             Drive.decide(run_id, :accept, digest: digest, actor: @owner)
  end

  test "a missing or unreadable diff is not empty and is not acceptable", %{
    repo: repo,
    key: key
  } do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

    assert {:ok, %{run_id: run_id, workspace_id: wid}} =
             Drive.submit(@refactor_task, repo: repo, agent: key)

    workspace = Ash.get!(Workspace, wid, actor: @owner)

    digest =
      case Drive.diff(run_id) do
        {:ok, %{digest: digest}} -> digest
        _ -> "0"
      end

    File.rm_rf!(workspace.path)

    assert {:error, _unreadable} = Drive.diff(run_id)
    assert {:ok, _first} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, _second} = Stepper.step(Run, run_id, actor: @owner)

    assert {:error, error} =
             Drive.decide(run_id, :accept, digest: digest, actor: @owner)

    refute match?({:no_files_changed, _}, error)

    assert {:ok, verdict} = Drive.verdict(run_id)
    refute verdict.verdict == "review" and "no files changed" in verdict.reasons
  end

  test "not_met with an empty diff keeps its repair turn while repairs remain", %{
    repo: repo,
    key: key
  } do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done.", "SYNTHETIC: done."])
    {:ok, %{run_id: run_id}} = Drive.submit(@task, repo: repo, agent: key)

    assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)

    assert {:ok, %{verdict: "not_met", criteria: criteria}} = Drive.verdict(run_id)

    assert Enum.any?(
             criteria,
             &(&1.id == "no-files" and &1.verdict == "not_met" and
                 "no files changed" in &1.reasons)
           )
  end

  test "a non-empty diff list with equal trees is refused at accept", %{
    repo: repo,
    key: key
  } do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

    {:ok, %{run_id: run_id, workspace_id: wid}} =
      Drive.submit(@refactor_task, repo: repo, agent: key)

    workspace = Ash.get!(Workspace, wid, actor: @owner)
    assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, :waiting} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, %{verdict: "review", reasons: reasons}} = Drive.verdict(run_id)
    assert "no files changed" in reasons

    {_out, 0} =
      System.cmd("git", [
        "-C",
        workspace.path,
        "config",
        "--local",
        "core.excludesFile",
        Path.join(System.tmp_dir!(), "no-files-ignore")
      ])

    assert {:ok, diff} = Drive.diff(run_id)
    assert diff.tree == diff.base_tree
    assert Enum.any?(diff.files, &String.starts_with?(&1["path"], ".git/tampered"))

    assert {:error, {:tampered, _}} =
             Drive.decide(run_id, :accept, digest: diff.digest, actor: @owner)
  end

  test "the done-condition measures an empty diff by trees, not by the row list", %{
    repo: repo,
    key: key
  } do
    {:ok, %{workspace_id: wid}} = Drive.submit(@refactor_task, repo: repo, agent: key)

    workspace = Ash.get!(Workspace, wid, actor: @owner)

    {_out, 0} =
      System.cmd("git", [
        "-C",
        workspace.path,
        "config",
        "--local",
        "core.excludesFile",
        Path.join(System.tmp_dir!(), "no-files-ignore")
      ])

    assert {:ok, diff} = Harness.Drive.Diff.read(workspace.path, workspace.base)
    assert diff.files != []
    assert diff.tree == diff.base_tree

    mission = %{criteria: [], goal_item: nil, criteria_lock: "lock"}
    run = %{subject_type: "Harness.Mission.Workspace", subject_id: wid}

    assert {:ok, verdict} = DoneCondition.check(run, mission, %{}, [])
    assert verdict["verdict"] == "review"
    assert "no files changed" in (verdict["reasons"] || [])
  end

  test "a child run whose mission cannot be read is refused", %{repo: repo, key: key} do
    {:ok, %{run_id: parent_id, workspace_id: wid}} =
      Drive.submit(@refactor_task, repo: repo, agent: key)

    assert {:ok, %{digest: digest}} = Drive.diff(parent_id)

    {:ok, child} =
      Ash.create(
        Run,
        %{
          agent: key,
          input: "SYNTHETIC: child",
          subject_type: "Harness.Mission.Workspace",
          subject_id: wid
        },
        action: :start,
        actor: @owner
      )

    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE runs SET root_run_id = $1 WHERE id = $2",
      [Ecto.UUID.dump!(Ecto.UUID.generate()), Ecto.UUID.dump!(child.id)]
    )

    assert {:error, {:no_files_changed, _}} =
             Drive.decide(child.id, :accept, digest: digest, actor: @owner)
  end

  test "a read-only item split into children carries the read-only mark to every child" do
    parent = %{
      criteria: [
        %{
          "id" => "t1-question/AC-answer",
          "version" => 1,
          "wording" => "The answer names the file.",
          "observe" => [%{"type" => "locator", "expected" => ["keep.txt"]}]
        },
        %{
          "id" => "t1-question/AC-read-only",
          "version" => 1,
          "wording" => "No file changed: the task is a question.",
          "observe" => [%{"type" => "footprint", "max_files" => 0}]
        }
      ]
    }

    {:ok, child} = Delegation.child_item(parent, ["t1-question/AC-answer"], 2, 0)
    assert Catalogue.read_only_mission?(child)
    assert Enum.any?(child.criteria, &Catalogue.read_only_criterion?/1)
  end

  test "a read-only investigation is unchanged: it completes met and can be accepted empty", %{
    repo: repo,
    key: key
  } do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
    {:ok, %{run_id: run_id, workspace_id: wid}} = Drive.submit(@question, repo: repo, agent: key)

    assert {:ok, :queued} = Stepper.step(Run, run_id, actor: @owner)
    assert {:ok, :completed} = Stepper.step(Run, run_id, actor: @owner)

    assert {:ok, %{verdict: "met", criteria: criteria}} = Drive.verdict(run_id)
    refute Enum.any?(criteria, &(&1.id == "no-files"))
    assert {:ok, %{files: [], digest: digest}} = Drive.diff(run_id)

    assert {:ok, %{status: :completed, decision: :accept}} =
             Drive.decide(run_id, :accept, digest: digest, actor: @owner)

    workspace = Ash.get!(Workspace, wid, actor: @owner)
    {_, 0} = System.cmd("git", ["-C", repo, "branch", "side", workspace.base])

    assert {:error, reason} = Drive.land(run_id, task: @question, base_branch: "side")
    assert reason =~ "no files changed"
  end

  test "a child run with an empty diff resolves its root mission and is refused", %{
    repo: repo,
    key: key
  } do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])

    {:ok, %{run_id: parent_id, workspace_id: wid}} =
      Drive.submit(@refactor_task, repo: repo, agent: key)

    assert {:ok, :queued} = Stepper.step(Run, parent_id, actor: @owner)
    assert {:ok, :waiting} = Stepper.step(Run, parent_id, actor: @owner)
    assert {:ok, %{digest: digest}} = Drive.diff(parent_id)

    {:ok, child} =
      Ash.create(
        Run,
        %{
          agent: key,
          input: "SYNTHETIC: child",
          subject_type: "Harness.Mission.Workspace",
          subject_id: wid
        },
        action: :start,
        actor: @owner
      )

    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE runs SET parent_run_id = $1, root_run_id = $1 WHERE id = $2",
      [Ecto.UUID.dump!(parent_id), Ecto.UUID.dump!(child.id)]
    )

    assert {:error, {:no_files_changed, _}} =
             Drive.decide(child.id, :accept, digest: digest, actor: @owner)
  end

  defp git_repo! do
    dir = Harness.TestTmp.dir("no-files-repo")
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

  defp cleanup(version_id) do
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
end
