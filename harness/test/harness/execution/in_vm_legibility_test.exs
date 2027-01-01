defmodule Harness.Execution.InVmLegibilityTest do
  @moduledoc """
  The legibility arm's executor surface: with `:introspection_tools` off, a
  daemon-backed ash_* call is refused as withheld (a clean tool error, never a
  daemon round-trip), and the agent instructions no longer advertise the daemon
  block. Not async: the switch is application config, global to the VM.
  """

  use ExUnit.Case, async: false

  alias Harness.Execution.Executor.InVm

  setup do
    root = Harness.TestTmp.dir("invm-legibility")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    Application.put_env(:harness, :introspection_tools, false)

    on_exit(fn -> Application.delete_env(:harness, :introspection_tools) end)

    {:ok, root: root}
  end

  test "a daemon card is refused as withheld when introspection is off", %{root: root} do
    assert {:error, {:tool_withheld, message}} =
             InVm.execute(root, "ash_describe", %{"resource" => "Harness.Note"})

    assert message =~ "withheld"
  end

  test "a workspace tool is untouched by the switch", %{root: root} do
    File.write!(Path.join(root, "top.txt"), "alpha")

    assert {:ok, %{path: "top.txt", size: 5, content: "alpha"}} ==
             InVm.execute(root, "read_file", %{"path" => "top.txt"})
  end

  test "the agent instructions withhold the daemon block when introspection is off" do
    off = Harness.Dev.Seeds.instructions()

    refute off =~ "Daemon tools (ask about the workspace's Ash code"
    assert off =~ "the Ash introspection tools are withheld for this run"
    refute off =~ "answer it with\n    ash_describe"

    Application.put_env(:harness, :introspection_tools, true)
    on = Harness.Dev.Seeds.instructions()

    assert on =~ "Daemon tools (ask about the workspace's Ash code"
    refute on =~ "withheld for this run"
  end
end
