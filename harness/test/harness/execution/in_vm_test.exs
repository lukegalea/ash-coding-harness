defmodule Harness.Execution.InVmTest do
  @moduledoc """
  The in-VM executor's routing surface (the P8.1 seam): the
  `Harness.Execution.Executor` implementation `Harness.ToolCall.Actions`
  delegates to.

  No daemon is ever started: the daemon-card arm is exercised through its
  pre-round-trip argument check, the workspace tools run against a
  temporary fixture tree (the `WorkspaceOps` guard accepts it, as the
  workspace-ops tests do), and the `run_tests` / `memory_search` /
  `ash_edit` arms are left to the suite and the acceptance gates.
  """

  use ExUnit.Case, async: true

  alias Harness.Execution.Executor.InVm

  setup do
    root = Harness.TestTmp.dir("invm")
    File.mkdir_p!(Path.join(root, "sub"))
    File.write!(Path.join(root, "top.txt"), "alpha")
    File.write!(Path.join(root, "sub/inner.txt"), "beta")
    on_exit(fn -> File.rm_rf!(root) end)
    {:ok, root: root}
  end

  test "read_file routes to the local workspace tools", %{root: root} do
    assert {:ok, %{path: "top.txt", size: 5, content: "alpha"}} ==
             InVm.execute(root, "read_file", %{"path" => "top.txt"})
  end

  test "workspace read failures surface as tool errors, not raises", %{root: root} do
    assert match?(
             {:error, {:read_file, _}},
             InVm.execute(root, "read_file", %{"path" => "nope.txt"})
           )

    assert {:error, {:read_file, :outside_workspace}} ==
             InVm.execute(root, "read_file", %{"path" => "../../../etc/passwd"})
  end

  test "list_files serves the workspace tree", %{root: root} do
    assert {:ok, %{count: 2, files: files}} = InVm.execute(root, "list_files", %{})
    assert Enum.sort(files) == ["sub/inner.txt", "top.txt"]
  end

  test "daemon cards argument-check before any round-trip", %{root: root} do
    assert {:error, {:missing_arguments, ["resource"]}} ==
             InVm.execute(root, "ash_describe", %{})
  end

  test "an unknown tool is a clean tool error, not a crash", %{root: root} do
    assert {:error, {:unknown_tool, "no_such_tool"}} == InVm.execute(root, "no_such_tool", %{})
  end
end
