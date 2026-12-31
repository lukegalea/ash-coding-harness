defmodule Harness.Execution.StrictProfileTest do
  @moduledoc """
  The strict tool lane: the flag refuses the free-form shell and
  `mix eval`, and a strict child runs in a cleaned environment — the session's
  variables stay out.
  """
  use ExUnit.Case, async: false

  alias Harness.Execution.StrictProfile

  setup do
    off = Application.get_env(:harness, :strict_profile, false)
    env = System.get_env("STRICT_CANARY")
    System.put_env("STRICT_CANARY", "secret-session-value")
    StrictProfile.set(true)

    on_exit(fn ->
      StrictProfile.set(off)

      if env,
        do: System.put_env("STRICT_CANARY", env),
        else: System.delete_env("STRICT_CANARY")
    end)

    %{root: Harness.TestTmp.dir("strict-profile")}
  end

  test "the shell tool is refused with the way back named", %{root: root} do
    assert {:error, {:strict_profile, refusal}} =
             Harness.Tools.Kit.execute(root, "shell", %{"command" => "echo hi"})

    assert refusal =~ "catalog verbs only"
  end

  test "the flag off, the shell runs" do
    StrictProfile.set(false)
    assert StrictProfile.refusal("shell") == nil
    refute StrictProfile.refused_verb?("mix.eval")
  end

  test "mix eval is refused by per-command admission", %{root: root} do
    assert {:error, {:run_contract, refusal}} =
             Harness.Action.Run.run(root, %{"verb" => "mix.eval", "params" => %{"code" => "1"}})

    assert refusal =~ "refuses mix.eval"
  end

  test "a strict child runs in a cleaned environment: the session's variables stay out",
       %{root: root} do
    # `git status` is a declared catalog verb; its child must not see the canary.
    File.mkdir_p!(root)
    System.cmd("git", ["-C", root, "init", "-q", "-b", "main"], stderr_to_stdout: true)

    assert {:ok, %{output: output}} =
             Harness.Action.Run.run(root, %{"verb" => "git.status", "params" => %{}})

    refute String.contains?(output, "secret-session-value")
  end

  test "the strict child environment is the clean list plus extra values" do
    entries =
      Harness.Execution.ChildEnv.for_child(
        closed_view: false,
        env: %{"PATH" => "/bin", "HOME" => "/home/x", "STRICT_CANARY" => "v"},
        extra: [{"MIX_ENV", "test"}]
      )
      |> Map.new()

    assert String.ends_with?(entries["PATH"], ":/bin")
    assert entries["HOME"] == "/home/x"

    expected_tmpdir =
      Harness.Execution.ChildEnv.strict_vars(%{"PATH" => "/bin", "HOME" => "/home/x"})
      |> Map.new()
      |> Map.fetch!("TMPDIR")

    assert entries["TMPDIR"] == expected_tmpdir
    assert entries["LANG"] == "C.UTF-8"
    assert entries["TERM"] == "dumb"
    assert entries["MIX_ENV"] == "test"
    assert entries["STRICT_CANARY"] == nil
  end
end
