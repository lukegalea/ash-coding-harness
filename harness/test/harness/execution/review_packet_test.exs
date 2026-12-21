defmodule Harness.Execution.ReviewPacketTest do
  @moduledoc """
  The packet shown for a write that waits for approval: sections read from the harness's own
  records and shaped by `AshAgent.ReviewPacket`. SYNTHETIC data only.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgentTools.Kit
  alias Harness.Execution.{EditSet, ReviewPacket}
  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Repo
  alias Harness.ToolCall.Actions

  @owner Identity.owner_actor()
  @source "defmodule A do\n  def x, do: 1\nend\n"

  defmodule Context do
    defstruct actor: nil, tenant: nil
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  setup do
    root = Harness.TestTmp.setup_dir("review_packet")
    File.mkdir_p!(Path.join(root, "lib"))
    for file <- ["lib/a.ex", "lib/b.ex"], do: File.write!(Path.join(root, file), @source)

    key = "packet-#{System.unique_integer([:positive])}"
    version = publish!(key)
    workspace = Ecto.UUID.generate()

    Repo.query!("INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)", [
      Ecto.UUID.dump!(workspace),
      root,
      "ready"
    ])

    run =
      Ash.create!(
        Run,
        %{
          agent: key,
          input: "SYNTHETIC",
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace
        },
        action: :start,
        actor: @owner
      )

    on_exit(fn -> cleanup(version.id, workspace) end)
    %{root: root, run: run, workspace: workspace, version: version}
  end

  test "a pending write has a packet: target, reason, arguments, digest and currency" do
    run_ctx = start_run()
    id = pending!(run_ctx.run.id, reason: "SYNTHETIC reason")

    packet = ReviewPacket.build(id, actor: @owner)

    assert %{name: "Harness.Note.record", resource: Harness.Note, action: :record} = packet.target
    assert packet.reason == "SYNTHETIC reason"
    assert packet.digest == "bound-digest"
    assert {:stale, _reason} = packet.currency
    assert {:ok, args} = packet.arguments
    assert %{value: :sensitive} = Enum.find(args, &(&1.name == "text"))
    assert %{value: value} = Enum.find(args, &(&1.name == "run_id"))
    assert value == run_ctx.run.id
    assert {:ok, refs} = packet.evidence
    assert "run:#{run_ctx.run.id}" in refs
  end

  test "only a write that waits has a packet" do
    run_ctx = start_run()
    id = pending!(run_ctx.run.id, status: :succeeded)
    assert ReviewPacket.build(id, actor: @owner) == nil
  end

  test "a reader who may not read the request is told it is unreadable" do
    run_ctx = start_run()
    id = pending!(run_ctx.run.id, [])
    nobody = %{Identity.owner_actor() | roles: []}
    packet = ReviewPacket.build(id, actor: nobody)

    assert packet.invocation == nil
    assert packet.target == :unreadable
    assert packet.currency == {:unknown, :unreadable}
    assert packet.edits == :unreadable
  end

  test "the sections are the harness's own: no decisions, due, escalation or questions" do
    assert ReviewPacket.sections() == [
             :target,
             :reason,
             :arguments,
             :edits,
             :digest,
             :currency,
             :evidence
           ]
  end

  describe "the edits section" do
    test "lists the files the run changed with their digests, and seals them", ctx do
      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "1", "2"))
      assert %{"ok" => true} = call(ctx, "write", %{"path" => "lib/new.ex", "content" => "x\n"})
      id = pending!(ctx.run.id, [])

      %{edits: edits} = ReviewPacket.build(id, actor: @owner)

      assert [%{path: "lib/a.ex"}, %{path: "lib/new.ex", digest_before: nil}] = edits.edits

      assert [%{path: "lib/a.ex", change: :modified}, %{path: "lib/new.ex", change: :created}] =
               edits.files

      assert edits.coverage == :complete
      assert is_binary(edits.digest)
      assert {:ok, digest} = EditSet.current_digest(%{run_id: ctx.run.id})
      assert digest == edits.digest
    end

    test "the digest moves with the files and not with the reading", ctx do
      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "1", "2"))
      {:ok, one} = EditSet.current_digest(%{run_id: ctx.run.id})
      assert {:ok, ^one} = EditSet.current_digest(%{run_id: ctx.run.id})

      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/b.ex", "1", "2"))
      assert {:ok, two} = EditSet.current_digest(%{run_id: ctx.run.id})
      refute one == two
    end

    test "a run that has edited nothing has an empty, complete, sealed set", ctx do
      assert %{edits: edits} = ReviewPacket.build(pending!(ctx.run.id, []), actor: @owner)
      assert edits.edits == [] and edits.files == []
      assert edits.coverage == :complete
      assert is_binary(edits.digest)
    end

    test "a call that may write without digests makes the set incomplete and unsealed", ctx do
      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "1", "2"))

      journal!(ctx.run.id, 99, "shell", %{})

      %{edits: edits} = ReviewPacket.build(pending!(ctx.run.id, []), actor: @owner)

      assert edits.coverage == {:incomplete, [:file_edits_not_recorded]}
      assert edits.digest == nil
      assert [%{path: "lib/a.ex"}] = edits.edits
    end

    test "a read-only catalog verb does not make it incomplete", ctx do
      journal!(ctx.run.id, 98, "run", %{"verb" => "git.status"})

      %{edits: edits} = ReviewPacket.build(pending!(ctx.run.id, []), actor: @owner)
      assert edits.coverage == :complete
    end

    test "a request with no run has no set and no digest" do
      assert %{coverage: {:incomplete, [:no_correlation]}, digest: nil} =
               EditSet.read(%{run_id: nil}, {:error, "x"})
    end
  end

  # --- fixtures ----------------------------------------------------------------------------

  defp start_run do
    key = "packet-run-#{System.unique_integer([:positive])}"
    version = publish!(key)

    run =
      Ash.create!(Run, %{agent: key, input: "SYNTHETIC"}, action: :start, actor: @owner)

    on_exit(fn -> cleanup_run(version.id) end)
    %{run: run}
  end

  defp pending!(run_id, opts) do
    Ash.Seed.seed!(Harness.Execution.Invocation, %{
      invocation_key: "inv-#{System.unique_integer([:positive])}",
      kind: :tool_call,
      target: "Harness.Note.record",
      target_digest: "stale-target-digest",
      effects: %{},
      args: %{"text" => "SYNTHETIC", "run_id" => run_id},
      reason: Keyword.get(opts, :reason),
      run_id: run_id,
      status: Keyword.get(opts, :status, :awaiting_approval),
      approval_mode: :confirm,
      approval_digest: "bound-digest"
    }).id
  end

  defp journal!(run_id, seq, tool, args) do
    Ash.Seed.seed!(Harness.ToolCall, %{
      run_id: run_id,
      seq: seq,
      tool: tool,
      args: args,
      status: :ok
    })
  end

  defp cleanup_run(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ],
        do: Repo.query!(sql, [id])
  end

  # --- helpers -----------------------------------------------------------------------------

  defp edit(ctx, path, from, to) do
    text = File.read!(Path.join(ctx.root, path))

    %{
      "path" => path,
      "old_text" => "x, do: #{from}",
      "new_text" => "x, do: #{to}",
      "digest" => Kit.digest(text)
    }
  end

  defp call(ctx, tool, args) do
    input =
      %Harness.ToolCall{}
      |> Map.put(:arguments, args)
      |> Map.put(:context, %{ash_agent: %{run_id: ctx.run.id}})

    {:ok, result} = Actions.dispatch(input, [], %Context{actor: @owner}, tool)
    Jason.decode!(result)
  end

  defp publish!(key) do
    AgentVersion
    |> Ash.create!(
      %{
        key: key,
        instructions: "SYNTHETIC",
        model_profile: "default",
        toolset: [],
        limits: %{
          max_steps: 20,
          max_tool_calls: 20,
          deadline: 600,
          token_budget: 100_000,
          max_repairs: 1
        },
        output_type: "string"
      },
      action: :create_draft,
      actor: @owner
    )
    |> Ash.update!(%{authority: %{"type" => "requester"}}, action: :apply_publish, actor: @owner)
  end

  defp cleanup(version_id, workspace_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM objections WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM tool_calls WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ],
        do: Repo.query!(sql, [id])

    Repo.query!("DELETE FROM workspaces WHERE id = $1", [Ecto.UUID.dump!(workspace_id)])
  end
end
