defmodule Harness.Tools.KitTest do
  @moduledoc """
  The coding kit served on a workspace (engine 3.1): each tool name routes
  through the in-VM executor to `AshAgentTools.Kit` with the workspace's
  settings, and failures come back as tool errors, never raises.
  """

  use ExUnit.Case, async: true

  alias Harness.Execution.Executor.InVm

  setup do
    root = Harness.TestTmp.dir("kit_host")
    File.mkdir_p!(Path.join(root, "harness/lib"))

    File.write!(
      Path.join(root, "harness/lib/note.ex"),
      "defmodule Note do\n  def priority, do: :low\nend\n"
    )

    {_, 0} = System.cmd("git", ["init", "-q", root])
    {_, 0} = System.cmd("git", ["-C", root, "add", "."])

    {_, 0} =
      System.cmd("git", [
        "-C",
        root,
        "-c",
        "user.email=t@t",
        "-c",
        "user.name=t",
        "commit",
        "-qm",
        "init"
      ])

    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  test "the kit's tools are the executor's", %{root: root} do
    for tool <- Harness.Tools.Kit.tools() do
      refute match?({:error, {:unknown_tool, _}}, InVm.execute(root, tool, %{})), tool
    end
  end

  test "read, edit and read back through the executor", %{root: root} do
    assert {:ok, %{digest: digest, content: "1│defmodule Note do" <> _}} =
             InVm.execute(root, "read", %{"path" => "harness/lib/note.ex"})

    assert {:ok, %{replacements: 1, diff: diff}} =
             InVm.execute(root, "edit", %{
               "path" => "harness/lib/note.ex",
               "old_text" => "def priority, do: :low",
               "new_text" => "def priority, do: :high",
               "digest" => digest
             })

    assert diff =~ "+  def priority, do: :high"

    assert {:error, {:stale_file, _}} =
             InVm.execute(root, "edit", %{
               "path" => "harness/lib/note.ex",
               "old_text" => ":high",
               "new_text" => ":mid",
               "digest" => digest
             })
  end

  test "grep, glob and shell", %{root: root} do
    assert {:ok, %{files: [%{path: "harness/lib/note.ex"}]}} =
             InVm.execute(root, "grep", %{"pattern" => "priority"})

    assert {:ok, %{files: ["harness/lib/note.ex"]}} =
             InVm.execute(root, "glob", %{"pattern" => "**/*.ex"})

    assert {:ok, %{exit_status: 0}} =
             InVm.execute(root, "shell", %{"command" => "git status --short"})

    assert {:error, {:not_allowed, _}} =
             InVm.execute(root, "shell", %{"command" => "rm -rf harness"})
  end

  test "write refuses to clobber an unread file", %{root: root} do
    assert {:error, {:exists_read_first, _}} =
             InVm.execute(root, "write", %{"path" => "harness/lib/note.ex", "content" => "x"})

    assert {:ok, %{created: true}} =
             InVm.execute(root, "write", %{
               "path" => "harness/lib/new.ex",
               "content" => "defmodule New do\nend\n"
             })
  end

  describe "structured edits (engine 3.3)" do
    test "edit_symbol replaces a function by name path (no Mix project: no gate)", %{root: root} do
      assert {:ok, %{kind: :function, diff: diff}} =
               InVm.execute(root, "edit_symbol", %{
                 "path" => "harness/lib/note.ex",
                 "symbol" => "Note.priority/0",
                 "new_source" => "def priority, do: :urgent"
               })

      assert diff =~ "+  def priority, do: :urgent"

      assert {:error, {:symbol_not_found, "Note.nope/0", suggestions}} =
               InVm.execute(root, "edit_symbol", %{
                 "path" => "harness/lib/note.ex",
                 "symbol" => "Note.nope/0",
                 "new_source" => "def nope, do: 1"
               })

      assert "Note.priority/0" in suggestions
    end

    test "edit_section, edit_json and a rewrite preview", %{root: root} do
      File.write!(Path.join(root, "README.md"), "# T\n\n## A\n\nold\n")
      File.write!(Path.join(root, "c.json"), ~s({"a": 1}\n))

      assert {:ok, %{section: "T > A"}} =
               InVm.execute(root, "edit_section", %{
                 "path" => "README.md",
                 "heading" => "A",
                 "content" => "new"
               })

      assert File.read!(Path.join(root, "README.md")) == "# T\n\n## A\n\nnew\n"

      assert {:ok, %{operations: 1}} =
               InVm.execute(root, "edit_json", %{
                 "path" => "c.json",
                 "operations" => [%{"op" => "set", "pointer" => "/b", "value" => [1]}]
               })

      assert %{"a" => 1, "b" => [1]} = Jason.decode!(File.read!(Path.join(root, "c.json")))

      assert {:ok, %{dry_run: true, matches: 1}} =
               InVm.execute(root, "rewrite", %{"pattern" => ":low", "replacement" => ":high"})

      assert File.read!(Path.join(root, "harness/lib/note.ex")) =~ ":low"
    end
  end

  describe "apply_edit" do
    test "routes an in-line replace through the text mechanism and tags it", %{root: root} do
      assert {:ok, %{digest: digest}} =
               InVm.execute(root, "read", %{"path" => "harness/lib/note.ex"})

      assert {:ok, %{mechanism: "text", replacements: 1}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => "harness/lib/note.ex",
                 "digest" => digest,
                 "old_text" => ":low",
                 "new_text" => ":high"
               })

      assert File.read!(Path.join(root, "harness/lib/note.ex")) =~ ":high"
    end

    test "routes a JSON pointer through the json mechanism and tags it", %{root: root} do
      File.write!(Path.join(root, "c.json"), Jason.encode!(%{"a" => 1}))
      assert {:ok, %{digest: digest}} = InVm.execute(root, "read", %{"path" => "c.json"})

      assert {:ok, %{mechanism: "json", operations: 1}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => "c.json",
                 "digest" => digest,
                 "pointer" => "/b",
                 "value" => "2"
               })

      assert %{"a" => 1, "b" => 2} = Jason.decode!(File.read!(Path.join(root, "c.json")))
    end

    test "a violated contract is a tool error that teaches the selector rule", %{root: root} do
      assert {:error, {:apply_edit_route, message}} =
               InVm.execute(root, "apply_edit", %{"path" => "harness/lib/note.ex"})

      assert message =~ "exactly one selector"
    end

    test "a stale digest fails through the routed mechanism, not the router", %{root: root} do
      assert {:error, reason} =
               InVm.execute(root, "apply_edit", %{
                 "path" => "harness/lib/note.ex",
                 "digest" => "stale",
                 "old_text" => ":low",
                 "new_text" => ":high"
               })

      refute match?({:apply_edit_route, _}, reason)
    end

    test "an empty new_text deletes the text", %{root: root} do
      assert {:ok, %{digest: digest}} =
               InVm.execute(root, "read", %{"path" => "harness/lib/note.ex"})

      assert {:ok, %{mechanism: "text"}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => "harness/lib/note.ex",
                 "digest" => digest,
                 "old_text" => ":low",
                 "new_text" => ""
               })

      refute File.read!(Path.join(root, "harness/lib/note.ex")) =~ ":low"
    end

    test "old_text with the replacement under new_source applies and records the reading", %{
      root: root
    } do
      assert {:ok, %{mechanism: "text", normalized: ["new_source read as new_text"]}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => "harness/lib/note.ex",
                 "old_text" => ":low",
                 "new_source" => ":high"
               })

      assert File.read!(Path.join(root, "harness/lib/note.ex")) =~ ":high"
    end

    test "a stale digest is still refused and writes nothing; the refusal carries the fresh digest",
         %{root: root} do
      path = Path.join(root, "harness/lib/note.ex")

      assert {:ok, %{digest: read_digest}} =
               InVm.execute(root, "read", %{"path" => "harness/lib/note.ex"})

      # the model's own earlier edit moves the file past its read
      assert {:ok, %{digest: fresh}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => "harness/lib/note.ex",
                 "digest" => read_digest,
                 "old_text" => ":low",
                 "new_text" => ":mid"
               })

      before = File.read!(path)

      assert {:error, {:stale_file, message}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => "harness/lib/note.ex",
                 "digest" => read_digest,
                 "old_text" => ":mid",
                 "new_text" => ":high"
               })

      assert File.read!(path) == before
      assert message =~ fresh
      assert message =~ "no read is needed"

      # the retry the message invites succeeds without a read
      assert {:ok, %{mechanism: "text"}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => "harness/lib/note.ex",
                 "digest" => fresh,
                 "old_text" => ":mid",
                 "new_text" => ":high"
               })

      assert File.read!(path) =~ ":high"
    end

    test "a wrong digest that was never the file's is refused the same way, with no promise", %{
      root: root
    } do
      assert {:error, {:stale_file, message}} =
               InVm.execute(root, "apply_edit", %{
                 "path" => "harness/lib/note.ex",
                 "digest" => "sha256:" <> String.duplicate("0", 64),
                 "old_text" => ":gone",
                 "new_text" => ":x"
               })

      assert message =~ "no longer matches"
    end
  end
end
