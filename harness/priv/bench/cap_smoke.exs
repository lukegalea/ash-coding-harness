# Two-call smoke of the reasoning cap through the harness's own transport.
#
#   HARNESS_REASONING_CAP=1200 mix run priv/bench/cap_smoke.exs
#
# Call 1 asks for reasoning well past the cap and a tool call (the loop's request shape: a streamed
# tool-calling request); call 2 is trivial. Each goes through `Harness.AI.GuardedReqLLM.stream_text`
# with the runtime's model, options and the version's cap, under a STRING caller so the attempts are
# journaled (`model_calls`); the rows are printed at the end: a capped attempt (`cap_hit`, the estimate)
# and its thinking-off retry (provider usage, `reasoning_tokens`). Nothing here writes a run.
cfg = Application.get_env(:harness, Harness.AgentRuntime, [])
model = Keyword.fetch!(cfg, :model)
base_opts = Keyword.get(cfg, :req_llm_opts, [])
transport = Keyword.get(cfg, :req_llm, Harness.AI.GuardedReqLLM)

{:ok, cap} = Harness.AI.ReasoningCap.for_version(%{key: "coder-bench-wall"})
IO.puts("cap from the environment: #{inspect(cap)}")

if cap == nil,
  do:
    (
      IO.puts("HARNESS_REASONING_CAP is not set; refusing")
      System.halt(2)
    )

tool =
  ReqLLM.Tool.new!(
    name: "report",
    description: "Report the final answer.",
    parameter_schema: [answer: [type: :string, required: true, doc: "the final answer"]],
    callback: fn _args -> {:ok, "recorded"} end
  )

stamp = System.os_time(:second)

prompts = [
  {"smoke:cap-#{stamp}-1",
   "How many ways can a 3x10 board be tiled with 1x2 dominoes? Work it out carefully with a recurrence, " <>
     "check the result a second way (a transfer-matrix argument), and only then call the `report` tool with the number."},
  {"smoke:cap-#{stamp}-2", "Call the `report` tool with the answer ok."}
]

run = fn {caller, prompt} ->
  started = System.monotonic_time(:millisecond)

  opts =
    base_opts
    |> Keyword.merge(caller: caller, reasoning_cap: cap, tools: [tool])

  case transport.stream_text(model, [ReqLLM.Context.user(prompt)], opts) do
    {:ok, %ReqLLM.StreamResponse{stream: stream, metadata_handle: handle}} ->
      acc =
        Enum.reduce(stream, %{content: 0, thinking: 0, tool_calls: 0}, fn chunk, acc ->
          case chunk.type do
            :content -> %{acc | content: acc.content + 1}
            :thinking -> %{acc | thinking: acc.thinking + 1}
            :tool_call -> %{acc | tool_calls: acc.tool_calls + 1}
            _ -> acc
          end
        end)

      meta =
        if is_pid(handle),
          do:
            (try do
               ReqLLM.StreamResponse.MetadataHandle.await(handle, 10_000)
             catch
               _, _ -> %{}
             end),
          else: %{}

      ms = System.monotonic_time(:millisecond) - started

      IO.puts(
        "SMOKE #{caller} #{ms}ms chunks=#{inspect(acc)} finish=#{inspect(Map.get(meta, :finish_reason))} usage=#{inspect(Map.get(meta, :usage))}"
      )

    other ->
      IO.puts("SMOKE #{caller} ERROR #{inspect(other, limit: 5)}")
  end
end

Enum.each(prompts, run)
Process.sleep(1_500)

owner = Harness.Execution.Identity.owner_actor()
since = DateTime.from_unix!(stamp - 5)

rows =
  Harness.ModelCall
  |> Ash.Query.filter_input(%{started_at: %{greater_than: since}})
  |> Ash.Query.select([
    :caller,
    :attempt,
    :status,
    :error,
    :cap_hit,
    :reasoning_cap,
    :reasoning_est,
    :finish_reason,
    :duration_us,
    :usage,
    :started_at
  ])
  |> Ash.Query.sort(started_at: :asc)
  |> Ash.read!(actor: owner)
  |> Enum.filter(&(&1.caller in Enum.map(prompts, fn {c, _} -> c end)))

Enum.each(rows, fn r ->
  IO.puts(
    "ROW " <>
      inspect(
        %{
          caller: r.caller,
          attempt: r.attempt,
          status: r.status,
          cap: r.reasoning_cap,
          cap_hit: r.cap_hit,
          est: r.reasoning_est,
          finish: r.finish_reason,
          ms: div(r.duration_us || 0, 1000),
          error: r.error,
          usage: r.usage
        },
        limit: :infinity,
        printable_limit: 400
      )
  )
end)
