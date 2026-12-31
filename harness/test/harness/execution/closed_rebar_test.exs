# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.ClosedRebarTest do
  use ExUnit.Case, async: false

  alias Harness.Execution.{ClosedChildView, WorkspaceGit}
  alias Harness.Mission.WorkspaceOps

  setup do
    root = Harness.TestTmp.dir("closed-rebar")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)
    %{root: root}
  end

  test "finds Rebar 3 for this Elixir/OTP and names the install command when missing",
       %{root: root} do
    old = {System.get_env("MIX_HOME"), System.get_env("HEX_HOME")}
    mix_home = Path.join(root, "mix-home")
    key = ClosedChildView.mix_toolchain_key()
    rebar = Path.join([mix_home, "elixir", key, "rebar3"])
    hex = Path.join([mix_home, "archives", "hex-1.0.0", "hex-1.0.0", "ebin", "hex.app"])
    File.mkdir_p!(Path.dirname(rebar))
    File.mkdir_p!(Path.dirname(hex))
    File.write!(hex, "app")
    System.put_env("MIX_HOME", mix_home)
    System.put_env("HEX_HOME", Path.join(root, "hex-home"))

    on_exit(fn ->
      if elem(old, 0),
        do: System.put_env("MIX_HOME", elem(old, 0)),
        else: System.delete_env("MIX_HOME")

      if elem(old, 1),
        do: System.put_env("HEX_HOME", elem(old, 1)),
        else: System.delete_env("HEX_HOME")
    end)

    File.write!(rebar, "#!/bin/sh\nexit 0\n")
    File.chmod!(rebar, 0o755)

    assert ClosedChildView.package_toolchain_problems() == []

    assert {"MIX_REBAR3", "/cache/mix/elixir/#{key}/rebar3"} in ClosedChildView.standard_cache_env()

    File.rm!(rebar)
    [problem] = ClosedChildView.package_toolchain_problems() |> Enum.filter(&(&1 =~ "Rebar"))
    assert problem =~ "Rebar 3 for Elixir"
    assert problem =~ "mix local.rebar --force"

    File.rm!(hex)
    [rebar_problem, hex_problem] = ClosedChildView.package_toolchain_problems()
    assert rebar_problem =~ "Rebar 3"
    assert hex_problem =~ "Hex is missing"
    assert hex_problem =~ "mix local.hex --force"
  end

  # A real `mix test` child inside the closed view; a developer may opt out
  # on a host that cannot provide one with HARNESS_SKIP_CLOSED_VIEW_TESTS=1
  # (never in CI or a required view).
  @tag :closed_view
  test "mix test runs in the closed view on a project with a Rebar dependency and an empty ~/.mix",
       %{root: root} do
    if match?({:ok, _, _}, ClosedChildView.rebar3()) and ClosedChildView.hex_archive() != nil do
      host_mix = ClosedChildView.mix_home()
      host_hex = ClosedChildView.hex_home()
      old = {System.get_env("HOME"), System.get_env("MIX_HOME"), System.get_env("HEX_HOME")}

      empty_home = Path.join(root, "empty-home")
      File.mkdir_p!(Path.join(empty_home, ".mix"))
      System.put_env("HOME", empty_home)
      System.put_env("MIX_HOME", host_mix)
      System.put_env("HEX_HOME", host_hex)

      on_exit(fn ->
        {home, mix, hex} = old
        if home, do: System.put_env("HOME", home), else: System.delete_env("HOME")
        if mix, do: System.put_env("MIX_HOME", mix), else: System.delete_env("MIX_HOME")
        if hex, do: System.put_env("HEX_HOME", hex), else: System.delete_env("HEX_HOME")
      end)

      project = rebar_project!(root)
      assert {:ok, 0, out} = WorkspaceOps.run_command(project, "mix test", closed_view: true)
      assert out =~ "Compiling my_rebar_dep"
      assert out =~ "Result: 1 passed"
    else
      # The host has no Rebar/Hex for this OTP; the refusal path is covered above.
      :ok
    end
  end

  test "the closed view mounts only Mix archives/toolchain and the Hex cache, never hex.config",
       %{root: root} do
    if match?({:ok, _, _}, ClosedChildView.rebar3()) and ClosedChildView.hex_archive() != nil and
         ClosedChildView.available?() do
      host_mix = ClosedChildView.mix_home()
      host_hex = ClosedChildView.hex_home()
      key = ClosedChildView.mix_toolchain_key()
      old = {System.get_env("HOME"), System.get_env("MIX_HOME"), System.get_env("HEX_HOME")}

      mix_home = Path.join(root, "mix-home")
      File.mkdir_p!(Path.join(mix_home, "elixir"))
      File.cp_r!(Path.join(host_mix, "archives"), Path.join(mix_home, "archives"))
      toolchain = Path.join([mix_home, "elixir", key])
      File.mkdir_p!(toolchain)
      File.cp!(Path.join([host_mix, "elixir", key, "rebar3"]), Path.join(toolchain, "rebar3"))
      File.chmod!(Path.join(toolchain, "rebar3"), 0o755)
      File.write!(Path.join(mix_home, "mix-secret"), "MIX_SECRET\n")

      hex_home = Path.join(root, "hex-home")
      File.mkdir_p!(Path.join(hex_home, "packages"))

      for file <- ["cache.bin", "cache.ets"], File.exists?(Path.join(host_hex, file)) do
        File.cp!(Path.join(host_hex, file), Path.join(hex_home, file))
      end

      File.write!(Path.join(hex_home, "hex.config"), "FAKE_HEX_KEY\n")

      empty_home = Path.join(root, "empty-home")
      File.mkdir_p!(Path.join(empty_home, ".mix"))
      System.put_env("HOME", empty_home)
      System.put_env("MIX_HOME", mix_home)
      System.put_env("HEX_HOME", hex_home)

      on_exit(fn ->
        {home, mix, hex} = old
        if home, do: System.put_env("HOME", home), else: System.delete_env("HOME")
        if mix, do: System.put_env("MIX_HOME", mix), else: System.delete_env("MIX_HOME")
        if hex, do: System.put_env("HEX_HOME", hex), else: System.delete_env("HEX_HOME")
      end)

      project = rebar_project!(root)
      assert {:ok, 0, out} = WorkspaceOps.run_command(project, "mix test", closed_view: true)
      assert out =~ "Result: 1 passed"

      probe = """
      if [ -e /cache/hex/hex.config ] || [ -e #{hex_home}/hex.config ] ||
         [ -e /cache/mix/mix-secret ] || [ -e #{mix_home}/mix-secret ]; then
        echo LEAK
        exit 1
      fi
      if grep -R -q FAKE_HEX_KEY /cache /home 2>/dev/null; then
        echo KEY_VISIBLE
        exit 1
      fi
      echo clean
      """

      assert {:ok, 0, "clean\n"} = WorkspaceOps.run_command(project, probe, closed_view: true)
    else
      :ok
    end
  end

  test "submit refuses the closed view when Rebar or Hex is missing, naming the install command",
       %{root: root} do
    if ClosedChildView.available?() do
      old = {System.get_env("MIX_HOME"), System.get_env("HEX_HOME")}
      mix_home = Path.join(root, "empty-mix-home")
      File.mkdir_p!(mix_home)
      System.put_env("MIX_HOME", mix_home)
      System.put_env("HEX_HOME", Path.join(root, "empty-hex-home"))

      on_exit(fn ->
        if elem(old, 0),
          do: System.put_env("MIX_HOME", elem(old, 0)),
          else: System.delete_env("MIX_HOME")

        if elem(old, 1),
          do: System.put_env("HEX_HOME", elem(old, 1)),
          else: System.delete_env("HEX_HOME")
      end)

      task = """
      ---
      title: Rebar refusal
      test: true
      scope:
      - lib/**
      ---
      Do nothing.
      """

      assert {:error, [message]} =
               Harness.Drive.submit(task,
                 repo: root,
                 variables: %{"_harness_child_view" => "closed"}
               )

      assert message =~ "Rebar 3 for Elixir"
      assert message =~ "mix local.rebar --force"
      assert message =~ "Hex is missing"
      assert message =~ "mix local.hex --force"
    end
  end

  defp rebar_project!(root) do
    project = Path.join(root, "rebar-check")
    File.mkdir_p!(Path.join(project, "lib"))
    File.mkdir_p!(Path.join(project, "test"))
    File.mkdir_p!(Path.join(project, "deps/my_rebar_dep/src"))
    File.mkdir_p!(Path.join(project, "deps/my_rebar_dep/ebin"))

    File.write!(Path.join(project, "mix.exs"), """
    defmodule RebarCheck.MixProject do
      use Mix.Project
      def project do
        [app: :rebar_check, version: "0.1.0", elixir: "~> 1.20",
         deps: [{:my_rebar_dep, path: "deps/my_rebar_dep"}]]
      end
      def application, do: [extra_applications: [:logger]]
    end
    """)

    File.write!(Path.join(project, "lib/rebar_check.ex"), "defmodule RebarCheck do\nend\n")
    File.write!(Path.join(project, "test/test_helper.exs"), "ExUnit.start()\n")

    File.write!(Path.join(project, "test/rebar_test.exs"), """
    defmodule RebarCheckTest do
      use ExUnit.Case
      test "the rebar dependency compiles and runs" do
        assert :my_rebar_dep.hello() == :ok
      end
    end
    """)

    File.write!(
      Path.join(project, "deps/my_rebar_dep/rebar.config"),
      "{erl_opts, [debug_info]}.\n"
    )

    File.write!(Path.join(project, "deps/my_rebar_dep/src/my_rebar_dep.app.src"), """
    {application, my_rebar_dep, [
      {description, "tiny rebar fixture"},
      {vsn, "0.1.0"},
      {modules, [my_rebar_dep]},
      {registered, []},
      {applications, [kernel, stdlib]}
    ]}.
    """)

    File.write!(Path.join(project, "deps/my_rebar_dep/src/my_rebar_dep.erl"), """
    -module(my_rebar_dep).
    -export([hello/0]).
    hello() -> ok.
    """)

    for args <- [
          ["init", "-q", "-b", "main"],
          ["add", "-A"],
          ["-c", "user.name=t", "-c", "user.email=t@example.com", "commit", "-qm", "base"]
        ] do
      {_, 0} = System.cmd("git", ["-C", project | args], stderr_to_stdout: true)
    end

    WorkspaceGit.remember(project)
    project
  end
end
