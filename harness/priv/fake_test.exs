# Isolated test: fake SSE server vs real HTTP clients (req/finch/mint).
# Determines whether the :timeout seen in crash_probe is a server framing
# bug or a client/provider behavior. Run: mix run priv/fake_test.exs

defmodule FakeSse do
  @port 18923

  def port, do: @port

  def body do
    c1 =
      ~s(data: {"id":"cr1","object":"chat.completion.chunk","created":1,"model":"fake-model","choices":[{"index":0,"delta":{"role":"assistant","content":"Hel"},"finish_reason":null}]})

    c2 =
      ~s(data: {"id":"cr1","object":"chat.completion.chunk","created":1,"model":"fake-model","choices":[{"index":0,"delta":{"content":"lo!"},"finish_reason":null}]})

    c3 =
      ~s(data: {"id":"cr1","object":"chat.completion.chunk","created":1,"model":"fake-model","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":3,"total_tokens":8}})

    c1 <>
      "\r\n" <>
      c2 <>
      "\r\n" <>
      c3 <>
      "\r\n" <>
      "data: [DONE]\r\n" <> "\r\n"
  end

  def serve(s) do
    _ = recv_req(s)
    b = body()

    chunked =
      Integer.to_string(byte_size(b), 16) <> "\r\n" <> b <> "\r\n0\r\n\r\n"

    :ok =
      :gen_tcp.send(
        s,
        "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\n" <>
          "transfer-encoding: chunked\r\nconnection: close\r\n\r\n" <> chunked
      )

    :gen_tcp.setopts(s, active: true)

    receive do
      {:tcp_closed, ^s} -> :ok
      {:tcp, ^s, _bin} -> wait_closed(s)
    after
      15_000 -> :ok
    end

    :gen_tcp.close(s)
    :ok
  end

  defp wait_closed(s) do
    receive do
      {:tcp_closed, ^s} -> :ok
      {:tcp, ^s, _bin} -> wait_closed(s)
    after
      15_000 -> :ok
    end
  end

  defp recv_req(s) do
    case :gen_tcp.recv(s, 1024) do
      {:ok, bin} ->
        if String.contains?(bin, "\r\n\r\n") do
          bin
        else
          rest = :gen_tcp.recv(s, 65_536)

          case rest do
            {:ok, bin2} -> bin <> bin2
            {:error, _} -> bin
          end
        end

      {:error, reason} ->
        IO.puts("fake: recv error #{inspect(reason)}")
        :gen_tcp.close(s)
        "recv-error"
    end
  end
end

IO.puts("fake SSE on :18923")

{:ok, l} =
  :gen_tcp.listen(FakeSse.port(), [
    :binary,
    active: false,
    packet: :raw,
    reuseaddr: true,
    recbuf: 65_536
  ])

spawn(fn ->
  {:ok, s} = :gen_tcp.accept(l)
  FakeSse.serve(s)
end)

IO.puts("== req/finch (non-stream body read)")

try do
  res =
    Req.post(
      "http://127.0.0.1:#{FakeSse.port()}/v1/chat/completions",
      headers: %{"content-type" => "application/json", "accept" => "text/event-stream"},
      body: ~s({"model":"fake-model","messages":[{"role":"user","content":"hi"}],"stream":true}),
      receive_timeout: 10_000
    )

  IO.puts("status=#{res.status}")
  IO.puts("body=#{res.body |> to_string() |> String.slice(0, 200)}")
  IO.puts("body_bytes=#{res.body |> to_string() |> byte_size()}")
catch
  kind, reason ->
    IO.puts(
      "REQ CRASHED: #{kind} #{Exception.format(kind, reason, __STACKTRACE__) |> String.slice(0, 300)}"
    )
end

IO.puts("holding fake for 90s for manual curl")
Process.sleep(90_000)
IO.puts("fake_test done")
