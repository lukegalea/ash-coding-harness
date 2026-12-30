defmodule Harness.Mission.SandboxTest do
  @moduledoc """
  The sandbox adapter over the test transport: the candidate commit carries the
  run's UNCOMMITTED edits (a green base never passes a change it never saw), the
  bundle proves the commit, the runner's reported shape maps through, and with
  no transport configured the check is left out.
  """
  use ExUnit.Case, async: false

  alias Harness.Mission.Sandbox
  alias Harness.Mission.Sandbox.Fake

  setup do
    transport = Application.get_env(:harness, :sandbox_transport)
    checks = Application.get_env(:harness, :sandbox_checks)

    root = Harness.TestTmp.dir("sandbox")
    File.mkdir_p!(Path.join(root, "lib"))
    File.write!(Path.join(root, "lib/keep.txt"), "keep\n")

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "."],
          ["-c", "user.email=t@example.com", "-c", "user.name=t", "commit", "-q", "-m", "base"]
        ] do
      {_, 0} = System.cmd("git", ["-C", root | args], stderr_to_stdout: true)
    end

    on_exit(fn ->
      Application.put_env(:harness, :sandbox_transport, transport)
      Application.put_env(:harness, :sandbox_checks, checks)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp mix_project!(root) do
    commit!(root, "mix.exs", """
    defmodule SandboxFixture.MixProject do
      use Mix.Project
      def project, do: [app: :sandbox_fixture, version: "0.1.0", deps: []]
    end
    """)

    commit!(root, "test/test_helper.exs", "ExUnit.start()\n")
  end

  defp commit!(root, file, text) do
    File.mkdir_p!(Path.dirname(Path.join(root, file)))
    File.write!(Path.join(root, file), text)
    System.cmd("git", ["-C", root, "add", "-A"], stderr_to_stdout: true)

    System.cmd(
      "git",
      [
        "-C",
        root,
        "-c",
        "user.name=t",
        "-c",
        "user.email=t@example.com",
        "commit",
        "-qm",
        "x " <> file
      ],
      stderr_to_stdout: true
    )
  end

  test "the candidate carries uncommitted edits: a change that breaks a green base fails",
       %{root: root} do
    # A green base: the suite passes at HEAD.
    mix_project!(root)

    commit!(root, "test/proof_test.exs", """
    defmodule ProofTest do
      use ExUnit.Case, async: true
      test "the base is sound", do: assert(File.exists?("lib/keep.txt"))
    end
    """)

    Application.put_env(:harness, :sandbox_transport, Fake)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    # The run's edits are UNCOMMITTED: they delete the file the suite checks,
    # in the worktree only. The candidate commit must carry that deletion.
    File.rm!(Path.join(root, "lib/keep.txt"))

    record = Sandbox.run_check(root, %{"id" => "sb-1", "check" => "suite", "deadline_s" => 120})

    # The candidate commit carried the uncommitted removal: the check FAILED,
    # though the base was green. This is the false-pass regression (review 1).
    assert record["sandbox"]["state"] == "failed"
    assert record["exit"] != 0
    assert record["sandbox"]["reported"]["failures"] >= 1

    # And the record names the tested tree, so the acceptance can be compared
    # with what was tested.
    assert is_binary(record["sandbox"]["tested_tree"])

    # The agent's own index and branch are untouched: HEAD is where it was, and
    # the tested tree is the private candidate's, not HEAD's.
    {head_before, 0} =
      System.cmd("git", ["-C", root, "rev-parse", "HEAD"], stderr_to_stdout: true)

    record = Sandbox.run_check(root, %{"id" => "sb-1b", "check" => "suite", "deadline_s" => 120})

    {head, 0} = System.cmd("git", ["-C", root, "rev-parse", "HEAD"], stderr_to_stdout: true)
    assert String.trim(head) == String.trim(head_before)
    assert String.trim(head_before) != record["sandbox"]["tested_tree"]
  end

  test "the passing suite maps the runner's reported shape and names its evidence class",
       %{root: root} do
    mix_project!(root)

    commit!(root, "test/proof_test.exs", """
    defmodule ProofTest do
      use ExUnit.Case, async: true
      test "sound", do: assert(File.exists?("lib/keep.txt"))
    end
    """)

    Application.put_env(:harness, :sandbox_transport, Fake)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    record = Sandbox.run_check(root, %{"id" => "sb-2", "check" => "suite", "deadline_s" => 120})

    if record["sandbox"]["state"] != "passed" do
      IO.inspect(record["output"], label: "DBG output")
      IO.inspect(record["sandbox"], label: "DBG sandbox")
    end

    assert record["sandbox"]["state"] == "passed"
    reported = record["sandbox"]["reported"]
    assert reported["total"] >= 1 and reported["passed"] >= 1 and reported["failed"] == 0

    # A local stand-in is not sandbox evidence: it names itself.
    assert record["evidence"] == "local-fake"

    # The request id is the contract's 32 hex digits.
    assert byte_size(record["sandbox"]["request_id"]) == 32
    assert record["sandbox"]["check_sha256"] =~ ~r/^[0-9a-f]{64}$/
  end

  test "an unknown check and a missing transport leave the check out", %{root: root} do
    Application.put_env(:harness, :sandbox_transport, Fake)
    Application.put_env(:harness, :sandbox_checks, %{})
    assert Sandbox.run_check(root, %{"id" => "sb-3", "check" => "no-such-check"}) == nil

    # No transport configured: the fake must never be the default, and nothing
    # runs on the host.
    Application.delete_env(:harness, :sandbox_transport)
    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})
    assert Sandbox.run_check(root, %{"id" => "sb-4", "check" => "suite"}) == nil
  end
end
