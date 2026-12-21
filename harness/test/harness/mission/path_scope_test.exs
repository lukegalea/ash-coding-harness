defmodule Harness.Mission.PathScopeTest do
  @moduledoc """
  A run changes only the files its mission was approved for, whichever tool it uses. Every
  case goes through `Harness.ToolCall.Actions.dispatch/4`, as a model's call does, under a
  mission a person approved. SYNTHETIC data only.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Mission.Approval
  alias Harness.Execution.{AgentVersion, Identity, Mission, Run}
  alias Harness.Mission.{Catalogue, PathScope}
  alias Harness.Repo
  alias Harness.ToolCall.Actions

  @owner Identity.owner_actor()
  @code ["harness/lib/**", "harness/test/**"]
  @source "defmodule A do\n  def x, do: 1\nend\n"

  defmodule Context do
    defstruct actor: nil, tenant: nil
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  setup do
    root = Harness.TestTmp.setup_dir("path_scope")
    File.mkdir_p!(Path.join(root, "harness/lib"))
    File.mkdir_p!(Path.join(root, "docs"))
    for file <- ["harness/lib/a.ex", "docs/a.ex"], do: File.write!(Path.join(root, file), @source)

    key = "path-scope-#{System.unique_integer([:positive])}"
    version = publish!(key)
    workspace = Ecto.UUID.generate()

    Repo.query!("INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)", [
      Ecto.UUID.dump!(workspace),
      root,
      "ready"
    ])

    on_exit(fn -> cleanup(version.id, workspace) end)
    %{root: root, key: key, version: version, workspace: workspace}
  end

  describe "under a mission with paths" do
    setup ctx, do: %{run: run!(ctx, %{"paths" => @code, "actions" => []})}

    test "every tool that writes a file it names is held to them", ctx do
      for {tool, args} <- [
            {"write", %{"content" => "new"}},
            {"edit", %{"old_text" => "1", "new_text" => "2"}},
            {"apply_edit", %{"old_text" => "1", "new_text" => "2"}},
            {"edit_symbol", %{"symbol" => "A.x/0", "new_source" => "def x, do: 2"}}
          ] do
        outside = call(ctx, tool, Map.merge(args, %{"path" => "docs/a.ex"} |> digest(ctx)))
        assert %{"ok" => false, "error" => error} = outside, tool
        assert error =~ ~s("docs/a.ex": outside the mission's write scope), tool
        assert File.read!(Path.join(ctx.root, "docs/a.ex")) == @source, tool
      end

      # The control: the same edit inside the scope is made, however the path is written.
      for {path, from, to} <- [
            {"harness/lib/a.ex", "1", "2"},
            {"./harness/lib/../lib/a.ex", "2", "3"}
          ] do
        args =
          digest(
            %{"path" => path, "old_text" => "x, do: #{from}", "new_text" => "x, do: #{to}"},
            ctx
          )

        assert %{"ok" => true} = call(ctx, "apply_edit", args)
        assert File.read!(Path.join(ctx.root, "harness/lib/a.ex")) =~ "do: #{to}"
      end
    end

    test "a refusal is journaled as refused and kept as an open blocking objection", ctx do
      input =
        %Harness.ToolCall{}
        |> Map.put(:arguments, %{"path" => "docs/a.ex", "content" => "new"})
        |> Map.put(:context, %{ash_agent: %{run_id: ctx.run.id}})

      assert {:ok, result} = Actions.dispatch(input, [], %Context{actor: @owner}, "write")
      assert %{"ok" => false} = Jason.decode!(result)

      assert [call] = rows(Harness.ToolCall, ctx.run.id)
      assert %{seq: 1, tool: "write", status: :refused, exit_code: 1} = call
      assert %{"path" => "docs/a.ex"} = call.args

      assert [objection] = rows(Harness.Objection, ctx.run.id)

      assert %{severity: :block, status: :open, gate: "out_of_scope", tool_call_id: id} =
               objection

      assert id == call.id
      assert objection.reason =~ "outside the mission's write scope"

      # The owner may set a block aside, and says why.
      assert {:error, _} = Ash.update(objection, %{}, action: :override, actor: @owner)

      assert {:ok, %{status: :overridden}} =
               Ash.update(objection, %{resolution_note: "the file is meant to change"},
                 action: :override,
                 actor: @owner
               )
    end

    test "a rewrite that would change a file outside them changes none", ctx do
      args = %{"pattern" => "def x, do: 1", "replacement" => "def x, do: 2", "apply" => true}
      both = Map.put(args, "paths", ["harness/lib/**/*.ex", "docs/*.ex"])

      assert %{"ok" => false, "error" => error} = call(ctx, "rewrite", both)
      assert error =~ "docs/a.ex"
      assert File.read!(Path.join(ctx.root, "harness/lib/a.ex")) == @source

      # Looking is not changing, and inside the scope it is made.
      assert %{"ok" => true} = call(ctx, "rewrite", Map.put(both, "apply", false))
      assert %{"ok" => true} = call(ctx, "rewrite", Map.put(args, "paths", ["harness/lib/*.ex"]))
      refute File.read!(Path.join(ctx.root, "harness/lib/a.ex")) == @source
      assert File.read!(Path.join(ctx.root, "docs/a.ex")) == @source
    end

    test "a catalogued verb is held to them, and runs a test file inside them", ctx do
      rm = &%{"verb" => "fs.rm", "params" => %{"paths" => [&1]}}

      assert %{"ok" => false, "error" => error} = call(ctx, "run", rm.("docs/a.ex"))
      assert error =~ "outside the mission's write scope"
      assert File.exists?(Path.join(ctx.root, "docs/a.ex"))

      assert %{"ok" => true} = call(ctx, "run", rm.("harness/lib/a.ex"))
      refute File.exists?(Path.join(ctx.root, "harness/lib/a.ex"))

      # Refused for something else if at all: there is no project in this workspace.
      tests = %{"verb" => "mix.test", "params" => %{"target" => "test/a_test.exs"}}
      refute inspect(call(ctx, "run", tests)) =~ "write scope"
    end

    test "a raw shell command that writes across the project is refused", ctx do
      for command <- ["mix format", "mix ash.codegen x", "mix deps.get"] do
        assert %{"ok" => false, "error" => error} = call(ctx, "shell", %{"command" => command}),
               command

        assert error =~ "writes across the project", command
      end

      # The controls: looking is not writing, and the whole workspace admits the command.
      assert %{"ok" => true} = call(ctx, "shell", %{"command" => "ls harness/lib"})
      assert :ok = PathScope.check_command(@code, "mix format --check-formatted")
      assert :ok = PathScope.check_command(["**"], "mix format")
      assert :ok = PathScope.check_command(nil, "mix format")
    end

    test "reading is not limited, and the model cannot name a scope of its own", ctx do
      assert %{"ok" => true} = call(ctx, "read", %{"path" => "docs/a.ex"})

      forged = %{
        "verb" => "fs.rm",
        "params" => %{"paths" => ["docs/a.ex"]},
        "__write_scope" => ["**"]
      }

      assert %{"ok" => false} = call(ctx, "run", forged)
      assert File.exists?(Path.join(ctx.root, "docs/a.ex"))
    end
  end

  test "a mission with no paths changes nothing", ctx do
    run = run!(ctx, %{"paths" => [], "actions" => []})
    ctx = Map.put(ctx, :run, run)

    for {tool, args} <- [
          {"write", %{"path" => "harness/lib/b.ex", "content" => "new"}},
          {"run", %{"verb" => "fs.rm", "params" => %{"paths" => ["harness/lib/a.ex"]}}},
          {"run", %{"verb" => "mix.codegen", "params" => %{"name" => "x"}}},
          {"shell", %{"command" => "mix format"}}
        ] do
      assert %{"ok" => false, "error" => error} = call(ctx, tool, args)
      assert error =~ "changes no files", inspect({tool, args})
    end

    assert %{"ok" => true} = call(ctx, "shell", %{"command" => "ls harness/lib"})
    assert File.ls!(Path.join(ctx.root, "harness/lib")) == ["a.ex"]
  end

  test "a run with no mission has its whole workspace", ctx do
    ctx = Map.put(ctx, :run, run!(ctx, nil))
    args = %{"path" => "docs/b.md", "content" => "SYNTHETIC"}
    assert %{"ok" => true} = call(ctx, "write", args)
  end

  test "a run whose mission cannot be read changes nothing" do
    assert {:error, {:out_of_scope, message}} = PathScope.for_run(Ecto.UUID.generate())
    assert message =~ "could not be read"
  end

  test "a path is covered by the glob it matches, and a directory by one that holds all of it" do
    assert PathScope.covers?(@code, "harness/lib/a/b.ex")
    assert PathScope.covers?(@code, "harness/lib/")
    assert PathScope.covers?(["docs/*.md"], "docs/a.md")

    for path <- ["harness", "harness/library/a.ex", "harness/lib/../mix.exs", ".", "docs/a.md"],
        do: refute(PathScope.covers?(@code, path), path)

    refute PathScope.covers?(["docs/*.md"], "docs")
    refute PathScope.covers?([], "a")
    assert PathScope.covers?(nil, "a")
  end

  # ── helpers ────────────────────────────────────────────────────────────

  defp digest(args, ctx) do
    file = Path.expand(args["path"], ctx.root)
    Map.put(args, "digest", AshAgentTools.Kit.digest(File.read!(file)))
  end

  defp call(ctx, tool, args) do
    input =
      %Harness.ToolCall{}
      |> Map.put(:arguments, args)
      |> Map.put(:context, %{ash_agent: %{run_id: ctx.run.id}})

    {:ok, result} = Actions.dispatch(input, [], %Context{}, tool)
    Jason.decode!(result)
  end

  defp rows(resource, run_id) do
    resource |> Ash.Query.filter(run_id == ^run_id) |> Ash.read!(authorize?: false)
  end

  defp run!(ctx, scope) do
    mission = scope && mission!(ctx, scope)

    attrs = %{
      agent: ctx.key,
      input: "SYNTHETIC",
      subject_type: "Harness.Mission.Workspace",
      subject_id: ctx.workspace,
      mission_id: mission && mission.id
    }

    Ash.create!(Run, attrs, action: :start, actor: @owner)
  end

  defp mission!(ctx, scope) do
    criteria = [
      %{
        "id" => "SYNTHETIC-1/AC-scope",
        "version" => 1,
        "wording" => "Only application code changed.",
        "observe" => [%{"type" => "footprint", "within" => @code}]
      }
    ]

    mission =
      Ash.create!(
        Mission,
        %{
          goal_item: "SYNTHETIC-1",
          goal_version: 1,
          criteria: criteria,
          criteria_lock: Catalogue.criteria_lock(criteria),
          agent_key: ctx.key,
          agent_version_id: ctx.version.id,
          write_scope: scope
        },
        action: :define,
        actor: @owner
      )

    Ash.update!(mission, %{digest: Approval.digest(mission)}, action: :approve, actor: @owner)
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
          "DELETE FROM tool_calls WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_missions WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ],
        do: Repo.query!(sql, [id])

    Repo.query!("DELETE FROM workspaces WHERE id = $1", [Ecto.UUID.dump!(workspace_id)])
  end
end
