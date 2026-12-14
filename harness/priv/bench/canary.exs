# Endpoint canary: three tiny calls through the run loop's configured
# transport. The interleaved clause A/B runs it before every ticket, so a fire
# aborts when the endpoint cannot answer a short prompt instead of writing a
# pair whose two arms saw different endpoints.
#
#   devenv shell -- bash -c 'cd harness && mix run priv/bench/canary.exs'
#
# Exits 0 only when all three calls complete with a non-empty answer and a
# terminal finish reason. A mission-scale collapse under long contexts is not
# this script's claim; it is the stall census's.
cfg = Application.get_env(:harness, Harness.AgentRuntime, [])
model = Keyword.fetch!(cfg, :model)
transport = Keyword.get(cfg, :req_llm, Harness.AI.GuardedReqLLM)

# The runtime's own request options (`Harness.AgentRuntime` hands them to every call of a run): the local
# model's `base_url` and key, the cloud model's key and provider pin. Without them the canary asks the
# provider's default endpoint, which a local arm has no key for (every local interleaved
# fire would have aborted on its first canary).
base_opts = Keyword.get(cfg, :req_llm_opts, [])

finish = fn handle ->
  if is_pid(handle) do
    try do
      %{finish_reason: reason} = ReqLLM.StreamResponse.MetadataHandle.await(handle, 5_000)
      reason
    rescue
      _ -> :stop
    catch
      _, _ -> :stop
    end
  else
    :stop
  end
end

call = fn n ->
  started = System.monotonic_time(:millisecond)

  try do
    case transport.stream_text(
           model,
           [ReqLLM.Context.user("Reply with the single word: ok (#{n})")],
           Keyword.merge(base_opts,
             caller: :canary,
             total_timeout: 45_000,
             stream_idle_timeout: 20_000
           )
         ) do
      {:ok, %ReqLLM.StreamResponse{stream: stream, metadata_handle: handle}} ->
        text = Enum.reduce(stream, "", fn chunk, acc -> acc <> (Map.get(chunk, :text) || "") end)
        reason = finish.(handle)
        ms = System.monotonic_time(:millisecond) - started
        ok = String.trim(text) != "" and reason in [:stop, "stop"]

        IO.puts(
          "CANARY #{if ok, do: "PASS", else: "FAIL"} call=#{n} #{ms}ms finish=#{inspect(reason)}"
        )

        ok

      {:error, reason} ->
        IO.puts("CANARY FAIL call=#{n} error=#{inspect(reason)}")
        false

      other ->
        IO.puts("CANARY FAIL call=#{n} unexpected=#{inspect(other)}")
        false
    end
  rescue
    error ->
      IO.puts("CANARY FAIL call=#{n} raised=#{Exception.message(error)}")
      false
  catch
    kind, reason ->
      IO.puts("CANARY FAIL call=#{n} #{kind}=#{inspect(reason)}")
      false
  end
end

results = for n <- 1..3, do: call.(n)
System.halt(if Enum.all?(results), do: 0, else: 1)
