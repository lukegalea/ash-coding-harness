defmodule Harness.Edit.SetTest do
  @moduledoc """
  An applied edit is journaled with the digests of its file either side, and `Harness.Edit.Set`
  reads what a run changed from those rows. Calls go through `Harness.ToolCall.Actions.dispatch/4`
  as a model's do. SYNTHETIC data only.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgentTools.Kit
  alias Harness.Edit.Set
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
    root = Harness.TestTmp.setup_dir("edit_set")
    File.mkdir_p!(Path.join(root, "lib"))
    for file <- ["lib/a.ex", "lib/b.ex"], do: File.write!(Path.join(root, file), @source)

    key = "edit-set-#{System.unique_integer([:positive])}"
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
    %{root: root, run: run, workspace: workspace}
  end

  test "an applied edit is journaled with its path, the digests either side and its workspace",
       ctx do
    before = Kit.digest(@source)
    assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "1", "2"))

    after_text = File.read!(Path.join(ctx.root, "lib/a.ex"))
    assert after_text =~ "x, do: 2"

    [row] = rows(ctx.run.id)
    assert row.status == :ok
    assert row.paths == ["lib/a.ex"]
    assert row.digest_before == before
    assert row.digest_after == Kit.digest(after_text)
    assert row.workspace_id == ctx.workspace
  end

  test "what the model reads is unchanged: the digests are not in the result", ctx do
    result = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "1", "2"))
    refute inspect(result) =~ "__applied"
  end

  test "a write that creates a file has no digest before", ctx do
    assert %{"ok" => true} = call(ctx, "write", %{"path" => "lib/new.ex", "content" => "x\n"})
    [row] = rows(ctx.run.id)
    assert row.digest_before == nil
    assert row.digest_after == Kit.digest("x\n")
  end

  test "a refused or failed edit leaves no digests, and a read leaves none", ctx do
    assert %{"ok" => false} =
             call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "no such text", "2"))

    assert %{"ok" => true} = call(ctx, "read", %{"path" => "lib/b.ex"})

    for row <- rows(ctx.run.id) do
      assert row.digest_before == nil and row.digest_after == nil
    end

    assert Set.for_run(ctx.run.id) == []
  end

  describe "the edit set of a run" do
    test "holds each changed file once, with its first digest before and last digest after",
         ctx do
      first = Kit.digest(@source)
      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "1", "2"))
      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "2", "3"))
      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/b.ex", "1", "9"))

      last = Kit.digest(File.read!(Path.join(ctx.root, "lib/a.ex")))

      assert [
               %{path: "lib/a.ex", digest_before: ^first, digest_after: ^last, calls: [_, _]},
               %{path: "lib/b.ex", calls: [_]}
             ] = Set.for_run(ctx.run.id)

      assert Set.paths(ctx.run.id) == ["lib/a.ex", "lib/b.ex"]
    end

    test "leaves out a file edited back to what it held", ctx do
      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "1", "2"))
      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "2", "1"))
      assert Set.for_run(ctx.run.id) == []
    end

    test "is the run's own: another run's edits are not in it", ctx do
      assert %{"ok" => true} = call(ctx, "apply_edit", edit(ctx, "lib/a.ex", "1", "2"))
      assert Set.for_run(Ecto.UUID.generate()) == []
    end
  end

  test "an edit action declares the journal rows and objections it writes" do
    footprint =
      Harness.ToolCall
      |> AshAgent.Effects.Info.effects()
      |> Enum.find(&(&1.name == :kit_apply_edit))

    assert {Harness.ToolCall, [:create]} in footprint.edits
    assert {Harness.Objection, [:create]} in footprint.edits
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

  defp rows(run_id) do
    Harness.ToolCall
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(seq: :asc)
    |> Ash.read!(authorize?: false)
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
