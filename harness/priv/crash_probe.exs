# Deterministic probe for the metadata-handle crash.
#
# The stack is driven against a canned OpenAI-compatible SSE stream, in
# three layers:
#
#   RAW     ReqLLM.stream_text + the ToolLoop's own reduce pattern
#   WRAPPED Harness.AI.GuardedReqLLM.stream_text + the same pattern
#   LOOP    AshAi.ToolLoop.stream/2 driven by Enum.reduce, as run/2 does
#
# For each: chunk flow, terminal shape, metadata-handle aliveness, and
# StreamResponse.usage/1 (what the ToolLoop's :finalizing awaits).
#
# The SSE stream is served by priv/fake_sse.py (a separate process). The
# in-VM fake is impossible: this nix-OTP build has a partially pruned
# inet driver — :gen_tcp.setopts/2, :inet.connect, :inet.listen and
# :inet.recv are not exported, and the :gen_tcp listen/accept port dies
# or never delivers data on accepted sockets (verified: curl gets 0 bytes
# forever; finch clients get :timeout). The python fake uses kernel
# sockets; with --network=host the app reaches it on 127.0.0.1.
#
# Run (host):
#   python3 priv/fake_sse.py &
#   env PGPORT=5432 PGDATABASE=harness_dev DB_USER=postgres \
#     ~/.nix-profile/bin/devenv shell -- mix run priv/crash_probe.exs

fake_port = 18_923

defmodule CrashProbe do
  def drive_stream(label, stream) do
    IO.puts("#{label}: driving stream with the ToolLoop reduce pattern")

    cont = fn command ->
      Enumerable.reduce(stream, command, fn chunk, _acc ->
        {:suspend, chunk}
      end)
    end

    result =
      try do
        loop_drive(cont, cont.({:cont, nil}), 0)
      catch
        kind, reason ->
          {:crash, kind, Exception.format(kind, reason, __STACKTRACE__) |> String.slice(0, 300)}
      end

    IO.puts("#{label}: terminal=#{inspect(result) |> String.slice(0, 160)}")
    result
  end

  defp loop_drive(cont, {:suspended, chunk, cont2}, n) do
    type = Map.get(chunk, :type)
    text = Map.get(chunk, :text)

    if n < 8 do
      IO.puts(
        "#{inspect(n + 1)}: type=#{inspect(type)} text=#{inspect(text) |> String.slice(0, 30)}"
      )
    end

    if n > 25 do
      {:loop, "still suspended after 25 resumes (stuck on chunk #{n})"}
    else
      loop_drive(cont, cont2.({:cont, nil}), n + 1)
    end
  end

  defp loop_drive(_cont, other, n) do
    {:terminal, other, n}
  end

  def check_handle(label, response) do
    handle = response.metadata_handle

    alive? = is_pid(handle) and Process.alive?(handle)
    IO.puts("#{label}: metadata_handle=#{inspect(handle)} alive=#{alive?}")

    # Simulates the ToolLoop's :finalizing: it awaits the handle, so the
    # await only runs when the handle is still alive. A dead handle here
    # means :finalizing would crash with (EXIT) no process.
    usage =
      if alive? do
        try do
          {:ok, ReqLLM.StreamResponse.usage(response)}
        catch
          kind, reason ->
            {:crash, kind, Exception.format(kind, reason, __STACKTRACE__) |> String.slice(0, 200)}
        end
      else
        {:dead, ":finalizing await would EXIT"}
      end

    IO.puts("#{label}: usage=#{inspect(usage) |> String.slice(0, 120)}")
    :ok
  end
end

# Wait for the external python fake (started by the runner) to accept.
defmodule FakeWait do
  def wait(port, attempts \\ 30) do
    # Tuple address on purpose: this nix-OTP build has :inet_db pruned,
    # and :gen_tcp.connect/3 with a *string* host crashes in the pruned
    # :inet.mod. Mint (the real client) resolves to a tuple first, which
    # is the working path.
    Enum.reduce_while(1..attempts, nil, fn _n, _acc ->
      case :gen_tcp.connect({127, 0, 0, 1}, port, [], 1_000) do
        {:ok, s} ->
          :gen_tcp.close(s)
          {:halt, :ok}

        {:error, _reason} ->
          Process.sleep(500)
          {:cont, nil}
      end
    end)
    |> case do
      :ok ->
        IO.puts("fake SSE ready on :#{port}")
        :ok

      _ ->
        IO.puts("fake SSE never came up on :#{port} (start priv/fake_sse.py first)")
        exit(:fake_not_ready)
    end
  end
end

FakeWait.wait(fake_port)

spec = %{id: "fake-model", provider: :openai}

opts = [
  base_url: "http://127.0.0.1:#{fake_port}/v1",
  api_key: "fake"
]

messages = [
  %{role: "system", content: "You are terse."},
  %{role: "user", content: "Say hello in one word."}
]

IO.puts("\n================ RAW (ReqLLM direct) ================")

case ReqLLM.stream_text(spec, messages, opts) do
  {:ok, raw} ->
    CrashProbe.drive_stream("RAW", raw.stream)
    CrashProbe.check_handle("RAW", raw)

  {:error, reason} ->
    IO.puts("RAW stream_text failed: #{inspect(reason) |> String.slice(0, 200)}")
end

IO.puts("\n================ WRAPPED (GuardedReqLLM) ================")

case Harness.AI.GuardedReqLLM.stream_text(spec, messages, opts) do
  {:ok, wrapped} ->
    CrashProbe.drive_stream("WRAPPED", wrapped.stream)
    CrashProbe.check_handle("WRAPPED", wrapped)

  {:error, reason} ->
    IO.puts("WRAPPED stream_text failed: #{inspect(reason) |> String.slice(0, 200)}")
end

IO.puts("\n================ TOOLLOOP (vendor, req_llm: ReqLLM) ================")

loop_opts = [
  model: spec,
  req_llm: ReqLLM,
  req_llm_opts: opts,
  max_iterations: 1,
  otp_app: :harness
]

try do
  result =
    AshAi.ToolLoop.stream(messages, loop_opts)
    |> Enum.reduce({nil, nil}, fn
      {:error, reason}, {nil, _} -> {{:error, reason}, nil}
      {:done, result}, acc -> {elem(acc, 0), result}
      _event, acc -> acc
    end)

  IO.puts("TOOLLOOP(ReqLLM): #{inspect(result) |> String.slice(0, 300)}")
catch
  kind, reason ->
    IO.puts(
      "TOOLLOOP(ReqLLM) CRASHED: #{kind} #{Exception.format(kind, reason, __STACKTRACE__) |> String.slice(0, 400)}"
    )
end

IO.puts("\n================ TOOLLOOP (harness GuardedReqLLM) ================")

loop_opts2 = [
  model: spec,
  req_llm: Harness.AI.GuardedReqLLM,
  req_llm_opts: Keyword.put(opts, :caller, "run:probe:1"),
  max_iterations: 1,
  otp_app: :harness
]

try do
  result =
    AshAi.ToolLoop.stream(messages, loop_opts2)
    |> Enum.reduce({nil, nil}, fn
      {:error, reason}, {nil, _} -> {{:error, reason}, nil}
      {:done, result}, acc -> {elem(acc, 0), result}
      _event, acc -> acc
    end)

  IO.puts("TOOLLOOP(Guarded): #{inspect(result) |> String.slice(0, 300)}")
catch
  kind, reason ->
    IO.puts(
      "TOOLLOOP(Guarded) CRASHED: #{kind} #{Exception.format(kind, reason, __STACKTRACE__) |> String.slice(0, 400)}"
    )
end

IO.puts("\nprobe done")
