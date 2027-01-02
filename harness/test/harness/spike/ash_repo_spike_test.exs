# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Spike.AshRepoTest do
  @moduledoc """
  Spike tests for `Harness.Spike.Repo`: one scripted run through the named operations
  (open, accept, rebase/land, promote-as-PR), and the 2026-12-29 landing-review
  reproductions 1, 2 and 4 reached through those operations rather than only through
  `Drive.land/2`.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Run.Stepper
  alias Harness.Drive
  alias Harness.Drive.AcceptanceSignature
  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Mission.Workspace
  alias Harness.Repo, as: EctoRepo
  alias Harness.Spike.Repo, as: SpikeRepo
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

  @declaration_gate "test -f lib/greeting.txt"
  @gate_writes_on_base "test -f lib/greeting.txt || { echo generated > lib/greeting.txt; exit 1; }"

  describe "ash_repo spike" do
    setup do
      {:ok, _} = Application.ensure_all_started(:harness)

      prior_global = System.get_env("GIT_CONFIG_GLOBAL")
      prior_system = System.get_env("GIT_CONFIG_SYSTEM")
      System.put_env("GIT_CONFIG_GLOBAL", "/dev/null")
      System.put_env("GIT_CONFIG_SYSTEM", "/dev/null")

      old_landing = Application.get_env(:harness, :landing_to_main)
      old_signing = Application.get_env(:harness, :acceptance_signing)
      old_signing_dir = System.get_env("HARNESS_SIGNING_DIR")
      old_worktrees = System.get_env("HARNESS_DRIVE_WORKTREES")

      Application.put_env(:harness, :landing_to_main, true)
      signing_dir = Harness.TestTmp.dir("spike-signing")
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
          "spike-owner",
          "-f",
          Path.join(signing_dir, "owner_ed25519")
        ],
        stderr_to_stdout: true
      )

      File.write!(
        Path.join(signing_dir, "allowed_signers"),
        "spike-owner ssh-ed25519 " <>
          (Path.join(signing_dir, "owner_ed25519.pub")
           |> File.read!()
           |> String.split()
           |> Enum.at(1)) <> "\n"
      )

      File.chmod!(Path.join(signing_dir, "allowed_signers"), 0o400)
      File.chmod!(signing_dir, 0o500)

      Application.put_env(:harness, :acceptance_signing, %{
        allowed_signers: Path.join(signing_dir, "allowed_signers"),
        principal: "spike-owner",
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

      repo = spike_repo!(@declaration_gate)
      worktrees = Harness.TestTmp.dir("spike-worktrees")
      System.put_env("HARNESS_DRIVE_WORKTREES", worktrees)
      key = "spike-repo-#{System.unique_integer([:positive])}"
      version = publish!(key)

      on_exit(fn ->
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

        if old_landing,
          do: Application.put_env(:harness, :landing_to_main, old_landing),
          else: Application.delete_env(:harness, :landing_to_main)

        if old_signing,
          do: Application.put_env(:harness, :acceptance_signing, old_signing),
          else: Application.delete_env(:harness, :acceptance_signing)

        if old_signing_dir,
          do: System.put_env("HARNESS_SIGNING_DIR", old_signing_dir),
          else: System.delete_env("HARNESS_SIGNING_DIR")

        if old_worktrees,
          do: System.put_env("HARNESS_DRIVE_WORKTREES", old_worktrees),
          else: System.delete_env("HARNESS_DRIVE_WORKTREES")

        case cleanup_repo_task(version.id) do
          {:ok, run_ids, ws_ids} -> assert_clean!(version.id, run_ids, ws_ids)
          {:guarded, _run_ids, _ws_ids} -> :ok
        end

        File.rm_rf!(repo)
        File.rm_rf!(worktrees)
        File.chmod(signing_dir, 0o700)
        File.rm_rf!(signing_dir)
      end)

      %{repo: repo, key: key, worktrees: worktrees}
    end

    test "declaration is read from a real checkout and a mismatched task gate is refused", %{
      repo: repo,
      key: key
    } do
      assert {:ok, %SpikeRepo{} = declared} = SpikeRepo.load(repo)
      assert declared.provider == "github"
      assert declared.org == "lukegalea"
      assert declared.repository == "task-repo"
      assert declared.default_branch == "main"
      assert declared.gate == @declaration_gate
      assert %{ready: "test -f lib/keep.txt"} = declared.contract

      other =
        String.replace(@task, "test: test -f lib/greeting.txt", "test: test -f lib/nope.txt")

      assert {:error, reason} = SpikeRepo.open_change(declared, other, agent: key, key: key)
      assert reason =~ "must match the repository gate"
    end

    test "one scripted change goes open -> work -> accept -> rebase/land -> promote-as-PR, never merge",
         %{repo: repo, key: key} do
      assert {:ok, declared} = SpikeRepo.load(repo)
      ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
      assert {:ok, change} = SpikeRepo.open_change(declared, @task, agent: key, key: key)

      File.mkdir_p!(Path.join(change.path, "lib"))
      File.write!(Path.join(change.path, "lib/greeting.txt"), "hello\n")
      assert {:ok, %{"exit" => 0}} = SpikeRepo.gate_run(declared, change.path)

      assert {:ok, :queued} = Stepper.step(Run, change.run_id, actor: @owner)
      assert {:ok, _} = Stepper.step(Run, change.run_id, actor: @owner)
      assert {:ok, %{digest: digest}} = Drive.diff(change.run_id)

      sig = sign!(change.run_id, digest)

      assert {:ok, %{accepted_digest: ^digest} = change} =
               SpikeRepo.accept_change(change, digest: digest, signature: sig)

      assert {:error, "promote requires a landed change"} =
               SpikeRepo.promote(declared, change, forge: fn _ -> {:ok, %{}} end)

      before_land = git!(repo, ["rev-parse", "main"])

      assert {:error, side_reason} =
               SpikeRepo.change_rebase(declared, change, base_branch: "side")

      assert side_reason =~ "declared default branch"
      assert git!(repo, ["rev-parse", "main"]) == before_land

      changed_provider = %{declared | provider: "forgejo"}

      assert {:error, "the change belongs to another repository declaration"} =
               SpikeRepo.change_rebase(changed_provider, change)

      assert {:ok, %SpikeRepo.Landing{} = landing} = SpikeRepo.change_rebase(declared, change)
      assert landing.branch == "main"
      assert landing.commit == git!(repo, ["rev-parse", "main"])
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
      assert landing.receipt.gate == "ran"
      assert landing.receipt.base_gate == "red"
      refute File.dir?(change.path)

      missing = %{declared | provider: nil}

      assert {:error, "the repository declaration is missing a required field"} =
               SpikeRepo.promote(missing, %{landing | change: %{landing.change | repo: missing}},
                 forge: fn _ -> flunk("forge must not be called") end
               )

      for {field, value} <- [
            {:checkout, Path.join(declared.checkout, "other")},
            {:provider, "forgejo"},
            {:org, "other-org"},
            {:repository, "other-repo"},
            {:default_branch, "release"}
          ] do
        other = Map.put(declared, field, value)

        assert {:error, "the landing belongs to another repository declaration"} =
                 SpikeRepo.promote(other, landing,
                   forge: fn _ -> flunk("forge must not be called") end
                 )
      end

      assert {:error, branch_reason} =
               SpikeRepo.promote(declared, %{landing | branch: "side"},
                 forge: fn _ -> flunk("forge must not be called") end
               )

      assert branch_reason =~ "declared default branch"

      set_landing_branch!(change.run_id, "side")

      assert {:error, receipt_reason} =
               SpikeRepo.promote(declared, landing,
                 forge: fn _ -> flunk("forge must not be called") end
               )

      assert receipt_reason =~ "declared default branch"

      set_landing_branch!(change.run_id, "main")

      test_pid = self()

      forge = fn request ->
        send(test_pid, {:forge, request})
        {:ok, %{number: 7, url: "https://example.invalid/pull/7"}}
      end

      assert {:ok, %{request: request, response: %{number: 7}, merged: false}} =
               SpikeRepo.promote(declared, landing, forge: forge)

      assert request.provider == "github"
      assert request.repository == "lukegalea/task-repo"
      assert request.base == "main"
      assert request.source_branch == "main"
      assert request.head != request.base
      assert request.commit == landing.commit
      assert request.run_id == change.run_id
      assert request.merge == false
      assert request.body =~ change.run_id
      assert request.body =~ landing.commit
      assert_received {:forge, ^request}

      assert {:error, reason} = SpikeRepo.promote(declared, landing)
      assert reason =~ "requires a forge sink"
    end

    test "finding 1: a base gate that leaves a file strands nothing through change.rebase", %{
      repo: repo,
      key: key
    } do
      set_gate!(repo, @gate_writes_on_base)
      assert {:ok, declared} = SpikeRepo.load(repo)
      task = task_with_gate(@gate_writes_on_base)
      change = open_accepted!(declared, repo, key, task)
      before = git!(repo, ["rev-parse", "main"])

      assert {:ok, %SpikeRepo.Landing{receipt: receipt} = landing} =
               SpikeRepo.change_rebase(declared, change)

      assert receipt.gate == "ran"
      assert receipt.base_gate == "red"
      assert git!(repo, ["rev-parse", "main"]) == landing.commit
      assert git!(repo, ["rev-parse", "main"]) != before
      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
      refute git!(repo, ["worktree", "list"]) =~ "land-gate-"
      refute File.dir?(change.path)
    end

    test "finding 2: the owner's clean checkout of main is not stale after change.rebase", %{
      repo: repo,
      key: key
    } do
      assert {:ok, declared} = SpikeRepo.load(repo)
      change = open_accepted!(declared, repo, key, @task)

      assert {:ok, %SpikeRepo.Landing{} = landing} = SpikeRepo.change_rebase(declared, change)
      assert git!(repo, ["rev-parse", "main"]) == landing.commit
      assert git!(repo, ["rev-parse", "HEAD"]) == landing.commit
      assert git!(repo, ["status", "--porcelain"]) == ""

      File.write!(Path.join(repo, "lib/keep.txt"), "owner edit after landing\n")

      git!(repo, [
        "-c",
        "user.name=owner",
        "-c",
        "user.email=owner@example.invalid",
        "commit",
        "-qam",
        "owner's next change"
      ])

      assert git!(repo, ["show", "main:lib/greeting.txt"]) == "hello"
      assert git!(repo, ["show", "main:lib/keep.txt"]) == "owner edit after landing"
    end

    test "finding 4: a commit after acceptance does not land through change.rebase", %{
      repo: repo,
      key: key
    } do
      assert {:ok, declared} = SpikeRepo.load(repo)
      change = open_accepted!(declared, repo, key, @task)
      before = git!(repo, ["rev-parse", "main"])

      File.write!(Path.join(change.path, "lib/evil.txt"), "never reviewed\n")
      git!(change.path, ["add", "-A"])

      git!(change.path, [
        "-c",
        "user.name=agent",
        "-c",
        "user.email=agent@example.invalid",
        "commit",
        "-qm",
        "unreviewed commit"
      ])

      assert {:error, reason} = SpikeRepo.change_rebase(declared, change)
      assert reason =~ "accepted digest no longer matches"
      assert git!(repo, ["rev-parse", "main"]) == before
      refute String.contains?(git!(repo, ["ls-tree", "--name-only", "main"]), "evil")
      assert File.dir?(change.path)
    end
  end

  # --- helpers ----------------------------------------------------------------------------

  defp open_accepted!(declared, repo, key, task) do
    ScriptedModel.script!(["SYNTHETIC: done.", "SYNTHETIC: done."])
    assert {:ok, change} = SpikeRepo.open_change(declared, task, agent: key, key: key)

    File.mkdir_p!(Path.join(change.path, "lib"))
    File.write!(Path.join(change.path, "lib/greeting.txt"), "hello\n")

    assert {:ok, :queued} = Stepper.step(Run, change.run_id, actor: @owner)
    assert {:ok, _} = Stepper.step(Run, change.run_id, actor: @owner)
    assert {:ok, %{digest: digest}} = Drive.diff(change.run_id)
    sig = sign!(change.run_id, digest)

    assert {:ok, change} = SpikeRepo.accept_change(change, digest: digest, signature: sig)
    assert change.accepted_digest == digest
    assert git!(repo, ["branch", "--list", "harness/" <> key]) != ""
    change
  end

  defp task_with_gate(gate) do
    String.replace(@task, "test: test -f lib/greeting.txt", "test: " <> gate)
  end

  defp set_gate!(repo, gate) do
    File.write!(Path.join([repo, ".harness/repo.json"]), declaration_json(gate))
    git!(repo, ["add", "-A"])

    git!(repo, [
      "-c",
      "user.name=owner",
      "-c",
      "user.email=owner@example.invalid",
      "commit",
      "-qm",
      "set repository gate"
    ])
  end

  defp declaration_json(gate) do
    Jason.encode!(%{
      "provider" => "github",
      "org" => "lukegalea",
      "repo" => "task-repo",
      "default_branch" => "main",
      "gate" => gate
    })
  end

  defp spike_repo!(gate) do
    dir = Harness.TestTmp.dir("spike-repo")
    File.mkdir_p!(Path.join([dir, ".harness"]))
    File.write!(Path.join([dir, ".harness/repo.json"]), declaration_json(gate))
    File.write!(Path.join(dir, "harness.repo.yml"), "ready: test -f lib/keep.txt\n")
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/keep.txt"), "keep\n")

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "."],
          [
            "-c",
            "user.email=test@example.invalid",
            "-c",
            "user.name=test",
            "commit",
            "-q",
            "-m",
            "base"
          ]
        ] do
      {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    end

    dir
  end

  defp git!(dir, args) do
    {out, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(out)
  end

  defp sign!(run_id, digest) do
    dir = System.get_env("HARNESS_SIGNING_DIR")
    workspace = Ash.get!(Workspace, run_workspace_id!(run_id), actor: @owner)
    repo = AcceptanceSignature.repo_identity(workspace)

    text = AcceptanceSignature.text(repo, run_id, digest, "main", workspace.base)

    msg =
      Path.join(
        System.tmp_dir!(),
        "acceptance-" <> Base.encode16(:crypto.strong_rand_bytes(6)) <> ".txt"
      )

    File.rm(msg <> ".sig")
    File.write!(msg, text)

    try do
      {_, 0} =
        System.cmd(
          "ssh-keygen",
          ["-Y", "sign", "-n", "harness-landing", "-f", Path.join(dir, "owner_ed25519"), msg],
          stderr_to_stdout: true
        )

      File.read!(msg <> ".sig")
    after
      File.rm(msg)
      File.rm(msg <> ".sig")
    end
  end

  defp run_workspace_id!(run_id) do
    {:ok, %{rows: [[ws_id]]}} =
      Ecto.Adapters.SQL.query(
        EctoRepo,
        "SELECT subject_id::text FROM runs WHERE id::text = $1::text",
        [run_id]
      )

    ws_id
  end

  defp cleanup_repo_task(version_id) do
    id = Ecto.UUID.dump!(version_id)

    run_ids =
      Ecto.Adapters.SQL.query!(
        EctoRepo,
        "SELECT id::text FROM runs WHERE agent_version_id = $1",
        [id]
      ).rows
      |> List.flatten()

    ws_ids =
      Ecto.Adapters.SQL.query!(
        EctoRepo,
        "SELECT subject_id::text FROM runs WHERE agent_version_id = $1 AND subject_type = 'Harness.Mission.Workspace'",
        [id]
      ).rows
      |> List.flatten()

    sqls = [
      "DELETE FROM evidence WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
      "DELETE FROM drive_acceptances WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
      "DELETE FROM drive_landings WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
      "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
      "DELETE FROM workspaces WHERE id IN (SELECT subject_id::uuid FROM runs WHERE agent_version_id = $1 AND subject_type = 'Harness.Mission.Workspace')",
      "DELETE FROM runs WHERE agent_version_id = $1",
      "DELETE FROM agent_missions WHERE agent_version_id = $1",
      "DELETE FROM agent_versions WHERE id = $1"
    ]

    try do
      {:ok, _} =
        EctoRepo.transaction(fn ->
          Enum.each(sqls, fn sql ->
            Ecto.Adapters.SQL.query!(EctoRepo, sql, [id])
          end)
        end)

      {:ok, run_ids, ws_ids}
    rescue
      error in Postgrex.Error ->
        case error.postgres do
          %{code: :insufficient_privilege} -> {:guarded, run_ids, ws_ids}
          %{pg_code: "42501"} -> {:guarded, run_ids, ws_ids}
          _ -> reraise error, __STACKTRACE__
        end
    end
  end

  defp assert_clean!(version_id, run_ids, ws_ids) do
    id = Ecto.UUID.dump!(version_id)

    for run_id <- run_ids,
        table <- ["evidence", "drive_acceptances", "drive_landings", "agent_steps"] do
      %{rows: [[count]]} =
        Ecto.Adapters.SQL.query!(
          EctoRepo,
          "SELECT count(*) FROM #{table} WHERE run_id::text = $1",
          [run_id]
        )

      assert count == 0, "#{table} left #{count} rows for run #{run_id}"
    end

    for ws_id <- ws_ids do
      %{rows: [[count]]} =
        Ecto.Adapters.SQL.query!(
          EctoRepo,
          "SELECT count(*) FROM workspaces WHERE id::text = $1",
          [ws_id]
        )

      assert count == 0, "workspaces left #{count} rows for #{ws_id}"
    end

    for {table, column} <- [
          {"runs", "agent_version_id"},
          {"agent_missions", "agent_version_id"},
          {"agent_versions", "id"}
        ] do
      %{rows: [[count]]} =
        Ecto.Adapters.SQL.query!(
          EctoRepo,
          "SELECT count(*) FROM #{table} WHERE #{column} = $1",
          [id]
        )

      assert count == 0, "#{table} left #{count} rows"
    end
  end

  defp set_landing_branch!(run_id, branch) do
    trigger? =
      Ecto.Adapters.SQL.query!(
        EctoRepo,
        "SELECT 1 FROM pg_trigger WHERE tgname = 'ash_harness_append_only_guard' " <>
          "AND tgrelid = 'drive_landings'::regclass",
        []
      ).rows != []

    if trigger? do
      Ecto.Adapters.SQL.query!(
        EctoRepo,
        "ALTER TABLE drive_landings DISABLE TRIGGER ash_harness_append_only_guard",
        []
      )
    end

    try do
      Ecto.Adapters.SQL.query!(
        EctoRepo,
        "UPDATE drive_landings SET branch = $1 WHERE run_id::text = $2",
        [branch, run_id]
      )
    after
      if trigger? do
        Ecto.Adapters.SQL.query!(
          EctoRepo,
          "ALTER TABLE drive_landings ENABLE TRIGGER ash_harness_append_only_guard",
          []
        )
      end
    end
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(EctoRepo, "SELECT to_regclass('#{name}')") do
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
end
