defmodule Harness.ToolCall.ActionsTest do
  @moduledoc """
  The dispatch pipeline around the executor seam (P8.1): workspace
  resolution, executor routing, result encoding, the 32 KB cap and the
  journal.

  Run/workspace fixtures are plain SQL rows (the pattern the memory
  tests use), cleaned up in on_exit. The dispatch context is the minimal
  `FakeContext` below: a nil actor makes the journal's `Ash.create` fail
  its policy and get swallowed — which is the contract under test ("a
  journal failure must never fail the tool"). A real-actor journal row
  is exercised end to end by the acceptance gates, which watch the
  tool_calls table.

  Raises (not skips — Elixir 1.20 has no runtime skip) when the test
  database is not migrated.
  """

  use ExUnit.Case, async: false

  alias Harness.ToolCall.Actions

  defmodule FakeContext do
    defstruct actor: nil, tenant: nil
  end

  setup_all do
    unless table?("tool_calls") do
      raise "harness test database is not migrated (tool_calls missing): run `mix ecto.migrate` first"
    end

    :ok
  end

  # -- fixture helpers ------------------------------------------------------

  defp insert(sql, params) do
    Ecto.Adapters.SQL.query!(Harness.Repo, sql, params)
  end

  # Postgrex's uuid extension takes a 16-byte binary parameter.
  defp u(nil), do: nil

  defp u(bin), do: Ecto.UUID.dump!(bin)

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Harness.Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp insert_version(version_id) do
    insert(
      "INSERT INTO agent_versions (id, key, version, instructions, model_profile, limits, content_hash, status) VALUES ($1,$2,$3,$4,$5,$6,$7,$8)",
      # `limits` is jsonb: pass the map, not a pre-encoded string (the
      # repo's Postgrex JSONB encoder re-encodes it).
      [
        u(version_id),
        "coder-test",
        1,
        "you are a coding agent",
        "local",
        %{},
        "test-hash",
        "published"
      ]
    )
  end

  defp insert_run(version_id, run_id, subject_id) do
    principal = %{"type" => "person", "id" => "owner"}

    insert(
      "INSERT INTO runs (id, run_key, agent_key, agent_version_id, input, executing_principal, status, subject_type, subject_id) VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9)",
      [
        u(run_id),
        "run-#{run_id}",
        "coder-test",
        u(version_id),
        "tool seam fixture",
        principal,
        "completed",
        "Harness.Mission.Workspace",
        subject_id
      ]
    )
  end

  defp insert_workspace(workspace_id, path) do
    insert("INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)", [
      u(workspace_id),
      path,
      "ready"
    ])
  end

  # Registered before any write: a fixture that crashes mid-way still gets
  # its partial rows deleted (a delete of missing rows is a no-op).
  defp cleanup(version_id, run_id, workspace_id) do
    on_exit(fn ->
      for {q, params} <- [
            {"DELETE FROM tool_calls WHERE run_id = $1", [u(run_id)]},
            {"DELETE FROM workspaces WHERE id = $1", [u(workspace_id)]},
            {"DELETE FROM runs WHERE id = $1", [u(run_id)]},
            {"DELETE FROM agent_versions WHERE id = $1", [u(version_id)]}
          ] do
        Ecto.Adapters.SQL.query!(Harness.Repo, q, params)
      end

      :ok
    end)
  end

  # The vendor's action input: the resource struct plus the two keys the
  # governed executor adds at run time (arguments + context, atom-keyed).
  # A governed call also carries the invocation the pool host claimed; the
  # `:run_id` key is the un-governed in-loop shape.
  defp input(args, run_id, invocation_id \\ nil) do
    ctx = %{run_id: run_id}

    ctx =
      if invocation_id do
        Map.put(ctx, :invocation_id, invocation_id)
      else
        ctx
      end

    %Harness.ToolCall{}
    |> Map.put(:arguments, args)
    |> Map.put(:context, %{ash_agent: ctx})
  end

  defp fixture_tree() do
    root = Harness.TestTmp.dir("dispatch")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    root
  end

  # -- tests ----------------------------------------------------------------

  test "an unresolvable run is a structured workspace failure, never a crash" do
    assert {:ok, result} =
             Actions.dispatch(input(%{"path" => "x"}, nil), [], %FakeContext{}, "read_file")

    assert %{"ok" => false, "error" => error} = Jason.decode!(result)
    assert error =~ "workspace_unavailable"
  end

  test "a timeout above the tool's ceiling is refused before the workspace is even looked up, with the ceiling named" do
    for tool <- ~w(shell run) do
      assert {:ok, result} =
               Actions.dispatch(
                 input(%{"command" => "ls", "timeout" => 5000}, nil),
                 [],
                 %FakeContext{},
                 tool
               )

      assert %{"ok" => false, "error" => error} = Jason.decode!(result)
      assert error =~ "timeout_above_ceiling"
      assert error =~ "at most 1800 s"
      assert error =~ "default of 600 s"
      refute error =~ "workspace_unavailable"
    end
  end

  test "a timeout at the ceiling is not refused: the call goes on to its workspace" do
    assert {:ok, result} =
             Actions.dispatch(
               input(%{"command" => "ls", "timeout" => 1800}, nil),
               [],
               %FakeContext{},
               "shell"
             )

    assert %{"ok" => false, "error" => error} = Jason.decode!(result)
    assert error =~ "workspace_unavailable"
  end

  test "a run whose workspace row is gone is a clean workspace failure" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()
    workspace_id = Ecto.UUID.generate()

    cleanup(version_id, run_id, workspace_id)

    insert_version(version_id)
    # The run names a subject; the workspace row is deliberately absent.
    insert_run(version_id, run_id, workspace_id)

    assert {:ok, result} =
             Actions.dispatch(input(%{"path" => "x"}, run_id), [], %FakeContext{}, "read_file")

    assert %{"ok" => false, "error" => error} = Jason.decode!(result)
    assert error =~ "workspace_unavailable"
  end

  test "a dispatch executes through the in-VM executor and encodes the payload" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()
    workspace_id = Ecto.UUID.generate()

    root = fixture_tree()
    File.write!(Path.join(root, "note.txt"), "dispatch-fixture")

    cleanup(version_id, run_id, workspace_id)

    insert_version(version_id)
    insert_run(version_id, run_id, workspace_id)
    insert_workspace(workspace_id, root)

    assert {:ok, result} =
             Actions.dispatch(
               input(%{"path" => "note.txt"}, run_id),
               [],
               %FakeContext{},
               "read_file"
             )

    # The small result is not capped: the JSON decodes to the pipeline's
    # exact shape (ok + the executor's payload).
    assert %{"ok" => true, "result" => %{"path" => "note.txt", "content" => "dispatch-fixture"}} =
             Jason.decode!(result)
  end

  test "a governed dispatch whose late close is refused still returns the result" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()
    workspace_id = Ecto.UUID.generate()
    invocation_id = Ecto.UUID.generate()

    root = fixture_tree()
    File.write!(Path.join(root, "note.txt"), "governed-fixture")

    cleanup(version_id, run_id, workspace_id)

    insert_version(version_id)
    insert_run(version_id, run_id, workspace_id)
    insert_workspace(workspace_id, root)

    # The invocation points at a row the (nil-actor) fixture cannot touch:
    # the late completion (the result arriving after the lease
    # expired and the sweep parked the run) is best-effort — it must be
    # swallowed, never fail the tool. The real-actor close is exercised
    # end to end by the acceptance gates: same convention as the journal,
    # which a nil-actor fixture cannot satisfy either.
    assert {:ok, result} =
             Actions.dispatch(
               input(%{"path" => "note.txt"}, run_id, invocation_id),
               [],
               %FakeContext{},
               "read_file"
             )

    assert %{"ok" => true, "result" => %{"path" => "note.txt", "content" => "governed-fixture"}} =
             Jason.decode!(result)
  end

  test "an unknown tool is a structured failure through the executor" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()
    workspace_id = Ecto.UUID.generate()

    root = fixture_tree()

    cleanup(version_id, run_id, workspace_id)

    insert_version(version_id)
    insert_run(version_id, run_id, workspace_id)
    insert_workspace(workspace_id, root)

    assert {:ok, result} =
             Actions.dispatch(input(%{}, run_id), [], %FakeContext{}, "no_such_tool")

    assert %{"ok" => false, "error" => error} = Jason.decode!(result)
    assert error =~ "unknown_tool"
  end

  test "a tool result over the cap is truncated with the re-request marker" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()
    workspace_id = Ecto.UUID.generate()

    root = fixture_tree()
    File.write!(Path.join(root, "big.txt"), String.duplicate("x", 40_000))

    cleanup(version_id, run_id, workspace_id)

    insert_version(version_id)
    insert_run(version_id, run_id, workspace_id)
    insert_workspace(workspace_id, root)

    assert {:ok, result} =
             Actions.dispatch(
               input(%{"path" => "big.txt"}, run_id),
               [],
               %FakeContext{},
               "read_file"
             )

    # The cap keeps the head plus the marker; the raw text is over the cap
    # (marker included) and names it. The truncated JSON is not decodable —
    # the model re-requests with a narrower path, which is the point.
    assert byte_size(result) > 32_000
    assert result =~ "[result truncated at 32000 chars"
  end

  # R2 (2026-12-02): the journal row keeps the whole result; the model's
  # view is the capped one, derivable from the row by `cap_result/1`.
  test "an over-cap result is journaled whole while the model sees the capped view" do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()
    workspace_id = Ecto.UUID.generate()

    root = fixture_tree()
    File.write!(Path.join(root, "big.txt"), String.duplicate("y", 40_000) <> "TAIL-MARKER")

    cleanup(version_id, run_id, workspace_id)

    insert_version(version_id)
    insert_run(version_id, run_id, workspace_id)
    insert_workspace(workspace_id, root)

    owner = %FakeContext{actor: Harness.Execution.Identity.owner_actor()}

    assert {:ok, model_view} =
             Actions.dispatch(input(%{"path" => "big.txt"}, run_id), [], owner, "read_file")

    assert model_view =~ "[result truncated at 32000 chars"
    refute model_view =~ "TAIL-MARKER"

    %{rows: [[raw_id, journaled]]} =
      insert("SELECT id, result FROM tool_calls WHERE run_id = $1", [u(run_id)])

    id = Ecto.UUID.load!(raw_id)

    assert journaled =~ "TAIL-MARKER"
    assert %{"ok" => true, "result" => %{"content" => content}} = Jason.decode!(journaled)
    assert String.ends_with?(content, "TAIL-MARKER")
    assert Actions.cap_result(journaled, id) == model_view

    # Slice 3.2: the capped view names the journal row as a handle, and the
    # handle tools read the dropped tail back.
    assert model_view =~ "handle tc:#{id}"

    assert {:ok, peek} =
             Actions.dispatch(
               input(%{"handle" => "tc:#{id}", "offset" => 39_900, "limit" => 500}, run_id),
               [],
               owner,
               "handle_peek"
             )

    assert peek =~ "TAIL-MARKER"

    assert {:ok, grep} =
             Actions.dispatch(
               input(%{"handle" => "tc:#{id}", "pattern" => "TAIL-MARK"}, run_id),
               [],
               owner,
               "handle_grep"
             )

    assert grep =~ "TAIL-MARKER"

    # A handle of another run is not readable.
    assert {:ok, other} =
             Actions.dispatch(
               input(%{"handle" => "tc:#{id}", "offset" => 0}, Ecto.UUID.generate()),
               [],
               owner,
               "handle_peek"
             )

    assert other =~ ~s("ok":false)
  end

  # the model called a tool whose `arguments` the
  # vendor normalized to nil; `argmap` raised *outside* the try, the vendor
  # saw a raised body and recorded `outcome_unknown`, and the run parked
  # past its deadline with nothing to fail it. Both shapes below raise
  # inside `argmap`; dispatch must return the structured error the model
  # can read, never a raise.
  test "a dispatch with nil arguments is a structured error, never a raise" do
    run_id = Ecto.UUID.generate()

    assert {:ok, result} = Actions.dispatch(input(nil, run_id), [], %FakeContext{}, "read_file")

    assert %{"ok" => false, "error" => error} = Jason.decode!(result)
    assert error =~ "dispatch_raised"
  end

  test "a dispatch with non-map arguments is a structured error, never a raise" do
    run_id = Ecto.UUID.generate()

    assert {:ok, result} =
             Actions.dispatch(input([%{"path" => "x"}], run_id), [], %FakeContext{}, "read_file")

    assert %{"ok" => false, "error" => error} = Jason.decode!(result)
    assert error =~ "dispatch_raised"
  end

  # A run + workspace row over a fixture tree holding `files`
  # (`%{relative_path => content}`).
  defp structured_run(files) do
    version_id = Ecto.UUID.generate()
    run_id = Ecto.UUID.generate()
    workspace_id = Ecto.UUID.generate()

    cleanup(version_id, run_id, workspace_id)

    insert_version(version_id)
    insert_run(version_id, run_id, workspace_id)

    root = fixture_tree()

    Enum.each(files, fn {rel, content} ->
      path = Path.join(root, rel)
      File.mkdir_p!(Path.dirname(path))
      File.write!(path, content)
    end)

    insert_workspace(workspace_id, root)
    {run_id, root}
  end

  defp dispatch_edit(run_id, tool, args) do
    assert {:ok, result} = Actions.dispatch(input(args, run_id), [], %FakeContext{}, tool)
    result
  end

  describe "structured edits (governed actions)" do
    @note "defmodule Note do\n  def priority, do: :low\nend\n"

    test "each action succeeds and returns the kit's result envelope" do
      {run_id, root} =
        structured_run(%{
          "lib/note.ex" => @note,
          "lib/other.ex" =>
            "defmodule Other do\n  def f(x), do: IO.inspect(x, label: \"f\")\nend\n",
          "README.md" => "# T\n\n## A\n\nold\n",
          "c.json" => ~s({"a": 1}\n)
        })

      symbol =
        dispatch_edit(run_id, "edit_symbol", %{
          "path" => "lib/note.ex",
          "symbol" => "Note.priority/0",
          "new_source" => "def priority, do: :urgent"
        })

      assert %{"ok" => true, "result" => %{"kind" => "function", "diff" => diff}} =
               Jason.decode!(symbol)

      assert diff =~ "+  def priority, do: :urgent"
      assert File.read!(Path.join(root, "lib/note.ex")) =~ "def priority, do: :urgent"

      section =
        dispatch_edit(run_id, "edit_section", %{
          "path" => "README.md",
          "heading" => "A",
          "content" => "new"
        })

      assert %{"ok" => true, "result" => %{"section" => "T > A"}} = Jason.decode!(section)
      assert File.read!(Path.join(root, "README.md")) == "# T\n\n## A\n\nnew\n"

      json =
        dispatch_edit(run_id, "edit_json", %{
          "path" => "c.json",
          "operations" => [%{"op" => "set", "pointer" => "/b", "value" => [1]}]
        })

      assert %{"ok" => true, "result" => %{"operations" => 1}} = Jason.decode!(json)
      assert %{"a" => 1, "b" => [1]} = Jason.decode!(File.read!(Path.join(root, "c.json")))

      rewrite =
        dispatch_edit(run_id, "rewrite", %{
          "pattern" => "IO.inspect(expr, _)",
          "replacement" => "dbg(expr)",
          "paths" => ["lib/other.ex"]
        })

      assert %{"ok" => true, "result" => %{"dry_run" => true, "matches" => 1}} =
               Jason.decode!(rewrite)

      refute Harness.Loop.ResultShape.failed?("edit_symbol", rewrite)
    end

    test "symbol edits journal the touched function selector" do
      {run_id, root} = structured_run(%{"lib/note.ex" => @note})
      actor = %FakeContext{actor: Harness.Execution.Identity.owner_actor()}

      assert {:ok, symbol_result} =
               Actions.dispatch(
                 input(
                   %{
                     "path" => "lib/note.ex",
                     "symbol" => "Note.priority/0",
                     "new_source" => "def priority, do: :urgent"
                   },
                   run_id
                 ),
                 [],
                 actor,
                 "edit_symbol"
               )

      assert %{"ok" => true} = Jason.decode!(symbol_result)
      assert File.read!(Path.join(root, "lib/note.ex")) =~ "def priority, do: :urgent"

      assert {:ok, applied_result} =
               Actions.dispatch(
                 input(
                   %{
                     "path" => "lib/note.ex",
                     "symbol" => "Note.priority/0",
                     "new_source" => "def priority, do: :high"
                   },
                   run_id
                 ),
                 [],
                 actor,
                 "apply_edit"
               )

      assert %{"ok" => true} = Jason.decode!(applied_result)

      %{rows: rows} =
        insert("SELECT tool, symbols FROM tool_calls WHERE run_id = $1 ORDER BY seq", [
          u(run_id)
        ])

      assert rows == [
               ["edit_symbol", ["ash:v0:Note#function:priority/0"]],
               ["apply_edit", ["ash:v0:Note#function:priority/0"]]
             ]
    end

    test "an out-of-root path is refused by every action" do
      {run_id, root} =
        structured_run(%{
          "lib/note.ex" => @note,
          "README.md" => "# T\n\n## A\n\nold\n",
          "c.json" => ~s({"a": 1}\n)
        })

      cases = [
        {"edit_symbol",
         %{"path" => "../note.ex", "symbol" => "Note.priority/0", "new_source" => "def x, do: 1"}},
        {"edit_section", %{"path" => "../README.md", "heading" => "A", "content" => "x"}},
        {"edit_json",
         %{"path" => "../c.json", "operations" => [%{"op" => "delete", "pointer" => "/a"}]}},
        {"rewrite",
         %{"pattern" => ":low", "replacement" => ":high", "paths" => ["../lib/**/*.ex"]}}
      ]

      for {tool, args} <- cases do
        result = dispatch_edit(run_id, tool, args)

        assert %{"ok" => false, "error" => error} = Jason.decode!(result),
               "#{tool} accepted a path outside the root"

        assert error =~ "outside_root"
        assert Harness.Loop.ResultShape.failed?(tool, result)
      end

      assert File.read!(Path.join(root, "lib/note.ex")) == @note
      assert File.read!(Path.join(root, "README.md")) == "# T\n\n## A\n\nold\n"
      assert File.read!(Path.join(root, "c.json")) == ~s({"a": 1}\n)
    end

    test "a stale digest or an unknown target is a failed edit, and the guards see it" do
      {run_id, root} =
        structured_run(%{
          "lib/note.ex" => @note,
          "README.md" => "# T\n\n## A\n\nold\n",
          "c.json" => ~s({"a": 1}\n)
        })

      cases = [
        {"edit_symbol",
         %{
           "path" => "lib/note.ex",
           "symbol" => "Note.priority/0",
           "new_source" => "def priority, do: :urgent",
           "digest" => "sha256:00"
         }, "stale_file"},
        {"edit_symbol",
         %{
           "path" => "lib/note.ex",
           "symbol" => "Note.nope/0",
           "new_source" => "def nope, do: 1"
         }, "symbol_not_found"},
        {"edit_section", %{"path" => "README.md", "heading" => "Nope", "content" => "x"},
         "section_not_found"},
        {"edit_section",
         %{"path" => "README.md", "heading" => "A", "content" => "x", "digest" => "sha256:00"},
         "stale_file"},
        {"edit_json",
         %{"path" => "c.json", "operations" => [%{"op" => "delete", "pointer" => "/missing"}]},
         "operation_failed"},
        {"rewrite",
         %{
           "pattern" => "IO.puts(_)",
           "replacement" => "x",
           "paths" => ["lib/**/*.ex"],
           "apply" => true
         }, "no_match"}
      ]

      for {tool, args, expected} <- cases do
        result = dispatch_edit(run_id, tool, args)

        assert %{"ok" => false, "error" => error} = Jason.decode!(result)
        assert error =~ expected, "#{tool}: expected #{expected}, got #{error}"
        assert Harness.Loop.ResultShape.failed?(tool, result)
      end

      assert File.read!(Path.join(root, "lib/note.ex")) == @note
      assert File.read!(Path.join(root, "README.md")) == "# T\n\n## A\n\nold\n"
      assert File.read!(Path.join(root, "c.json")) == ~s({"a": 1}\n)
    end
  end
end
