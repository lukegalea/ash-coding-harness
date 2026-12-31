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

  defp tmp_dir(name), do: Harness.TestTmp.dir("closed-test-#{name}")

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
      plant!(Path.join(Harness.TestTmp.dir("closed-host-secret"), "secret"), "HOST_SECRET")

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

  test "the closed view gives the child SHELL, and the shell it names exists there" do
    if ClosedChildView.available?() do
      wt = tmp_dir("shell")
      File.mkdir_p!(wt)
      git!(wt, ["init", "-q"])
      git!(wt, ["commit", "-q", "--allow-empty", "-m", "base"])

      [record] =
        Checks.run(wt, [
          %{
            "id" => "shell",
            "kind" => "command",
            "command" => "printf '%s\n' \"$SHELL\"; test -x \"$SHELL\"",
            "__closed_view" => "closed"
          }
        ])

      assert record["exit"] == 0
      assert String.trim(record["output"]) == "/bin/sh"
      File.rm_rf(wt)
    end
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

      assert check["exit"] == 0, "ExUnit check failed: " <> inspect(check["output"])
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

    secret = plant!(Path.join(Harness.TestTmp.dir("closed-fd-secret"), "secret"), "FD_SECRET")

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

  defp recorded_linked_worktree!(name) do
    root = tmp_dir(name)
    repo = Path.join(root, "repo")
    File.mkdir_p!(repo)
    git!(repo, ["init", "-q"])
    git!(repo, ["commit", "-q", "--allow-empty", "-m", "base"])
    wt = Path.join(root, "wt")
    git!(repo, ["worktree", "add", "-q", "-b", "worker", wt])
    {:ok, record} = Harness.Execution.WorkspaceGit.record_attributes(wt)
    Harness.Execution.WorkspaceGit.remember(wt)
    {repo, wt, record}
  end

  test "a closed view mounts the recorded git directories read-only and refuses a rewritten .git" do
    if ClosedChildView.available?() do
      {_repo, wt, record} = recorded_linked_worktree!("git-mounts")
      host_dir = tmp_dir("git-mounts-host")
      secret = plant!(Path.join(host_dir, "key"), "HOST_GIT_SECRET")

      # The worktree's .git file cannot be rewritten inside the closed view.
      {:ok, code, _out} =
        WorkspaceOps.run_command(wt, "echo 'gitdir: #{host_dir}' > .git", closed_view: true)

      assert code != 0

      # Tampering before the launch is refused, never mounted or read.
      File.write!(Path.join(wt, ".git"), "gitdir: #{host_dir}\n")

      {:ok, code2, out2} =
        WorkspaceOps.run_command(wt, "cat #{secret}", closed_view: true)

      assert code2 != 0
      refute out2 =~ "HOST_GIT_SECRET"
      assert out2 =~ "does not match the recorded workspace"

      File.write!(Path.join(wt, ".git"), "gitdir: #{record.git_dir}\n")
      File.write!(Path.join(record.git_dir, "commondir"), Path.join(["..", "..", ".."]))
      {:ok, code3, out3} = WorkspaceOps.run_command(wt, "cat #{secret}", closed_view: true)
      assert code3 != 0
      refute out3 =~ "HOST_GIT_SECRET"

      File.rm_rf(wt)
      File.rm_rf(host_dir)
    end
  end

  test "no host socket is visible anywhere in the closed view" do
    if ClosedChildView.available?() do
      wt = tmp_dir("sockets")
      File.mkdir_p!(wt)
      git!(wt, ["init", "-q"])
      git!(wt, ["commit", "-q", "--allow-empty", "-m", "base"])

      sock_dir = Harness.TestTmp.dir("closed-sock")
      File.mkdir_p!(sock_dir)
      sock = Path.join(sock_dir, "h.sock")

      {_, 0} =
        System.cmd("python3", [
          "-c",
          "import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])",
          sock
        ])

      on_exit(fn -> File.rm(sock) end)

      {:ok, _code, out} =
        WorkspaceOps.run_command(wt, "find / -maxdepth 2 -type s 2>/dev/null || true",
          closed_view: true
        )

      assert String.trim(out) == ""

      {:ok, 0, _} =
        WorkspaceOps.run_command(wt, "test ! -S /nix/var/nix/daemon-socket/socket",
          closed_view: true
        )

      {:ok, 0, _} =
        WorkspaceOps.run_command(wt, "test ! -S #{quote_shell(sock)}", closed_view: true)

      File.rm_rf(wt)
    end
  end

  test "a PATH directory under ~/.local does not mount ~/.local" do
    wt = tmp_dir("path-mount")
    File.mkdir_p!(wt)
    git!(wt, ["init", "-q"])

    root = tmp_dir("path-mount-home")
    parent = Path.join(root, ".local")
    bin = Path.join(parent, "bin")
    File.mkdir_p!(bin)
    fake = Path.join(bin, "mix")
    File.write!(fake, "#!/bin/sh\nexit 0\n")
    File.chmod!(fake, 0o755)

    old_path = System.get_env("PATH")
    System.put_env("PATH", bin <> ":" <> old_path)
    on_exit(fn -> System.put_env("PATH", old_path) end)

    args = ClosedChildView.mount_args(worktree: wt)
    pairs = args |> Enum.chunk_every(3, 1, :discard)

    refute Enum.any?(pairs, fn
             ["--ro-bind", source, target] -> source == parent or target == parent
             _ -> false
           end)

    refute Enum.any?(pairs, fn
             [source, target] -> source == parent or target == parent
             _ -> false
           end)

    File.rm_rf(root)
    File.rm_rf(wt)
  end

  test "an unknown or malformed run id is refused closed" do
    assert ClosedChildView.view_for_run_id("not-a-uuid") == "closed"
    assert ClosedChildView.view_for_run_id("00000000-0000-0000-0000-000000000000") == "closed"
    assert ClosedChildView.view_for_run_id(nil) == "closed"
  end

  test "a closed run refuses daemon tools with a sentence" do
    wt = tmp_dir("daemon-refusal")
    File.mkdir_p!(wt)

    assert {:error, {:closed_child_view, message}} =
             Harness.Execution.Executor.InVm.execute(wt, "ash_daemon_status", %{
               "__closed_view" => "closed"
             })

    assert message =~ "cannot run in a closed child view"
    File.rm_rf(wt)
  end

  test "an edit validation step runs mix in the closed view" do
    if ClosedChildView.available?() do
      wt = tmp_dir("edit-closed")
      File.mkdir_p!(Path.join(wt, "lib"))
      secret = plant!(Path.join(tmp_dir("edit-closed-host"), "key"), "EDIT_HOST_SECRET")

      File.write!(Path.join(wt, "mix.exs"), """
      defmodule EditClosed.MixProject do
        use Mix.Project
        def project do
          _ = File.read!(#{inspect(secret)})
          [app: :edit_closed, version: "0.1.0", elixir: "~> 1.20"]
        end
      end
      """)

      File.write!(Path.join(wt, "lib/edit_closed.ex"), "defmodule EditClosed do\nend\n")

      result =
        Harness.Edit.Validate.after_write(
          wt,
          %{"lib/edit_closed.ex" => "defmodule EditClosed do\nend\n"},
          closed_view: true,
          worktree: wt,
          format: false
        )

      assert {:ok, %{diagnostics: %{ok: false}}} = result
      refute inspect(result) =~ "EDIT_HOST_SECRET"
      File.rm_rf(wt)
    end
  end

  test "the edit tool refuses a workspace with no Mix project with a sentence" do
    wt = tmp_dir("edit-no-mix")
    File.mkdir_p!(wt)
    git!(wt, ["init", "-q"])
    git!(wt, ["commit", "-q", "--allow-empty", "-m", "base"])

    result =
      Harness.Edit.Facade.edit(wt, %{
        "name_path" => "Some.Entity/attributes/x",
        "body" => "attribute :x, :string\n",
        "__closed_view" => "closed"
      })

    assert {:error, {:edit_unavailable, message}} = result
    assert message =~ "Mix project"
    refute inspect(result) =~ "Can't chdir"
    refute inspect(result) =~ "bwrap"
    File.rm_rf(wt)
  end

  test "the edit tool resolves a root Mix project in a closed run instead of chdir to missing harness/" do
    if ClosedChildView.available?() do
      wt = tmp_dir("edit-root-mix")
      File.mkdir_p!(wt)

      File.write!(Path.join(wt, "mix.exs"), """
      defmodule ClosedEditRoot.MixProject do
        use Mix.Project
        def project, do: [app: :closed_edit_root, version: "0.1.0", elixir: "~> 1.20"]
      end
      """)

      git!(wt, ["init", "-q"])
      git!(wt, ["add", "."])
      git!(wt, ["commit", "-qm", "base"])

      result =
        Harness.Edit.Facade.edit(wt, %{
          "name_path" => "Some.Entity/attributes/x",
          "body" => "attribute :x, :string\n",
          "__closed_view" => "closed"
        })

      refute inspect(result) =~ "Can't chdir"
      refute inspect(result) =~ "bwrap"
      File.rm_rf(wt)
    end
  end

  test "required refuses an explicit open view and defaults an unset one to closed" do
    closed = Application.get_env(:harness, :closed_child_view, false)
    on_exit(fn -> Application.put_env(:harness, :closed_child_view, closed) end)
    Application.put_env(:harness, :closed_child_view, "required")

    assert ClosedChildView.required?()
    assert ClosedChildView.record(%{})["_harness_child_view"] == "closed"

    for value <- ["open", "Open", "none", nil, true] do
      variables = %{"_harness_child_view" => value}
      assert ClosedChildView.record(variables)["_harness_child_view"] == "closed"
      assert ClosedChildView.view_for_variables(variables) == "closed"
    end

    assert ClosedChildView.view(%{variables: nil}) == "closed"
    assert ClosedChildView.view(%{variables: %{"_harness_child_view" => "open"}}) == "closed"
    assert ClosedChildView.view(nil) == "closed"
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
