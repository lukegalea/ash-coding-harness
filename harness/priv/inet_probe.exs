# In-app TCP capability probe: the nix-OTP inet driver is partially pruned
# (setopts/2, :inet.listen, :inet.connect are gone) and passive data
# delivery appears broken. Determines what a loopback fake SSE server can
# use from *this* toolchain. Run: mix run priv/inet_probe.exs

IO.puts("== app inet exports ==")

IO.puts("gen_tcp.connect/2: #{function_exported?(:gen_tcp, :connect, 2)}")

IO.puts("gen_tcp.connect/3: #{function_exported?(:gen_tcp, :connect, 3)}")

IO.puts("gen_tcp.recv/2: #{function_exported?(:gen_tcp, :recv, 2)}")

IO.puts("gen_tcp.recv/3: #{function_exported?(:gen_tcp, :recv, 3)}")

IO.puts("gen_tcp.setopts/2: #{function_exported?(:gen_tcp, :setopts, 2)}")

IO.puts("inet.recv/3: #{function_exported?(:inet, :recv, 3)}")

IO.puts("inet.connect/2: #{function_exported?(:inet, :connect, 2)}")

IO.puts("\n== test A: passive accepted socket, blocking recv ==")

{:ok, l1} =
  :gen_tcp.listen(18930, [:binary, active: false, packet: :raw, reuseaddr: true])

spawn(fn ->
  case :gen_tcp.accept(l1) do
    {:ok, s} ->
      case :gen_tcp.recv(s, 100, 8000) do
        {:ok, d} -> IO.puts("PASSIVE recv OK: #{inspect(d)}")
        {:error, reason} -> IO.puts("PASSIVE recv error: #{inspect(reason)}")
      end

      :gen_tcp.close(s)

    {:error, reason} ->
      IO.puts("PASSIVE accept error: #{inspect(reason)}")
  end
end)

case :gen_tcp.connect("127.0.0.1", 18930) do
  {:ok, c1} ->
    :gen_tcp.send(c1, "ping")
    Process.sleep(10_000)
    :gen_tcp.close(c1)

  {:error, reason} ->
    IO.puts("PASSIVE client connect error: #{inspect(reason)}")
end

IO.puts("\n== test B: active:true listener, inherited on accepted socket? ==")

{:ok, l2} =
  :gen_tcp.listen(18931, [:binary, active: true, packet: :raw, reuseaddr: true])

me = self()

spawn(fn ->
  case :gen_tcp.accept(l2) do
    {:ok, s} -> send(me, {:accepted, s})
    {:error, reason} -> send(me, {:accept_err, inspect(reason)})
  end
end)

case :gen_tcp.connect("127.0.0.1", 18931) do
  {:ok, c2} ->
    :gen_tcp.send(c2, "hello")

    receive do
      {:accepted, s2} ->
        receive do
          {:tcp, ^s2, d} -> IO.puts("ACTIVE inheritance OK: #{inspect(d)}")
          {:tcp_closed, ^s2} -> IO.puts("ACTIVE: closed before data")
          {:tcp_err, ^s2, reason} -> IO.puts("ACTIVE tcp_err: #{inspect(reason)}")
          other -> IO.puts("ACTIVE unexpected: #{inspect(other)}")
        after
          8000 -> IO.puts("ACTIVE inheritance BROKEN: no data in 8s")
        end

        :gen_tcp.close(s2)

      {:accept_err, msg} ->
        IO.puts("ACTIVE accept err: #{msg}")
    after
      8000 -> IO.puts("ACTIVE: no accept in 8s")
    end

    :gen_tcp.close(c2)

  {:error, reason} ->
    IO.puts("ACTIVE client connect error: #{inspect(reason)}")
end

IO.puts("\ninet_probe done")
