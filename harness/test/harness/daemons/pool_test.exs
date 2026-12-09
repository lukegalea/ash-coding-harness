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
end
