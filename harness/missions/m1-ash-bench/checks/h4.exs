# Check for h4-ghost-workspace: a vanished workspace fails fast with a clear reason; a live listener is left alone.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

defmodule H4.Stub do
  # A listener that answers the pool's status probe as a ready daemon, one process per client.
  def start do
    {:ok, listener} =
      :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}, backlog: 64])

    {:ok, port} = :inet.port(listener)
    pid = spawn(fn -> loop(listener) end)
    :ok = :gen_tcp.controlling_process(listener, pid)
    {pid, port}
  end

  defp loop(listener) do
    case :gen_tcp.accept(listener, 60_000) do
      {:ok, client} ->
        handler = spawn(fn -> receive(do: (:go -> serve(client))) end)
        :ok = :gen_tcp.controlling_process(client, handler)
        send(handler, :go)
        loop(listener)

      _ ->
        :ok
    end
  end

  defp serve(client) do
    case drain(client, "") do
      "" ->
        :gen_tcp.close(client)

      _request ->
        body = ~s({"jsonrpc":"2.0","id":1,"result":{"status":"ready"}})

        :gen_tcp.send(
          client,
          "HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: #{byte_size(body)}\r\n" <>
            "connection: close\r\n\r\n" <> body
        )

        :gen_tcp.close(client)
    end
  end

  defp drain(client, acc) do
    case :gen_tcp.recv(client, 0, 4_000) do
      {:ok, data} ->
        acc = acc <> data

        case String.split(acc, "\r\n\r\n", parts: 2) do
          [head, rest] ->
            want =
              case Regex.run(~r/content-length:\s*(\d+)/i, head) do
                [_, n] -> String.to_integer(n)
                _ -> 0
              end

            if byte_size(rest) >= want, do: acc, else: drain(client, acc)

          _ ->
            drain(client, acc)
        end

      _ ->
        acc
    end
  end
end

free_port = fn ->
  {:ok, l} = :gen_tcp.listen(0, [:binary, ip: {127, 0, 0, 1}])
  {:ok, p} = :inet.port(l)
  :gen_tcp.close(l)
  p
end

timed = fn fun ->
  t0 = System.monotonic_time(:millisecond)

  result =
    try do
      fun.()
    catch
      :exit, reason -> {:exit, reason}
    end

  {result, System.monotonic_time(:millisecond) - t0}
end

base = Path.join(System.tmp_dir!(), "h4-#{System.unique_integer([:positive])}")
ghost_a = Path.join(base, "ghost-a")
ghost_b = Path.join(base, "ghost-b")
real = Path.join(base, "real")
File.mkdir_p!(Path.join(real, "harness"))

# A: no listener on the port, the workspace is gone
port_a = free_port.()
Application.put_env(:harness, :daemon_pool, port_range: {port_a, port_a}, boot_timeout_ms: 3_000)
{res_a, ms_a} = timed.(fn -> Harness.Daemons.Pool.ensure_running(ghost_a, 12_000) end)

# B: a live ready listener (not this workspace's daemon) on the port, the workspace is gone
{stub, port_b} = H4.Stub.start()
Application.put_env(:harness, :daemon_pool, port_range: {port_b, port_b}, boot_timeout_ms: 3_000)
{res_b, ms_b} = timed.(fn -> Harness.Daemons.Pool.ensure_running(ghost_b, 12_000) end)
stub_alive? = Process.alive?(stub)
Process.exit(stub, :kill)

# C: the workspace exists (an empty project that cannot boot a daemon): not reported as missing
port_c = free_port.()
Application.put_env(:harness, :daemon_pool, port_range: {port_c, port_c}, boot_timeout_ms: 3_000)
{res_c, _ms_c} = timed.(fn -> Harness.Daemons.Pool.ensure_running(real, 12_000) end)
Harness.Daemons.Pool.stop_for(real)
File.rm_rf(base)

Check2.report("h4-ghost-workspace", [
  {"a vanished workspace on a free port is reported as workspace_missing",
   fn -> match?({:error, {:workspace_missing, ^ghost_a}}, res_a) end},
  {"... and within 2 s, not after the boot timeout (took #{ms_a} ms)", fn -> ms_a < 2_000 end},
  {"a vanished workspace on a port with a live listener is reported as workspace_missing",
   fn -> match?({:error, {:workspace_missing, ^ghost_b}}, res_b) end},
  {"... within 2 s (took #{ms_b} ms)", fn -> ms_b < 2_000 end},
  {"... and the live foreign listener is left alone", fn -> stub_alive? end},
  {"a workspace that exists is not reported as missing", fn -> not match?({:error, {:workspace_missing, _}}, res_c) end}
])
