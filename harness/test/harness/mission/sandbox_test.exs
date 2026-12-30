defmodule Harness.Mission.SandboxTest do
  @moduledoc """
  The sandbox adapter over the fake transport: the bundle proves the commit, the
  named check maps to the Checks record, passed needs real test evidence, and the
  contract's refusals leave the check out.
  """
  use ExUnit.Case, async: false

  alias Harness.Mission.Sandbox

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

    Application.put_env(:harness, :sandbox_transport, Harness.Mission.Sandbox.Fake)

    on_exit(fn ->
      Application.put_env(:harness, :sandbox_transport, transport)
      Application.put_env(:harness, :sandbox_checks, checks)
      File.rm_rf!(root)
    end)

    %{root: root}
  end

  defp commit!(root, file, text) do
    File.mkdir_p!(Path.dirname(Path.join(root, file)))
    File.write!(Path.join(root, file), text)
    System.cmd("git", ["-C", root, "add", "-A"], stderr_to_stdout: true)
    # The identity flags: CI's git has none, and a silent commit failure leaves
    # HEAD at the base, which the sandbox check then faithfully runs.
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

    {sha, 0} = System.cmd("git", ["-C", root, "rev-parse", "HEAD"], stderr_to_stdout: true)
    String.trim(sha)
  end

  test "a named check runs against the commit the bundle proves, and records sandbox evidence",
       %{root: root} do
    # The contract's pass rule is report-shaped: a check passes when its suite ran
    # with at least one passing test and no failures. The fixture is a tiny mix
    # project whose suite proves the bundle's content.
    commit!(root, "mix.exs", """
    defmodule SandboxFixture.MixProject do
      use Mix.Project
      def project, do: [app: :sandbox_fixture, version: "0.1.0", deps: []]
    end
    """)

    commit!(root, "test/proof_test.exs", """
    defmodule ProofTest do
      use ExUnit.Case, async: true
      test "the bundle's content is here", do: assert(File.exists?("lib/keep.txt"))
    end
    """)

    commit!(root, "test/test_helper.exs", "ExUnit.start()\n")

    Application.put_env(:harness, :sandbox_checks, %{"proof" => "mix test"})

    record =
      Sandbox.run_check(root, %{"id" => "sb-1", "check" => "proof", "deadline_s" => 120})

    assert record["evidence"] == "sandbox"
    assert record["kind"] == "sandbox"

    assert record["exit"] == 0,
           "the suite failed in the sandbox clone: #{inspect(record, limit: 30)}"

    assert record["sandbox"]["state"] == "passed"
    assert record["sandbox"]["reported"]["tests"] >= 1
    assert record["sandbox"]["runtime"] == "local"
    assert record["sandbox"]["destroyed"] == true

    head =
      String.trim(
        elem(System.cmd("git", ["-C", root, "rev-parse", "HEAD"], stderr_to_stdout: true), 0)
      )

    assert String.contains?(record["command"], String.slice(head, 0, 12))
  end

  test "a failing check is a failure with its report, never a pass without evidence",
       %{root: root} do
    commit!(root, "mix.exs", """
    defmodule SandboxFixture.MixProject do
      use Mix.Project
      def project, do: [app: :sandbox_fixture, version: "0.1.0", deps: []]
    end
    """)

    commit!(root, "test/failing_test.exs", """
    defmodule FailingTest do
      use ExUnit.Case, async: true
      test "nope", do: assert(false)
    end
    """)

    commit!(root, "test/test_helper.exs", "ExUnit.start()\n")

    Application.put_env(:harness, :sandbox_checks, %{"suite" => "mix test"})

    record = Sandbox.run_check(root, %{"id" => "sb-2", "check" => "suite", "deadline_s" => 120})

    assert record["sandbox"]["state"] == "failed"
    assert record["exit"] != 0
    assert record["sandbox"]["reported"]["failures"] >= 1
  end

  test "an unknown check name and an unknown state leave the check out", %{root: root} do
    assert Sandbox.run_check(root, %{"id" => "sb-3", "check" => "no-such-check"}) == nil
  end
end
