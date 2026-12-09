# Check for h1-pool-probe: probing a port must not leave a connection open in the pool.
Code.require_file(Path.join(__DIR__, "_helper_v2.exs"))

defmodule H1.Stub do
  # A single-threaded HTTP listener: one client at a time, each read until its request is whole
  # (or 4 s pass). A connection that never sends anything holds every later client up.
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
        serve(client)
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

tcp_ports = fn ->
  :erlang.ports() |> Enum.count(&(Port.info(&1, :name) == {:name, ~c"tcp_inet"}))
end

{stub, port} = H1.Stub.start()
Application.put_env(:harness, :daemon_pool, port_range: {port, port})
base_dir = Path.join(System.tmp_dir!(), "h1-ghost-#{System.unique_integer([:positive])}")

ghosts = for i <- 1..4, do: Path.join(base_dir, "w#{i}")

before = tcp_ports.()

calls =
  for path <- ghosts do
    t0 = System.monotonic_time(:millisecond)

    result =
      try do
        Harness.Daemons.Pool.ensure_running(path, 12_000)
      catch
        :exit, reason -> {:exit, reason}
      end

    {path, result, System.monotonic_time(:millisecond) - t0}
  end

after_ = tcp_ports.()
Process.exit(stub, :kill)

Check2.report("h1-pool-probe", [
  {"the pool still answers a vanished workspace with workspace_missing",
   fn -> Enum.all?(calls, fn {path, result, _ms} -> match?({:error, {:workspace_missing, ^path}}, result) end) end},
  {"each call returns within 2.5 s against a one-client-at-a-time listener",
   fn -> Enum.all?(calls, fn {_path, _result, ms} -> ms < 2_500 end) end},
  {"no probe connection is left open in the VM (#{after_ - before} more tcp sockets after 4 calls)",
   fn -> after_ - before <= 1 end}
])
