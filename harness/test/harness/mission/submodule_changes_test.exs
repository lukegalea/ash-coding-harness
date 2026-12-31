# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Mission.SubmoduleChangesTest do
  use ExUnit.Case, async: false

  alias Harness.Drive
  alias Harness.Drive.{Checkout, Diff}
  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Execution.WorkspaceGit
  alias Harness.Mission.{Checks, DoneCondition, SubmoduleChanges, Workspace}
  alias Harness.Repo

  @owner Identity.owner_actor()

  setup do
    root = Harness.TestTmp.dir("submodule-changes")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "an untouched submodule in a linked worktree still passes", %{root: root} do
    {_repo, _src, base, wt} = repo_with_submodule_worktree!(root)
    File.write!(Path.join(wt, "a.txt"), "changed\n")

    assert {:ok, %{files: files, patch: patch}} = Diff.read(wt, base)
    assert Enum.map(files, & &1["path"]) == ["a.txt"]
    refute patch =~ "sub"

    changes = Checks.changes(wt, base)
    assert Enum.any?(changes, &(&1["path"] == "a.txt"))
    refute Enum.any?(changes, &(&1["path"] == "sub"))

    assert {:ok, sha} = Checkout.commit_all(wt, "change a", base)
    assert is_binary(sha) or is_nil(sha)
    assert File.dir?(Path.join(wt, "sub"))
  end

  test "an uninitialised submodule directory holding files is refused", %{root: root} do
    {_repo, _src, base, wt} = repo_with_submodule_worktree!(root)
    File.mkdir_p!(Path.join(wt, "sub"))
    File.write!(Path.join(wt, "sub/README.txt"), "not initialised\n")

    assert {:ok, [%{"path" => "sub"}]} = SubmoduleChanges.changed(wt, base)
    assert {:error, reason} = Checkout.commit_all(wt, "files in sub", base)
    assert reason =~ "changes to a submodule are not supported: sub"
  end

  test "a new submodule commit and a file change: diff and checks name both, commit refuses",
       %{root: root} do
    {_repo, src, base, wt} = repo_with_submodule_worktree!(root)
    File.write!(Path.join(wt, "a.txt"), "changed\n")
    populate_submodule!(wt, src)
    advance_submodule!(Path.join(wt, "sub"))

    assert {:ok, %{files: files, patch: patch}} = Diff.read(wt, base)
    paths = Enum.map(files, & &1["path"])
    assert "a.txt" in paths
    assert "sub" in paths
    assert patch =~ "changes to a submodule are not supported: sub"

    changes = Checks.changes(wt, base)
    paths = Enum.map(changes, & &1["path"])
    assert "a.txt" in paths
    assert "sub" in paths

    assert {:error, reason} = Checkout.commit_all(wt, "change a and sub", base)
    assert reason =~ "changes to a submodule are not supported: sub"
  end

  test "only a new submodule commit: diff names it and commit refuses", %{root: root} do
    {_repo, src, base, wt} = repo_with_submodule_worktree!(root)
    populate_submodule!(wt, src)
    advance_submodule!(Path.join(wt, "sub"))

    assert {:ok, %{files: files, patch: patch}} = Diff.read(wt, base)
    assert "sub" in Enum.map(files, & &1["path"])
    assert patch =~ "changes to a submodule are not supported: sub"

    assert {:error, reason} = Checkout.commit_all(wt, "only sub", base)
    assert reason =~ "changes to a submodule are not supported: sub"
  end

  test "a deleted submodule: diff names it and commit refuses", %{root: root} do
    {_repo, _src, base, wt} = repo_with_submodule_worktree!(root)
    File.rm_rf!(Path.join(wt, "sub"))

    assert {:ok, %{files: files, patch: patch}} = Diff.read(wt, base)
    assert Enum.find(files, &(&1["path"] == "sub"))["op"] == "delete"
    assert patch =~ "changes to a submodule are not supported: sub"

    assert {:error, reason} = Checkout.commit_all(wt, "delete sub", base)
    assert reason =~ "changes to a submodule are not supported: sub"
  end

  test "a submodule replaced by a file: diff names it and commit refuses", %{root: root} do
    {_repo, _src, base, wt} = repo_with_submodule_worktree!(root)
    File.rm_rf!(Path.join(wt, "sub"))
    File.write!(Path.join(wt, "sub"), "not a repository\n")

    assert {:ok, %{files: files, patch: patch}} = Diff.read(wt, base)
    assert "sub" in Enum.map(files, & &1["path"])
    assert patch =~ "changes to a submodule are not supported: sub"

    assert {:error, reason} = Checkout.commit_all(wt, "replace sub", base)
    assert reason =~ "changes to a submodule are not supported: sub"
  end

  test "a new nested repository in a base with no gitlinks is refused by name",
       %{root: root} do
    {_repo, base, wt} = plain_worktree!(root)
    nested = Path.join(wt, "nested")
    File.mkdir_p!(nested)
    git!(nested, ["init", "-q", "-b", "main"])
    File.write!(Path.join(nested, "code.ex"), "defmodule Nested do\nend\n")
    git!(nested, ["add", "code.ex"])
    git!(nested, ["commit", "-qm", "nested"])

    assert {:ok, [%{"path" => "nested"}]} = SubmoduleChanges.changed(wt, base)
    assert {:ok, %{files: files, patch: patch}} = Diff.read(wt, base)
    assert "nested" in Enum.map(files, & &1["path"])
    assert patch =~ "changes to a submodule are not supported: nested"
    assert Enum.any?(Checks.changes(wt, base), &(&1["path"] == "nested"))

    assert {:error, reason} = Checkout.commit_all(wt, "add nested", base)
    assert reason =~ "changes to a submodule are not supported: nested"
  end

  test "a nested repository with no commits yet is refused by name", %{root: root} do
    {_repo, base, wt} = plain_worktree!(root)
    nested = Path.join(wt, "nested")
    File.mkdir_p!(nested)
    git!(nested, ["init", "-q", "-b", "main"])
    File.write!(Path.join(nested, "code.ex"), "defmodule Nested do\nend\n")

    assert {:ok, [%{"path" => "nested"}]} = SubmoduleChanges.changed(wt, base)
    assert {:ok, %{files: files, patch: patch}} = Diff.read(wt, base)
    assert "nested" in Enum.map(files, & &1["path"])
    assert patch =~ "changes to a submodule are not supported: nested"

    assert {:error, reason} = Checkout.commit_all(wt, "add uncommitted nested", base)
    assert reason =~ "changes to a submodule are not supported: nested"
  end

  test "DoneCondition marks a nested repository change not_met with its path", %{root: root} do
    {_repo, base, wt} = plain_worktree!(root)
    nested = Path.join(wt, "nested")
    File.mkdir_p!(nested)
    git!(nested, ["init", "-q", "-b", "main"])
    File.write!(Path.join(nested, "code.ex"), "defmodule Nested do\nend\n")
    git!(nested, ["add", "code.ex"])
    git!(nested, ["commit", "-qm", "nested"])

    workspace = workspace!(wt, base)
    mission = %{criteria: [], goal_item: nil, criteria_lock: "lock"}
    run = %{subject_type: "Harness.Mission.Workspace", subject_id: workspace.id}

    assert {:ok, verdict} = DoneCondition.check(run, mission, %{}, [])
    assert verdict["verdict"] == "not_met"

    assert Enum.any?(
             verdict["criteria"],
             &(&1["id"] == "submodule" and &1["verdict"] == "not_met")
           )

    reason = Enum.find(verdict["criteria"], &(&1["id"] == "submodule"))["reasons"] |> hd()
    assert reason =~ "changes to a submodule are not supported: nested"
  end

  test "Drive.decide(:accept) refuses a nested repository change", %{root: root} do
    {_repo, base, wt} = plain_worktree!(root)
    nested = Path.join(wt, "nested")
    File.mkdir_p!(nested)
    git!(nested, ["init", "-q", "-b", "main"])
    File.write!(Path.join(nested, "code.ex"), "defmodule Nested do\nend\n")
    git!(nested, ["add", "code.ex"])
    git!(nested, ["commit", "-qm", "nested"])

    workspace = workspace!(wt, base)
    key = "decide-sub-" <> Integer.to_string(System.unique_integer([:positive]))
    version = publish_agent!(key)

    on_exit(fn ->
      Ecto.Adapters.SQL.query(Repo, "DELETE FROM runs WHERE subject_id = $1", [
        Ecto.UUID.dump!(workspace.id)
      ])
    end)

    assert {:ok, run} =
             Ash.create(
               Run,
               %{
                 agent: key,
                 run_key: "run-" <> key,
                 input: "inspect",
                 subject_type: "Harness.Mission.Workspace",
                 subject_id: workspace.id
               },
               action: :start,
               actor: @owner
             )

    assert {:ok, %{digest: digest}} = Drive.diff(run.id)

    assert {:error, {:submodule_changes, reason}} =
             Drive.decide(run.id, :accept, digest: digest, actor: @owner)

    assert reason =~ "changes to a submodule are not supported: nested"
    _ = version
  end

  test "the refusal message names every changed path", %{root: root} do
    {_repo, src, base, wt} = repo_with_submodule_worktree!(root)
    populate_submodule!(wt, src)
    advance_submodule!(Path.join(wt, "sub"))
    {:ok, changes} = SubmoduleChanges.changed(wt, base)
    assert SubmoduleChanges.message(changes) == "changes to a submodule are not supported: sub"
  end

  defp repo_with_submodule_worktree!(root) do
    repo = Path.join(root, "repo")
    src = Path.join(root, "subsrc")
    File.mkdir_p!(repo)
    File.mkdir_p!(src)

    git!(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ["add", "a.txt"])
    git!(repo, ["commit", "-qm", "base"])

    git!(src, ["init", "-q", "-b", "main"])
    File.write!(Path.join(src, "file.txt"), "sub\n")
    git!(src, ["add", "file.txt"])
    git!(src, ["commit", "-qm", "sub base"])
    sha = git!(src, ["rev-parse", "HEAD"])

    git!(repo, ["update-index", "--add", "--cacheinfo", "160000,#{sha},sub"])
    git!(repo, ["commit", "-qm", "add submodule"])
    base = git!(repo, ["rev-parse", "HEAD"])

    wt = Path.join(root, "wt")
    git!(repo, ["worktree", "add", "-q", "-b", "work", wt, base])
    WorkspaceGit.remember(wt)
    {repo, src, base, wt}
  end

  defp plain_worktree!(root) do
    repo = Path.join(root, "plain-repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q", "-b", "main"])
    File.write!(Path.join(repo, "a.txt"), "one\n")
    git!(repo, ["add", "a.txt"])
    git!(repo, ["commit", "-qm", "base"])
    base = git!(repo, ["rev-parse", "HEAD"])

    wt = Path.join(root, "wt")
    git!(repo, ["worktree", "add", "-q", "-b", "work", wt, base])
    WorkspaceGit.remember(wt)
    {repo, base, wt}
  end

  defp populate_submodule!(wt, src) do
    sub = Path.join(wt, "sub")
    File.rm_rf!(sub)
    {_, 0} = System.cmd("git", ["clone", "-q", src, sub], stderr_to_stdout: true)
  end

  defp advance_submodule!(sub) do
    git!(sub, [
      "-c",
      "user.name=t",
      "-c",
      "user.email=t@example.com",
      "commit",
      "-q",
      "--allow-empty",
      "-m",
      "next"
    ])
  end

  defp workspace!(wt, base) do
    {:ok, workspace} =
      Ash.create(Workspace, %{path: wt, base: base}, action: :provision, actor: @owner)

    on_exit(fn ->
      Ecto.Adapters.SQL.query(Repo, "DELETE FROM workspaces WHERE id = $1", [
        Ecto.UUID.dump!(workspace.id)
      ])
    end)

    workspace
  end

  defp publish_agent!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: inspect.",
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

    on_exit(fn ->
      Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
        Ecto.UUID.dump!(published.id)
      ])
    end)

    published
  end

  defp git!(dir, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com" | args],
        stderr_to_stdout: true
      )

    String.trim(out)
  end
end
