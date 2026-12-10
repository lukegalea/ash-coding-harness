defmodule RawProbe do
  def drive(cont, state, n) do
    case state do
      {:suspended, chunk, cont2} ->
        type = Map.get(chunk, :type)
        text = Map.get(chunk, :text)

        if n <= 4 do
          IO.puts(
            "  CHUNK #{n} type=#{inspect(type)} text=#{inspect(text) |> String.slice(0, 60)}"
          )
        end

        RawProbe.drive(cont, cont2.({:cont, nil}), n + 1)

      other ->
        {:result, other, n}
    end
  end

  def go(label, stream) do
    cont = fn command ->
      Enumerable.reduce(stream, command, fn chunk, _acc -> {:suspend, chunk} end)
    end

    IO.puts("#{label}: starting")

    try do
      {shape, val, n} = RawProbe.drive(cont, cont.({:cont, nil}), 1)

      IO.puts(
        "#{label}: DONE shape=#{shape} chunks=#{n} val=#{inspect(val) |> String.slice(0, 120)}"
      )
    rescue
      e ->
        IO.puts("#{label}: RAISED #{inspect(e) |> String.slice(0, 300)}")
    end
  end
end

version = %{model_profile: "default"}

{:ok, loop_opts} = Harness.AgentRuntime.loop_options(version, %{id: "smoke"}, "smoke:probe")

model = Keyword.get(loop_opts, :model)
opts = Keyword.get(loop_opts, :req_llm_opts)

messages = [
  %{role: "system", content: "You are terse."},
  %{role: "user", content: "Say hello in one word."}
]

IO.puts("=== RAW req_llm stream")

{:ok, raw} = ReqLLM.stream_text(model, messages, Keyword.delete(opts, :caller))
RawProbe.go("RAW", raw.stream)

IO.puts("=== HARNESS wrapped stream (GuardedReqLLM)")

{:ok, wrapped} = Harness.AI.GuardedReqLLM.stream_text(model, messages, opts)
RawProbe.go("WRAPPED", wrapped.stream)
