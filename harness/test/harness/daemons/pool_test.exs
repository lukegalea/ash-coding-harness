defmodule Harness.Daemons.PoolTest do
  @moduledoc """
  Pool robustness against ghost workspaces.

  A vanished worktree must fail fast with a clear reason, and a live
  listener that merely shares the port (a foreign daemon, or a test stub)
  must never be killed: the kill is double-gated on the daemon's /proc cwd
  matching the workspace path.
  """
  use ExUnit.Case, async: false

  alias Harness.Daemons.Pool
  alias Harness.Execution.ChildEnv
  alias Harness.Execution.StrictProfile

  setup_all do
    # Tests run without the app booted (test_helper); the pool is an app
    # child and its registry writes go through the repo (unit suite runs
    # against the migrated test database, config/test.exs).
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  test "ensure_running on a vanished worktree fails fast" do
    # The default range, explicitly: test order is shuffled and the other
    # test reconfigures the range.
    Application.put_env(:harness, :daemon_pool, port_range: {4100, 4119})

    path = ghost_path()

    started = System.monotonic_time(:millisecond)

    assert {:error, {:workspace_missing, ^path}} = Pool.ensure_running(path, 5_000)

    # The pre-fix behaviour burned the full boot timeout (900s in
    # acceptance) in wait_ready probing a port nothing would ever bind.
    assert System.monotonic_time(:millisecond) - started < 5_000
  end

  test "a live foreign listener on the port is left alone" do
    Application.put_env(:harness, :daemon_pool, port_range: {4321, 4329})

    {pid, port} = spawn_ready_stub(4321)
    on_exit(fn -> Process.exit(pid, :kill) end)

    path = ghost_path()

    # The pool settles on the live port, sees :ready, and the worktree is
    # gone: it must fail with a clear reason without killing the foreign
    # daemon (its /proc cwd does not match the ghost path).
    assert {:error, {:workspace_missing, ^path}} = Pool.ensure_running(path, 5_000)

    assert Process.alive?(pid), "a foreign listener must not be killed"
    assert port == 4321
  end

  test "a spawned daemon runs under ChildEnv and in its own process view; stop kills the outer pid" do
    saved_pool = Application.get_env(:harness, :daemon_pool)
    saved_strict = Application.get_env(:harness, :strict_profile, false)

    env_names = ["PATH", "HARNESS_MODEL_KEY", "PLANE_API_TOKEN", "SYNTH_PLAIN"]
    saved_env = for name <- env_names, do: {name, System.get_env(name)}

    on_exit(fn ->
      if saved_pool,
        do: Application.put_env(:harness, :daemon_pool, saved_pool),
        else: Application.delete_env(:harness, :daemon_pool)

      StrictProfile.set(saved_strict)

      for {name, old} <- saved_env do
        if old, do: System.put_env(name, old), else: System.delete_env(name)
      end
    end)

    System.put_env("HARNESS_MODEL_KEY", "syn-pool-harness-key")
    System.put_env("PLANE_API_TOKEN", "syn-pool-plane-token")
    System.put_env("SYNTH_PLAIN", "syn-pool-plain")
    base_path = System.get_env("PATH") || ""

    dir = Harness.TestTmp.dir("pool-launch")
    File.mkdir_p!(dir)
    iso = ChildEnv.isolation()
    beam_pid = System.pid()
    profiles = if iso.available, do: [false, true], else: [false]

    for strict? <- profiles do
      StrictProfile.set(strict?)
      worktree = Path.join(dir, "wt-#{strict?}")
      harness_dir = Path.join(worktree, "harness")
      fakebin = Path.join(dir, "bin-#{strict?}")
      seen_file = Path.join(dir, "seen-#{strict?}.txt")
      proc_file = Path.join(dir, "proc-#{strict?}.txt")
      marker = Path.join(dir, "marker-#{strict?}.txt")
      File.mkdir_p!(harness_dir)
      File.mkdir_p!(fakebin)
      File.write!(marker, "pool probe\n")

      mix = Path.join(fakebin, "mix")

      File.write!(
        mix,
        """
        #!/bin/sh
        env | sort > #{shq(seen_file)}
        if [ -d /proc/#{beam_pid} ]; then echo visible > #{shq(proc_file)}; else echo hidden > #{shq(proc_file)}; fi
        exec tail -f #{shq(marker)}
        """
      )

      File.chmod!(mix, 0o755)
      {:ok, sock} = :gen_tcp.listen(0, ip: {127, 0, 0, 1}, reuseaddr: true)
      {:ok, free_port} = :inet.port(sock)
      :gen_tcp.close(sock)

      Application.put_env(:harness, :daemon_pool, %{
        port_range: {free_port, free_port},
        boot_timeout_ms: 50,
        unready_timeout_ms: 600_000,
        heartbeat_seconds: 3600,
        idle_ttl_seconds: 3600
      })

      System.put_env("PATH", fakebin <> ":" <> base_path)

      try do
        assert {:ok, port} = Pool.ensure_running(worktree, 10_000)
        # A tick from the old heartbeat interval must not reap a daemon that
        # is merely unready during its short boot probe.
        send(Process.whereis(Pool), :tick)
        Process.sleep(100)
        assert wait_for(fn -> File.exists?(seen_file) and File.exists?(proc_file) end, 5_000)

        seen =
          seen_file
          |> File.read!()
          |> String.split("\n", trim: true)
          |> Enum.map(fn line ->
            case String.split(line, "=", parts: 2) do
              [k, v] -> {k, v}
              _ -> {line, ""}
            end
          end)
          |> Map.new()

        refute Map.has_key?(seen, "HARNESS_MODEL_KEY")
        refute Map.has_key?(seen, "PLANE_API_TOKEN")

        assert Map.get(seen, "SYNTH_PLAIN") ==
                 if(strict?, do: nil, else: "syn-pool-plain")

        assert String.trim(File.read!(proc_file)) ==
                 if(iso.available, do: "hidden", else: "visible")

        pidfile = Path.join(System.tmp_dir!(), "harness-daemon-#{port}.pid")
        assert wait_for(fn -> File.exists?(pidfile) end, 5_000)
        outer = pidfile |> File.read!() |> String.trim() |> String.to_integer()
        assert outer > 1
        assert File.exists?("/proc/#{outer}")
        assert File.read_link("/proc/#{outer}/cwd") == {:ok, harness_dir}
        probe_ok = wait_for(fn -> pids_with(marker) != [] end, 5_000)
        assert probe_ok, daemon_probe_diagnostic(port, outer, marker)

        System.put_env("PATH", base_path)
        assert :ok = Pool.stop_for(worktree)

        assert wait_for(
                 fn -> not File.exists?("/proc/#{outer}") and pids_with(marker) == [] end,
                 5_000
               )

        refute File.exists?(pidfile)
        assert Pool.port_for(worktree) == nil
      after
        System.put_env("PATH", base_path)
        StrictProfile.set(saved_strict)
        for pid <- pids_with(marker), do: System.cmd("kill", ["-9", pid])

        try do
          Pool.stop_for(worktree)
        rescue
          _ -> :ok
        end
      end
    end
  end

  defp daemon_probe_diagnostic(port, outer, marker) do
    log_path = Path.join(System.tmp_dir!(), "harness-daemon-#{port}.log")

    log =
      case File.read(log_path) do
        {:ok, text} ->
          text
          |> String.split("\n")
          |> Enum.take(-80)
          |> Enum.join("\n")

        {:error, reason} ->
          "<unreadable: #{inspect(reason)}>"
      end

    """
    daemon process with marker #{marker} did not appear within 5000 ms
    outer pid #{outer} alive: #{File.exists?("/proc/#{outer}")}
    pids with marker: #{inspect(pids_with(marker))}
    daemon log #{log_path}:
    #{log}
    """
  end

  defp ghost_path do
    path = Harness.TestTmp.dir("harness-pool-test")

    File.mkdir_p!(Path.join(path, "harness"))
    File.rm_rf!(path)
    path
  end

  # A minimal HTTP stub answering the pool's probe (POST / with a
  # JSON-RPC ash_daemon_status call): a 200 whose body contains "ready" is
  # the pool's :ready condition. Loops on re-accept so it survives the
  # Process.alive? assertion.
  defp spawn_ready_stub(port) do
    {:ok, socket} =
      :gen_tcp.listen(port, [
        :binary,
        active: false,
        reuseaddr: true,
        ip: {127, 0, 0, 1}
      ])

    pid = spawn(fn -> loop_accept(socket) end)
    {pid, port}
  end

  defp loop_accept(socket) do
    case :gen_tcp.accept(socket, 10_000) do
      {:ok, client} ->
        # Serve each client in its own process so a silent connection (a
        # bare connect) cannot hold up the next probe.
        handler = spawn(fn -> receive(do: (:go -> serve(client))) end)
        :ok = :gen_tcp.controlling_process(client, handler)
        send(handler, :go)
        loop_accept(socket)

      _ ->
        :ok
    end
  end

  defp serve(client) do
    case drain_request(client) do
      "" ->
        :gen_tcp.close(client)

      _request ->
        body = ~s({"jsonrpc":"2.0","id":1,"result":{"status":"ready"}})

        :gen_tcp.send(
          client,
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\n" <>
            "content-length: #{byte_size(body)}\r\nconnection: close\r\n\r\n" <> body
        )

        :gen_tcp.close(client)
    end
  end

  defp drain_request(client, acc \\ "") do
    case :gen_tcp.recv(client, 0, 5_000) do
      {:ok, data} ->
        acc = acc <> data

        # Read the whole request, headers and content-length body: closing
        # with unread bytes makes the kernel send RST and the client loses
        # the response.
        case String.split(acc, "\r\n\r\n", parts: 2) do
          [head, rest] ->
            want =
              case Regex.run(~r/content-length:\s*(\d+)/i, head) do
                [_, n] -> String.to_integer(n)
                _ -> 0
              end

            if byte_size(rest) >= want, do: acc, else: drain_request(client, acc)

          _ ->
            drain_request(client, acc)
        end

      _ ->
        acc
    end
  end

  defp shq(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  defp wait_for(fun, timeout) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_wait_for(fun, deadline)
  end

  defp do_wait_for(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(50)
        do_wait_for(fun, deadline)
    end
  end

  defp pids_with(marker) do
    for path <- Path.wildcard("/proc/[0-9]*/cmdline"),
        {:ok, binary} <- [File.read(path)],
        String.contains?(binary, marker),
        do: path |> Path.dirname() |> Path.basename()
  end
end
