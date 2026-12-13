# The one scripted stand-in for the model, shared by every full-run test (docs/design/test-suite/engine.md).
# Loaded by test_helper.exs. Synthetic only: nothing reaches a network.
defmodule Harness.TestSupport.ScriptedModel do
  @moduledoc """
  A step's `req_llm:` stand-in, or the `transport:` of `Harness.AI.GuardedReqLLM`, that answers from a script.

  A script is a list of replies, taken in order, one per `stream_text/3` call. When it runs out the model
  answers `"SYNTHETIC: the script ran out"`. Replies:

    * `{:tools, [{id, name, arguments}]}`: the model calls those tools (finish reason `:tool_calls`);
    * `{:text, text}` or a bare `text`: the model answers (`:stop`);
    * `{:length, text}`: a reply that stopped at the output cap (`:length`), the runaway of docs/design/step-lease.md;
    * `{:hold, tag, reply}`: the stream makes no progress until the test releases it. The first time the
      stream is read it sends `{:model_hold, tag, pid, run_id}` to every `subscribe/1`d process and blocks;
      `release/1` (or `send(pid, :release_hold)`) lets it carry on with `reply`. This is the event-driven
      stall: no sleep stands in for "the model is slow", the test decides when it ends (bounded by
      `@hold_cap_ms`, so a test that forgot to release cannot hang a worker for ever);
    * `{:delay, ms, reply}`: `ms` of decode time before the first chunk (scenario time, never a synchroniser);
    * `{:fail, exception}`: one chunk, then the stream raises `exception` (a provider that dropped).

  **Whose script.** A step's model call carries `caller: "run:<run id>:<n>"` (`Harness.AgentRuntime`), so
  `script_for!/2` scripts ONE run and concurrent runs do not steal each other's replies; `script!/1` is the
  shared queue every run without its own script takes from (the single-run tests). `calls/0` and `calls/1`
  list what the model was asked, oldest first.
  """
  use Agent

  @hold_cap_ms 60_000

  # -- script -----------------------------------------------------------------------------------

  @doc "Replaces the shared script and forgets every per-run script, call and subscriber."
  def script!(replies) do
    state = %{global: replies, runs: %{}, calls: [], subscribers: [], holds: []}

    case Process.whereis(__MODULE__) do
      nil -> {:ok, _} = Agent.start(fn -> state end, name: __MODULE__)
      _pid -> Agent.update(__MODULE__, fn _ -> state end)
    end

    :ok
  end

  @doc "The script of one run (by id); it wins over the shared one for that run's calls."
  def script_for!(run_id, replies) when is_binary(run_id) do
    ensure_started()
    Agent.update(__MODULE__, &put_in(&1, [:runs, run_id], replies))
  end

  @doc "Sends `{:model_hold, tag, pid, run_id}` to `pid` whenever a `{:hold, tag, _}` stream starts to wait."
  def subscribe(pid \\ self()) do
    ensure_started()
    Agent.update(__MODULE__, &%{&1 | subscribers: [pid | &1.subscribers]})
  end

  @doc "Lets a held stream (the `pid` of `{:model_hold, _, pid, _}`) carry on."
  def release(pid) when is_pid(pid), do: send(pid, :release_hold)

  @doc "Lets every held stream carry on (a test that failed with calls still held must not leave workers blocked)."
  def release_all do
    if Process.whereis(__MODULE__) do
      for pid <- Agent.get_and_update(__MODULE__, &{&1.holds, %{&1 | holds: []}}),
          do: send(pid, :release_hold)
    end

    :ok
  end

  @doc "Every call so far, oldest first: `%{run: run id | nil, n: the run's nth call, at: monotonic ms, utc: DateTime, reply: the reply's kind, opts: opts}`."
  def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

  @doc "The calls of one run."
  def calls(run_id), do: Enum.filter(calls(), &(&1.run == run_id))

  @doc "When each model call of the run began (UTC), for `Harness.RunInvariants`' `model_calls:`."
  def times(run_id), do: run_id |> calls() |> Enum.map(& &1.utc)

  defp ensure_started do
    if Process.whereis(__MODULE__) == nil, do: script!([])
  end

  # -- the stream_text/3 the stepper (or GuardedReqLLM) calls -----------------------------------

  def stream_text(model, messages, opts) do
    run_id = run_of(caller_of(opts))

    {reply, subscribers} =
      Agent.get_and_update(__MODULE__, fn state ->
        {reply, state} = take(state, run_id)
        n = Enum.count(state.calls, &(&1.run == run_id)) + 1

        call = %{
          run: run_id,
          n: n,
          at: System.monotonic_time(:millisecond),
          utc: DateTime.utc_now(),
          reply: kind(reply),
          opts: opts
        }

        {{reply, state.subscribers}, %{state | calls: [call | state.calls]}}
      end)

    {chunks, finish} = build(reply, run_id, subscribers)

    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 40, output_tokens: 8}, finish_reason: finish}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks,
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new(messages)
     }}
  end

  defp take(state, run_id) do
    case state.runs do
      %{^run_id => [reply | rest]} when is_binary(run_id) ->
        {reply, put_in(state, [:runs, run_id], rest)}

      %{^run_id => []} when is_binary(run_id) ->
        {{:text, "SYNTHETIC: the script ran out"}, state}

      _ ->
        case state.global do
          [reply | rest] -> {reply, %{state | global: rest}}
          [] -> {{:text, "SYNTHETIC: the script ran out"}, state}
        end
    end
  end

  # Straight from the stepper the caller is an option; behind `Harness.AI.GuardedReqLLM` (which keeps it out of
  # req_llm's own options) it rides in the telemetry metadata.
  defp caller_of(opts) do
    Keyword.get(opts, :caller) ||
      case Keyword.get(opts, :telemetry) do
        telemetry when is_list(telemetry) ->
          telemetry |> Keyword.get(:extra_metadata, %{}) |> Map.get(:caller)

        _ ->
          nil
      end
  end

  defp run_of("run:" <> rest), do: rest |> String.split(":", parts: 2) |> hd()
  defp run_of(_caller), do: nil

  defp kind({:tools, _}), do: :tools
  defp kind({:text, _}), do: :text
  defp kind(text) when is_binary(text), do: :text
  defp kind({:length, _}), do: :length
  defp kind({:hold, _, inner}), do: {:hold, kind(inner)}
  defp kind({:delay, _, inner}), do: {:delay, kind(inner)}
  defp kind({:fail, _}), do: :fail

  # {chunks, finish_reason}
  defp build({:tools, calls}, _run, _subs) do
    chunks =
      calls
      |> Enum.with_index()
      |> Enum.map(fn {{id, name, arguments}, i} ->
        ReqLLM.StreamChunk.tool_call(name, arguments, %{id: id, index: i})
      end)

    {chunks, :tool_calls}
  end

  defp build({:text, text}, _run, _subs), do: {[ReqLLM.StreamChunk.text(text)], :stop}
  defp build(text, run, subs) when is_binary(text), do: build({:text, text}, run, subs)
  defp build({:length, text}, _run, _subs), do: {[ReqLLM.StreamChunk.text(text)], :length}

  defp build({:fail, error}, _run, _subs) do
    {Stream.concat(
       [ReqLLM.StreamChunk.text("partial ")],
       Stream.map([:fail], fn _ -> raise error end)
     ), :stop}
  end

  defp build({:delay, ms, inner}, run, subs) do
    {chunks, finish} = build(inner, run, subs)
    {before_first(chunks, fn -> Process.sleep(ms) end), finish}
  end

  defp build({:hold, tag, inner}, run, subs) do
    {chunks, finish} = build(inner, run, subs)

    {before_first(chunks, fn ->
       me = self()
       Agent.update(__MODULE__, &%{&1 | holds: [me | &1.holds]})
       for pid <- subs, do: send(pid, {:model_hold, tag, self(), run})

       receive do
         :release_hold -> :ok
       after
         @hold_cap_ms -> :ok
       end
     end), finish}
  end

  # `effect` runs when the stream is first read (in the process that reads it), then the chunks follow.
  defp before_first(chunks, effect) do
    Stream.resource(
      fn ->
        effect.()
        Enum.to_list(chunks)
      end,
      fn
        [] -> {:halt, []}
        all -> {all, []}
      end,
      fn _ -> :ok end
    )
  end
end
