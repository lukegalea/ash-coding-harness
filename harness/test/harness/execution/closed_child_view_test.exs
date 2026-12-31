# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.ClosedChildViewTest do
  use ExUnit.Case, async: false

  alias Harness.Execution.{ChildEnv, ClosedChildView}
  alias Harness.Mission.{Checks, ExUnitCheck, WorkspaceOps}

  @moduletag timeout: 180_000

  setup do
    previous = Application.get_env(:harness, :closed_child_view_probe)
    Application.put_env(:harness, :closed_child_view_probe, nil)
    ClosedChildView.probe(true)
    on_exit(fn -> restore_probe(previous) end)
    :ok
  end

  defp restore_probe(nil), do: Application.put_env(:harness, :closed_child_view_probe, nil)
  defp restore_probe(value), do: Application.put_env(:harness, :closed_child_view_probe, value)

  defp tmp_dir(name),
    do: Path.join(System.tmp_dir!(), "closed-test-#{name}-#{System.unique_integer([:positive])}")

  defp git!(dir, args) do
    {out, 0} =
      System.cmd(
        "git",
        ["-C", dir, "-c", "user.name=t", "-c", "user.email=t@example.com" | args],
        stderr_to_stdout: true
      )

    String.trim(out)
  end

  defp write_commit_project!(dir, test_source, dep_repo \\ nil) do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.mkdir_p!(Path.join(dir, "test"))
    File.write!(Path.join(dir, ".gitignore"), "deps/\n_build/\n")

    deps =
      if dep_repo do
        "[{:closed_dep, git: \"file://#{dep_repo}\"}]"
      else
        "[]"
      end

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule ClosedProject.MixProject do
      use Mix.Project
      def project do
        [app: :closed_project, version: "0.1.0", elixir: "~> 1.20", deps: #{deps}]
      end
      def application, do: [extra_applications: [:logger]]
    end
    """)

    File.write!(Path.join(dir, "lib/closed_project.ex"), """
    defmodule ClosedProject do
      def value, do: #{if dep_repo, do: "ClosedDep.value()", else: ":ok"}
    end
    """)

    File.write!(Path.join(dir, "test/test_helper.exs"), "ExUnit.start()\n")
    File.write!(Path.join(dir, "test/closed_test.exs"), test_source)
    git!(dir, ["init", "-q"])
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-qm", "base"])
    dir
  end

  defp dep_project!(dir) do
    File.mkdir_p!(Path.join(dir, "lib"))

    File.write!(Path.join(dir, "mix.exs"), """
    defmodule ClosedDep.MixProject do
      use Mix.Project
      def project, do: [app: :closed_dep, version: "0.1.0", elixir: "~> 1.20"]
    end
    """)

    File.write!(Path.join(dir, "lib/closed_dep.ex"), """
    defmodule ClosedDep do
      def value, do: :ok
    end
    """)

    git!(dir, ["init", "-q"])
    git!(dir, ["add", "."])
    git!(dir, ["commit", "-qm", "dep"])
    dir
  end

  defp plant!(path, text) do
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    on_exit(fn -> File.rm(path) end)
    path
  end

  defp listener do
    {:ok, socket} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}])

    {:ok, port} = :inet.port(socket)
    on_exit(fn -> :gen_tcp.close(socket) end)
    port
  end

  defp closed_env(worktree, extra \\ []) do
    ChildEnv.for_child([closed_view: true, worktree: worktree] ++ extra)
  end

  defp run_in_closed_shell(worktree, outer) do
    full = "cd #{worktree} && sh -c #{quote_shell(outer)} 2>&1"
    System.cmd("/bin/sh", ["-c", full], env: closed_env(worktree), stderr_to_stdout: true)
  end

  defp quote_shell(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  defp probe_paths!(worktree, listener_port, db_port) do
    home =
      plant!(
        Path.join(
          System.user_home!(),
          ".closed-view-planted-#{System.unique_integer([:positive])}"
        ),
        "HOME_SECRET"
      )

    other = tmp_dir("other")
    File.mkdir_p!(other)
    other_file = plant!(Path.join(other, "secret"), "OTHER_SECRET")

    host_secret =
      plant!(
        Path.join(System.tmp_dir!(), "closed-host-secret-#{System.unique_integer([:positive])}"),
        "HOST_SECRET"
      )

    File.ln_s!(host_secret, Path.join(worktree, "leak"))
    config = Path.expand("../../../config/runtime.exs", __DIR__)
    host_pid = System.pid()
    {home, other_file, config, host_pid, listener_port, db_port}
  end

  defp shell_probe(home, other_file, config, host_pid, listener_port, db_port) do
    """
    test ! -e #{quote_shell(home)} &&
    test ! -e #{quote_shell(other_file)} &&
    test ! -e #{quote_shell(config)} &&
    ! cat leak >/dev/null 2>&1 &&
    test ! -e /proc/#{host_pid} &&
    ! python3 -c 'import socket; s=socket.create_connection(("127.0.0.1",#{listener_port}),1)' 2>/dev/null &&
    ! python3 -c 'import socket; s=socket.create_connection(("127.0.0.1",#{db_port}),1)' 2>/dev/null &&
    ! grep -r SYNTHETIC_PARENT_SECRET /proc/[0-9]*/environ 2>/dev/null &&
    test ! -e /tmp/.s.PGSQL.* &&
    echo CLOSED_OK
    """
  end

  test "a check runs in the closed view" do
    if ClosedChildView.available?() do
      wt = tmp_dir("check")
      File.mkdir_p!(wt)
      git!(wt, ["init", "-q"])
      git!(wt, ["commit", "-q", "--allow-empty", "-m", "base"])
      port = listener()
      db_port = String.to_integer(System.get_env("PGPORT", "5432"))
      paths = probe_paths!(wt, port, db_port)

      cmd =
        shell_probe(elem(paths, 0), elem(paths, 1), elem(paths, 2), elem(paths, 3), port, db_port)

      [record] =
        Checks.run(wt, [
          %{"id" => "closed", "kind" => "command", "command" => cmd, "__closed_view" => "closed"}
        ])

      assert record["exit"] == 0
      assert record["output"] =~ "CLOSED_OK"
      File.rm_rf(wt)
    end
  end

  test "a workspace command runs in the closed view" do
    if ClosedChildView.available?() do
      wt = tmp_dir("workspace")
      File.mkdir_p!(wt)
      git!(wt, ["init", "-q"])
      git!(wt, ["commit", "-q", "--allow-empty", "-m", "base"])
      port = listener()
      db_port = String.to_integer(System.get_env("PGPORT", "5432"))
      paths = probe_paths!(wt, port, db_port)

      cmd =
        shell_probe(elem(paths, 0), elem(paths, 1), elem(paths, 2), elem(paths, 3), port, db_port)

      assert {:ok, 0, output} = WorkspaceOps.run_command(wt, cmd, closed_view: true)
      assert output =~ "CLOSED_OK"
      File.rm_rf(wt)
    end
  end

  test "the test tool and a Mix project with fetched dependencies run in the closed view" do
    if ClosedChildView.available?() do
      root = tmp_dir("mix")
      dep = dep_project!(Path.join(root, "dep"))
      wt = write_commit_project!(Path.join(root, "proj"), "", dep)

      {out, 0} =
        System.cmd("mix", ["deps.get"],
          cd: wt,
          env: [{"MIX_ENV", "test"}],
          stderr_to_stdout: true
        )

      _ = out
      git!(wt, ["add", "."])
      git!(wt, ["commit", "-qm", "lock", "--allow-empty"])

      port = listener()
      db_port = String.to_integer(System.get_env("PGPORT", "5432"))
      paths = probe_paths!(wt, port, db_port)
      {home, other_file, config, host_pid, listener_port, db_port} = paths
      secret_env = System.get_env("SYNTHETIC_PARENT_SECRET")

      test_source = """
      defmodule ClosedTest do
        use ExUnit.Case
        test "closed view hides the host" do
          assert ClosedProject.value() == :ok
          assert System.get_env("HOME") == "/home/ash"
          refute File.exists?(#{inspect(home)})
          refute File.exists?(#{inspect(other_file)})
          refute File.exists?(#{inspect(config)})
          refute File.exists?("/proc/#{host_pid}")
          assert Path.wildcard("/tmp/.s.PGSQL.*") == []
          refute File.exists?(#{inspect(Path.join(wt, "leak"))})
          assert {:error, _} = :gen_tcp.connect({127, 0, 0, 1}, #{listener_port}, [:binary], 1000)
          assert {:error, _} = :gen_tcp.connect({127, 0, 0, 1}, #{db_port}, [:binary], 1000)

          envs =
            for path <- Path.wildcard("/proc/[0-9]*/environ"),
                {:ok, body} <- [File.read(path)],
                do: body

          refute Enum.any?(envs, &String.contains?(&1, "SYNTHETIC_PARENT_SECRET"))
          assert is_nil(System.get_env("SYNTHETIC_PARENT_SECRET"))
          _ = #{inspect(secret_env)}
        end
      end
      """

      File.write!(Path.join(wt, "test/closed_test.exs"), test_source)
      git!(wt, ["add", "test/closed_test.exs"])
      git!(wt, ["commit", "-qm", "closed test"])
      base = git!(wt, ["rev-parse", "HEAD"])

      check =
        ExUnitCheck.run(wt, %{
          "id" => "closed-exunit",
          "suite" => "unit",
          "test" => "test/closed_test.exs::closed view hides the host",
          "base" => base,
          "__closed_view" => "closed"
        })

      assert check["exit"] == 0
      assert is_map(check["results"])
      assert check["output"] =~ "1 passed"

      [record] =
        Checks.run(wt, [
          %{
            "id" => "mix-test",
            "kind" => "command",
            "command" => "mix test",
            "__closed_view" => "closed"
          }
        ])

      assert record["exit"] == 0
      assert record["output"] =~ "1 passed"
      File.rm_rf(root)
    end
  end

  test "a task's setup runs before the closed view and can reach the network" do
    if ClosedChildView.available?() do
      wt = tmp_dir("setup")
      File.mkdir_p!(wt)
      port = listener()

      command =
        "python3 -c 'import socket; s=socket.create_connection((\"127.0.0.1\",#{port}),2); s.sendall(b\"GET /setup HTTP/1.0\\r\\n\\r\\n\"); print(\"SETUP_OK\")'"

      assert :ok = Harness.Drive.Setup.run(wt, command, 10)
      File.rm_rf(wt)
    end
  end

  test "a child with an inherited descriptor cannot read the host file" do
    wt = tmp_dir("fd")
    File.mkdir_p!(wt)
    git!(wt, ["init", "-q"])

    secret =
      plant!(
        Path.join(System.tmp_dir!(), "closed-fd-secret-#{System.unique_integer([:positive])}"),
        "FD_SECRET"
      )

    full = "exec 3<#{secret}; cd #{wt} && sh -c 'cat <&3' 2>&1"
    {out, code} = System.cmd("/bin/sh", ["-c", full], env: closed_env(wt), stderr_to_stdout: true)

    assert code != 0
    refute out =~ "FD_SECRET"
    File.rm_rf(wt)
  end

  test "the closed view never falls back when the host cannot provide it" do
    previous = Application.get_env(:harness, :closed_child_view_probe)

    Application.put_env(:harness, :closed_child_view_probe, %{
      available: false,
      mechanism: nil,
      reason: "synthetic refusal"
    })

    on_exit(fn -> Application.put_env(:harness, :closed_child_view_probe, previous) end)
    wt = tmp_dir("refuse")
    File.mkdir_p!(wt)
    full = "cd #{wt} && sh -c 'echo RAN' 2>&1"
    {out, code} = System.cmd("/bin/sh", ["-c", full], env: closed_env(wt), stderr_to_stdout: true)

    assert code == 126
    assert out =~ "closed child view refused to run"
    refute out =~ "RAN"
    File.rm_rf(wt)
  end

  test "the setting is off by default and on under the strict profile" do
    strict = Application.get_env(:harness, :strict_profile, false)
    closed = Application.get_env(:harness, :closed_child_view, false)

    on_exit(fn ->
      Application.put_env(:harness, :strict_profile, strict)
      Application.put_env(:harness, :closed_child_view, closed)
    end)

    Application.put_env(:harness, :strict_profile, false)
    Application.put_env(:harness, :closed_child_view, false)
    assert ClosedChildView.record(%{})["_harness_child_view"] == "open"

    Application.put_env(:harness, :strict_profile, true)
    assert ClosedChildView.record(%{})["_harness_child_view"] == "closed"
  end
end
