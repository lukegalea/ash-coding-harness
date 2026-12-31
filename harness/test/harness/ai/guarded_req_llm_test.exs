defmodule Harness.AI.GuardedReqLLMTest.Transport do
  @moduledoc """
  Stands in for `ReqLLM` as `Harness.AI.GuardedReqLLM`'s `transport:`. Each `stream_text/3` call takes the
  next scripted behaviour and records the options it was given. Synthetic only; nothing reaches a network.

    * `:stall`: a stream that makes no progress until its `:total_timeout` runs out, then fails the way
      req_llm does (a `ReqLLM.Error.API.Stream` whose cause is a `Timeout`). A call that carries no
      limit fails at once with the vendor's idle timeout, so the test does not hang;
    * `{:fail, error}`: a stream that raises `error` after its first chunk;
    * `{:runaway, text}`: a finished stream whose reply stopped at the output cap (`finish_reason: :length`);
    * `{:no_tool_call, text}`: a finished stream the provider reports as a tool call (`finish_reason:
      :tool_calls`) that carries one thinking chunk and no tool call;
    * `{:hang, _}`: a stream whose first chunk never arrives (the connect/TTFB casualty);
    * `{:slow, ms, text}`: a call that makes its request, takes `ms` to decode and then answers `text`;
    * `{:error, reason}`: `stream_text/3` returns `{:error, reason}` at once (the request was refused
      before a stream);
    * `{:tools, calls}` / `{:text, text}`: a finished stream (`{id, name, arguments}` calls);
    * `{:reasoning, n, text}`: `n` five-byte thinking chunks, then the answer text.
  """
  use Agent

  alias ReqLLM.Error.API.{Stream, Timeout}

  def script!(behaviours) do
    case Process.whereis(__MODULE__) do
      nil -> {:ok, _} = Agent.start(fn -> %{script: behaviours, calls: []} end, name: __MODULE__)
      _pid -> Agent.update(__MODULE__, fn _ -> %{script: behaviours, calls: []} end)
    end

    :ok
  end

  @doc "The options of each call so far, oldest first."
  def calls, do: Agent.get(__MODULE__, &Enum.reverse(&1.calls))

  def stream_text(model, messages, opts) do
    behaviour =
      Agent.get_and_update(__MODULE__, fn %{script: script, calls: calls} = state ->
        {next, rest} =
          case script do
            [next | rest] -> {next, rest}
            [] -> {{:text, "SYNTHETIC: the script ran out"}, []}
          end

        {next, %{state | script: rest, calls: [opts | calls]}}
      end)

    stream_text(behaviour, model, messages, opts)
  end

  defp stream_text({:error, _reason} = refused, _model, _messages, _opts), do: refused

  defp stream_text(behaviour, model, messages, opts) do
    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 40, output_tokens: 8}, finish_reason: finish(behaviour)}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: stream(behaviour, opts),
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new(messages)
     }}
  end

  defp finish({:tools, _}), do: :tool_calls
  defp finish({:no_tool_call, _}), do: :tool_calls
  defp finish({:runaway, _}), do: :length
  defp finish(_), do: :stop

  defp stream(:stall, opts) do
    Elixir.Stream.resource(
      fn -> :ok end,
      fn :ok ->
        # a stream cut off by whichever limit its attempt carries (an idle limit a test can wait out is
        # at most a second; the watchdog's default is two minutes); the step lease is not waited out
        case {Keyword.fetch(opts, :stream_idle_timeout), Keyword.fetch(opts, :total_timeout)} do
          {{:ok, idle}, _} when idle <= 1_000 ->
            Process.sleep(min(idle, 1_000))

            raise Stream,
              reason: "stream failed",
              cause: Timeout.exception(kind: :stream_idle, timeout: idle)

          {_, {:ok, limit}} ->
            Process.sleep(min(limit, 1_000))

            raise Stream,
              reason: "stream failed",
              cause: Timeout.exception(kind: :total, timeout: limit)

          {_, :error} ->
            raise Stream,
              reason: "stream failed",
              cause: Timeout.exception(kind: :stream_idle, timeout: 900_000)
        end
      end,
      fn _ -> :ok end
    )
  end

  defp stream({:fail, error}, _opts) do
    Elixir.Stream.concat(
      [ReqLLM.StreamChunk.text("partial ")],
      Elixir.Stream.map([:fail], fn _ -> raise error end)
    )
  end

  defp stream({:text, text}, _opts), do: [ReqLLM.StreamChunk.text(text)]
  defp stream({:runaway, text}, _opts), do: [ReqLLM.StreamChunk.text(text)]
  defp stream({:no_tool_call, text}, _opts), do: [ReqLLM.StreamChunk.thinking(text)]

  defp stream({:hang, _}, _opts) do
    # The first chunk never arrives: the drain's reduce blocks forever, and only the
    # first-chunk deadline (killing the drain task) can end it. Elixir.Stream spelled
    # out: `Stream` here is aliased to ReqLLM.Error.API.Stream.
    Elixir.Stream.unfold(:hang, fn acc ->
      Process.sleep(:infinity)
      {ReqLLM.StreamChunk.text("never"), acc}
    end)
  end

  defp stream({:trickle, gap_ms, text}, _opts) do
    # A healthy stream: the first chunk is immediate, then chunks keep coming, the whole
    # taking longer than the first-chunk deadline.
    Elixir.Stream.map(1..4, fn i ->
      if i > 1, do: Process.sleep(gap_ms)
      if i == 4, do: ReqLLM.StreamChunk.text(text), else: ReqLLM.StreamChunk.thinking("w")
    end)
  end

  defp stream({:slow, ms, text}, _opts) do
    Elixir.Stream.resource(
      fn ->
        Process.sleep(ms)
        [ReqLLM.StreamChunk.text(text)]
      end,
      fn
        [] -> {:halt, []}
        chunks -> {chunks, []}
      end,
      fn _ -> :ok end
    )
  end

  defp stream({:reasoning, n, text}, _opts) do
    List.duplicate(ReqLLM.StreamChunk.thinking("word "), n) ++ [ReqLLM.StreamChunk.text(text)]
  end

  defp stream({:tools, calls}, _opts) do
    calls
    |> Enum.with_index()
    |> Enum.map(fn {{id, name, arguments}, i} ->
      ReqLLM.StreamChunk.tool_call(name, arguments, %{id: id, index: i})
    end)
  end
end

defmodule Harness.AI.GuardedReqLLMTest do
  @moduledoc """
  A model stream that stops answering is abandoned at the stall limit and asked again, within the same step:
  bounded, journaled one row per attempt (`stalled: true` on the ones cut off), and without the step ever
  seeing the failed attempt (so it records exactly what a clean call records). Plus one real req_llm request
  against a loopback server that goes silent, to hold the vendor's `total_timeout` knob to its promise.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Run.Stepper
  alias Harness.AI.GuardedReqLLM
  alias Harness.AI.GuardedReqLLMTest.Transport
  alias Harness.Execution.{AgentVersion, Identity, Run, StepLease}
  alias Harness.Repo
  alias Harness.Telemetry.Writer

  @owner Identity.owner_actor()
  @stall_ms 60
  @lease_margin 30_000

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    unless table?("model_calls") do
      raise "harness test database is not migrated (model_calls missing): run `mix ecto.migrate`"
    end

    Harness.Telemetry.attach()
    :ok
  end

  setup do
    guarded = Application.get_env(:harness, GuardedReqLLM, [])
    lease = Application.get_env(:harness, StepLease, [])

    on_exit(fn ->
      Application.put_env(:harness, GuardedReqLLM, guarded)
      Application.put_env(:harness, StepLease, lease)
    end)

    use_transport(stall_ms: @stall_ms)
    :ok
  end

  defp use_transport(opts) do
    Application.put_env(:harness, GuardedReqLLM, Keyword.put(opts, :transport, Transport))
  end

  defp caller, do: "run:#{Ecto.UUID.generate()}:1"

  defp call(caller),
    do:
      GuardedReqLLM.stream_text(%{id: "x/y", provider: :openrouter}, [ReqLLM.Context.user("hi")],
        caller: caller
      )

  describe "stream_text/3" do
    test "a stalled attempt is cut off at the limit and asked again; the caller sees only the answer" do
      Transport.script!([:stall, {:text, "the answer"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      started = System.monotonic_time(:millisecond)
      assert {:ok, response} = call(caller)
      elapsed = System.monotonic_time(:millisecond) - started

      assert elapsed >= @stall_ms
      assert [%{type: :content, text: "the answer"}] = Enum.to_list(response.stream)

      # Both attempts have a retry left behind them, so both carry the limit; each names its attempt
      # for the telemetry.
      assert [first, second] = Transport.calls()
      assert first[:total_timeout] == @stall_ms
      assert second[:total_timeout] == @stall_ms
      assert get_in(first, [:telemetry, :extra_metadata, :attempt]) == 1
      assert get_in(second, [:telemetry, :extra_metadata, :attempt]) == 2
      assert get_in(first, [:telemetry, :extra_metadata, :caller]) == caller

      assert [one, two] = rows(caller)
      assert {one.attempt, one.status, one.stalled} == {1, :failed, true}
      assert one.error =~ "total"
      assert {two.attempt, two.status, two.stalled} == {2, :completed, false}
      assert two.output.output_text == "the answer"
    end

    test "attempts are bounded; the last carries no stall limit (only what is left of the step lease) and its failure is raised as before" do
      Transport.script!([:stall, :stall, :stall, {:text, "never asked"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert_raise ReqLLM.Error.API.Stream, fn -> call(caller) end

      assert [one, two, three] = Transport.calls()
      assert one[:total_timeout] == @stall_ms
      assert two[:total_timeout] == @stall_ms
      # the last attempt carries only what is left of the step's lease, never the stall limit
      assert three[:total_timeout] > @stall_ms
      assert three[:total_timeout] <= StepLease.ms() - @lease_margin

      assert [1, 2, 3] = rows(caller) |> Enum.map(& &1.attempt)
      assert Enum.all?(rows(caller), &(&1.status == :failed and &1.stalled))
    end

    test "a failure that is not a stall is not asked again" do
      error = %ReqLLM.Error.API.Stream{reason: "stream dropped", cause: :closed}
      Transport.script!([{:fail, error}, {:text, "never asked"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert_raise ReqLLM.Error.API.Stream, fn -> call(caller) end

      assert [_only] = Transport.calls()
      assert [row] = rows(caller)
      assert {row.status, row.stalled} == {:failed, false}
    end

    test "a transport that refuses the request logs how large it was, once" do
      reason = {:refused, "quota"}
      Transport.script!([{:error, reason}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      log =
        ExUnit.CaptureLog.capture_log(fn ->
          assert {:error, ^reason} = call(caller)
        end)

      assert log =~ "model call gave up"
      assert log =~ "request "
      assert log =~ "0 tools"

      assert [_only] = Transport.calls()
      assert [row] = rows(caller)
      assert row.status == :failed
    end

    test "an inactivity limit is carried as the idle timeout: the attempt is not cut at it by a total limit" do
      use_transport(stall_ms: @stall_ms, stall: :idle, attempts: 2)
      Transport.script!([:stall, {:text, "the answer"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert [%{type: :content, text: "the answer"}] = Enum.to_list(response.stream)

      # attempt 1 is limited by silence (its total is what is left of the lease); the last attempt is not
      assert [first, last] = Transport.calls()
      assert first[:stream_idle_timeout] == @stall_ms
      assert first[:total_timeout] > @stall_ms
      assert first[:total_timeout] <= StepLease.ms() - @lease_margin
      refute last[:stream_idle_timeout] == @stall_ms

      assert [one, two] = rows(caller)

      assert {one.status, one.stalled, two.status, two.stalled} ==
               {:failed, true, :completed, false}

      assert one.error =~ "stream_idle"
    end

    test "no attempt may run past the step's lease: every attempt is held to what is left of it" do
      Application.put_env(:harness, StepLease, ms: 40_000)
      Transport.script!([:stall, :stall, {:text, "the answer"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, _response} = call(caller)

      assert [first, second, third] = Transport.calls()
      limit = 40_000 - @lease_margin
      assert first[:total_timeout] == @stall_ms
      assert second[:total_timeout] == @stall_ms
      assert third[:total_timeout] <= limit
      assert third[:total_timeout] > limit - 5_000
    end

    test "a retry is not started when less than the minimum is left of the lease" do
      Application.put_env(:harness, StepLease, ms: @lease_margin + 4_000)
      Transport.script!([:stall, {:text, "never asked"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert_raise ReqLLM.Error.API.Stream, fn -> call(caller) end

      assert [_only] = Transport.calls()
      assert [row] = rows(caller)
      assert {row.status, row.stalled} == {:failed, true}
    end

    test "a reply that stopped at the output cap is asked again; the last attempt's is kept as it is" do
      Transport.script!([{:runaway, "first"}, {:text, "the answer"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert [%{type: :content, text: "the answer"}] = Enum.to_list(response.stream)

      assert [one, two] = rows(caller)
      assert {one.attempt, one.status, one.stalled} == {1, :failed, false}
      assert one.error =~ "truncated"
      assert {two.attempt, two.status, two.output.output_text} == {2, :completed, "the answer"}

      Transport.script!([{:runaway, "a"}, {:runaway, "b"}, {:runaway, "c"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert [%{type: :content, text: "c"}] = Enum.to_list(response.stream)
      assert length(Transport.calls()) == 3
      assert [:failed, :failed, :completed] = rows(caller) |> Enum.map(& &1.status)
    end

    test "a reply the provider finished as a tool call and did not carry is asked again" do
      Transport.script!([
        {:no_tool_call, "run the narrow test once more"},
        {:tools, [{"1", "test", %{}}]}
      ])

      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert [%{type: :tool_call}] = Enum.to_list(response.stream)

      assert [one, two] = rows(caller)
      assert {one.attempt, one.status, one.stalled} == {1, :failed, false}
      assert one.error =~ "tool_calls_missing"
      assert {two.attempt, two.status} == {2, :completed}

      # The last attempt's reply goes to the caller as it is, as a truncated one does.
      Transport.script!([{:no_tool_call, "a"}, {:no_tool_call, "b"}, {:no_tool_call, "c"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert [%{type: :thinking}] = Enum.to_list(response.stream)
      assert length(Transport.calls()) == 3
      assert [:failed, :failed, :completed] = rows(caller) |> Enum.map(& &1.status)
    end

    test "a reply that finished as a tool call and carried it is returned as it is" do
      Transport.script!([{:tools, [{"1", "test", %{}}, {"2", "read_file", %{"path" => "a"}}]}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert [%{type: :tool_call}, %{type: :tool_call}] = Enum.to_list(response.stream)
      assert length(Transport.calls()) == 1
      assert [%{status: :completed}] = rows(caller)
    end

    test "a reply that never delivers a first chunk is asked again within the deadline" do
      use_transport(stall_ms: @stall_ms, ttfb_ms: 100)
      Transport.script!([{:hang, "x"}, {:text, "the answer"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert [%{type: :content, text: "the answer"}] = Enum.to_list(response.stream)

      assert [one, two] = rows(caller)
      assert {one.attempt, one.status, one.stalled} == {1, :failed, false}
      assert one.error =~ "ttfb"
      assert {two.attempt, two.status} == {2, :completed}
    end

    test "a stream that delivers its first chunk in time is not cut by the deadline" do
      use_transport(stall_ms: 5_000, ttfb_ms: 100)
      Transport.script!([{:trickle, 80, "done"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert List.last(Enum.to_list(response.stream)).text == "done"
      assert [%{attempt: 1, status: :completed}] = rows(caller)
    end

    test "a call that never delivers a first chunk fails on its last attempt" do
      use_transport(stall_ms: @stall_ms, ttfb_ms: 100)
      Transport.script!([{:hang, "a"}, {:hang, "b"}, {:hang, "c"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert_raise ReqLLM.Error.API.Timeout, fn -> call(caller) end

      assert [:failed, :failed, :failed] = rows(caller) |> Enum.map(& &1.status)
      assert Enum.all?(rows(caller), &(&1.error =~ "ttfb"))
    end

    test "without a stall limit a reply that carried no tool call is returned, not asked again" do
      use_transport([])
      Transport.script!([{:no_tool_call, "a"}, {:text, "never asked"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert [%{type: :thinking}] = Enum.to_list(response.stream)
      assert length(Transport.calls()) == 1
      assert [%{status: :completed}] = rows(caller)
    end

    test "without a stall limit a reply that hit the output cap is returned, not asked again" do
      use_transport([])
      Transport.script!([{:runaway, "cut"}, {:text, "never asked"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call(caller)
      assert [%{type: :content, text: "cut"}] = Enum.to_list(response.stream)
      assert [_only] = Transport.calls()
    end

    test "without a stall limit there is one attempt, under the step lease only" do
      use_transport([])
      Transport.script!([{:text, "plain"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, _response} = call(caller)

      assert [only] = Transport.calls()
      assert only[:total_timeout] <= StepLease.ms() - @lease_margin
      assert only[:total_timeout] > StepLease.ms() - @lease_margin - 5_000
      assert [row] = rows(caller)
      assert {row.attempt, row.status, row.stalled} == {1, :completed, false}
    end
  end

  describe "the reasoning cap" do
    defp call_capped(caller, cap, model \\ %{id: "x/y", provider: :openrouter}),
      do:
        GuardedReqLLM.stream_text(model, [ReqLLM.Context.user("hi")],
          caller: caller,
          reasoning_cap: cap
        )

    test "reasoning under the cap is left alone; the row says which cap it ran under and what was estimated" do
      Transport.script!([{:reasoning, 3, "answer"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call_capped(caller, 100)

      assert [
               %{type: :thinking},
               %{type: :thinking},
               %{type: :thinking},
               %{type: :content, text: "answer"}
             ] =
               Enum.to_list(response.stream)

      # three chunks of five bytes: max(3, ceil(15 / 4)) = 4
      assert [
               %{
                 attempt: 1,
                 status: :completed,
                 reasoning_cap: 100,
                 reasoning_est: 4,
                 cap_hit: false
               }
             ] = rows(caller)

      assert [opts] = Transport.calls()

      # the cap is the harness's: it never reaches req_llm as an option, and no thinking switch was sent
      refute Keyword.has_key?(opts, :reasoning_cap)
      refute Keyword.has_key?(opts, :on_finch_request)
    end

    test "reasoning that reaches the cap is cut off and the same call is asked again with thinking off" do
      Transport.script!([{:reasoning, 50, "never seen"}, {:reasoning, 0, "the answer"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} = call_capped(caller, 10)
      # the caller sees only the retry's stream
      assert [%{type: :content, text: "the answer"}] = Enum.to_list(response.stream)

      assert [first, second] = Transport.calls()
      refute Keyword.has_key?(first, :on_finch_request)
      assert is_function(second[:on_finch_request], 1)

      assert [one, two] = rows(caller)

      assert {one.attempt, one.status, one.cap_hit, one.error, one.reasoning_cap} ==
               {1, :failed, true, "reasoning_cap", 10}

      # stopped at the first chunk that took the estimate to the cap: 8 chunks = 40 bytes = 10 tokens
      assert one.reasoning_est == 10

      assert {two.attempt, two.status, two.cap_hit, two.reasoning_cap, two.reasoning_est} ==
               {2, :completed, false, nil, nil}

      refute one.stalled
    end

    test "the thinking-off retry does not spend a stall attempt" do
      Transport.script!([{:reasoning, 50, "x"}, :stall, :stall, {:text, "late answer"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      # stall_ms: 60 allows three attempts; the capped one is not counted, so two stalls still reach the answer
      assert {:ok, response} = call_capped(caller, 10)
      assert [%{type: :content, text: "late answer"}] = Enum.to_list(response.stream)

      assert [
               {1, :failed, true, false},
               {2, :failed, false, true},
               {3, :failed, false, true},
               {4, :completed, false, false}
             ] ==
               rows(caller) |> Enum.map(&{&1.attempt, &1.status, &1.cap_hit, &1.stalled})
    end

    test "a provider with no way to switch thinking off is refused, not ignored" do
      assert_raise ArgumentError, ~r/reasoning_cap_unsupported/, fn ->
        call_capped(caller(), 10, %{id: "x/y", provider: :anthropic})
      end
    end

    test "against a real req_llm request: the retry's body carries the switch, the first body does not" do
      port = serve(["reasoning", "answer"], self())
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)
      Application.put_env(:harness, GuardedReqLLM, stall_ms: 5_000)

      assert {:ok, response} =
               GuardedReqLLM.stream_text(
                 %{id: "x/y", provider: :openai},
                 [ReqLLM.Context.user("hi")],
                 caller: caller,
                 reasoning_cap: 10,
                 base_url: "http://127.0.0.1:#{port}/v1",
                 api_key: "k",
                 max_tokens: 10,
                 stream_idle_timeout: 900_000
               )

      assert [%{type: :content, text: "hi"} | _] = Enum.to_list(response.stream)
      ReqLLM.StreamResponse.close(response)

      assert_receive {:request, first}, 2_000
      assert_receive {:request, second}, 2_000
      assert body(first)["messages"] != nil
      refute Map.has_key?(body(first), "chat_template_kwargs")
      refute Map.has_key?(body(first), "reasoning_effort")
      assert body(second)["chat_template_kwargs"] == %{"enable_thinking" => false}
      assert body(second)["reasoning_effort"] == "none"
      # the rest of the body is the same request
      assert Map.drop(body(second), ["chat_template_kwargs", "reasoning_effort"]) == body(first)
      # and the body's length header matched what was sent (the server read it all: it answered)

      assert [one, two] = rows(caller)
      assert {one.status, one.cap_hit, one.reasoning_cap} == {:failed, true, 10}
      assert {two.status, two.cap_hit} == {:completed, false}
    end
  end

  describe "thinking off for every call" do
    test "every attempt of a call carries the switch; the row records no cap" do
      Transport.script!([{:reasoning, 2, "answer"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, response} =
               GuardedReqLLM.stream_text(
                 %{id: "x/y", provider: :openrouter},
                 [ReqLLM.Context.user("hi")],
                 caller: caller,
                 thinking: :off
               )

      assert [_, _, %{type: :content, text: "answer"}] = Enum.to_list(response.stream)
      assert [opts] = Transport.calls()
      refute Keyword.has_key?(opts, :thinking)
      assert is_function(opts[:on_finch_request], 1)

      assert [
               %{
                 attempt: 1,
                 status: :completed,
                 reasoning_cap: nil,
                 cap_hit: false,
                 reasoning_est: nil
               }
             ] = rows(caller)
    end

    test "a provider with no switch is refused" do
      assert_raise ArgumentError, ~r/reasoning_cap_unsupported/, fn ->
        GuardedReqLLM.stream_text(%{id: "x/y", provider: :anthropic}, [ReqLLM.Context.user("hi")],
          caller: caller(),
          thinking: :off
        )
      end
    end

    for {provider, field, expected} <- [
          {:openai, "chat_template_kwargs", %{"enable_thinking" => false}},
          {:openai, "reasoning_effort", "none"},
          {:openrouter, "reasoning", %{"enabled" => false}}
        ] do
      test "the request body the harness sends on the #{provider} path carries #{field} #{inspect(expected)}" do
        port = serve(["answer"], self())
        caller = caller()
        on_exit(fn -> delete_rows(caller) end)
        Application.put_env(:harness, GuardedReqLLM, stall_ms: 5_000)

        assert {:ok, response} =
                 GuardedReqLLM.stream_text(
                   %{id: "x/y", provider: unquote(provider)},
                   [ReqLLM.Context.user("hi")],
                   caller: caller,
                   thinking: :off,
                   base_url: "http://127.0.0.1:#{port}/v1",
                   api_key: "k",
                   max_tokens: 10,
                   stream_idle_timeout: 900_000
                 )

        assert [%{type: :content, text: "hi"} | _] = Enum.to_list(response.stream)
        ReqLLM.StreamResponse.close(response)
        assert_receive {:request, request}, 2_000
        body = body(request)
        assert body[unquote(field)] == unquote(Macro.escape(expected))
        assert body["stream"] == true
        assert [%{"role" => "user"} | _] = body["messages"]
      end
    end
  end

  describe "a run's step" do
    setup do
      key = "stall-test-#{System.unique_integer([:positive])}"
      version = publish!(key)
      on_exit(fn -> cleanup(version.id) end)
      %{key: key}
    end

    test "records exactly what a clean call records, one answer, however many attempts it took",
         %{
           key: key
         } do
      Transport.script!([{:text, "SYNTHETIC: done"}])
      clean = start!(key)
      assert {:ok, :completed} = step(clean)

      Transport.script!([:stall, :stall, {:text, "SYNTHETIC: done"}])
      stalled = start!(key)
      assert {:ok, :completed} = step(stalled)

      # Three requests for the stalled run, one for the clean one; the journal's steps, the run's counters
      # and its output are the same.
      assert length(Transport.calls()) == 3
      assert step_count(stalled) == step_count(clean) and step_count(clean) == 1
      clean_run = reload(clean)
      stalled_run = reload(stalled)
      assert stalled_run.status == :completed
      assert stalled_run.output == clean_run.output
      assert stalled_run.step_count == clean_run.step_count
      assert stalled_run.tool_call_count == clean_run.tool_call_count

      # One model_calls row per attempt, under the one caller; the attempts that were cut off say so.
      rows = rows("run:#{stalled.id}:1")

      assert Enum.map(rows, &{&1.attempt, &1.status, &1.stalled}) ==
               [{1, :failed, true}, {2, :failed, true}, {3, :completed, false}]

      assert [%{attempt: 1, status: :completed, stalled: false}] = rows("run:#{clean.id}:1")
    end
  end

  describe "the step lease" do
    setup do
      key = "lease-test-#{System.unique_integer([:positive])}"
      version = publish!(key)
      on_exit(fn -> cleanup(version.id) end)
      %{key: key}
    end

    test "a claim takes the lease the host configures, not the vendor's 300 s", %{key: key} do
      Application.put_env(:harness, StepLease, ms: 1_800_000)
      assert {:ok, claimed} = Stepper.claim(start!(key), actor: @owner)
      assert claimed.status == :running
      assert_in_delta DateTime.diff(claimed.lease_expires_at, DateTime.utc_now()), 1_800, 5

      Application.delete_env(:harness, StepLease)
      assert {:ok, claimed} = Stepper.claim(start!(key), actor: @owner)
      assert_in_delta DateTime.diff(claimed.lease_expires_at, DateTime.utc_now()), 300, 5
    end

    test "a call that outlasts its lease is claimed again, and its answer is never journaled twice",
         %{
           key: key
         } do
      # the lease (scaled: 400 ms) runs out while the call (1.5 s) is still decoding
      Application.put_env(:harness, StepLease, ms: 400)
      Transport.script!([{:slow, 1_500, "SYNTHETIC: late"}, {:text, "SYNTHETIC: prompt"}])
      run = start!(key)

      first = Task.async(fn -> step(run) end)
      await_status(run, :running)
      Process.sleep(600)

      assert {:ok, %{status: :queued}} =
               Ash.update(reload(run), %{}, action: :recover, actor: @owner)

      assert {:ok, :completed} = step(run)
      assert {:ok, :superseded} = Task.await(first, 10_000)

      assert length(Transport.calls()) == 2
      assert step_count(run) == 1
      assert inspect(reload(run).output) =~ "SYNTHETIC: prompt"
    end

    test "the same call inside a lease that covers it is not claimed again", %{key: key} do
      Application.put_env(:harness, StepLease, ms: 600_000)
      Transport.script!([{:slow, 1_500, "SYNTHETIC: late"}, {:text, "SYNTHETIC: never asked"}])
      run = start!(key)

      first = Task.async(fn -> step(run) end)
      await_status(run, :running)
      Process.sleep(600)

      assert {:error, _not_expired} =
               Ash.update(reload(run), %{}, action: :recover, actor: @owner)

      assert {:ok, :completed} = Task.await(first, 10_000)
      assert length(Transport.calls()) == 1
      assert step_count(run) == 1
      assert inspect(reload(run).output) =~ "SYNTHETIC: late"
    end
  end

  describe "an inactivity limit (real req_llm, loopback socket)" do
    # Both tests run with the local model's settings: silence is the limit, not the length of the call.
    test "a stream that keeps reasoning past the limit is not cut off and not asked again" do
      port = serve(["trickle", "answer"])
      Application.put_env(:harness, GuardedReqLLM, stall_ms: 500, stall: :idle, attempts: 2)
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      started = System.monotonic_time(:millisecond)

      assert {:ok, response} = idle_call(caller, port)

      # 8 events, 150 ms apart: the call outlasts the 500 ms limit more than twice, and no gap reaches it
      assert System.monotonic_time(:millisecond) - started >= 1_000
      chunks = Enum.to_list(response.stream)
      assert Enum.any?(chunks, &(&1.type == :thinking))
      assert Enum.map_join(Enum.filter(chunks, &(&1.type == :content)), & &1.text) == "done"
      ReqLLM.StreamResponse.close(response)

      Writer.flush()
      assert [only] = rows(caller)
      assert {only.attempt, only.status, only.stalled} == {1, :completed, false}
    end

    test "a stream that has gone silent is cut off at the limit and asked again" do
      port = serve(["silent", "answer"])
      Application.put_env(:harness, GuardedReqLLM, stall_ms: 400, stall: :idle, attempts: 2)
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      started = System.monotonic_time(:millisecond)
      assert {:ok, response} = idle_call(caller, port)

      assert System.monotonic_time(:millisecond) - started >= 400
      assert [%{type: :content, text: "hi"} | _] = Enum.to_list(response.stream)
      ReqLLM.StreamResponse.close(response)

      Writer.flush()
      assert [one, two] = rows(caller)
      assert {one.attempt, one.status, one.stalled} == {1, :failed, true}
      assert one.error =~ "stream_idle"
      assert {two.attempt, two.status, two.stalled} == {2, :completed, false}
    end
  end

  describe "against a provider that goes silent (real req_llm, loopback socket)" do
    test "the request is abandoned at the stall limit and made again; each stop event lands on its own attempt" do
      port = serve(["silent", "answer"])
      Application.put_env(:harness, GuardedReqLLM, stall_ms: 400)
      caller = caller()
      trace = Harness.Telemetry.trace_id(Harness.Telemetry.run_id_of_caller(caller))

      on_exit(fn ->
        delete_rows(caller)

        Ecto.Adapters.SQL.query!(Repo, "DELETE FROM telemetry_spans WHERE trace_id = $1", [trace])
      end)

      started = System.monotonic_time(:millisecond)

      assert {:ok, response} =
               GuardedReqLLM.stream_text(
                 %{id: "x/y", provider: :openrouter},
                 [ReqLLM.Context.user("hi")],
                 caller: caller,
                 base_url: "http://127.0.0.1:#{port}/v1",
                 api_key: "k",
                 max_tokens: 10,
                 stream_idle_timeout: 900_000
               )

      assert System.monotonic_time(:millisecond) - started >= 400
      assert [%{type: :content, text: "hi"} | _] = Enum.to_list(response.stream)
      assert ReqLLM.StreamResponse.usage(response).output_tokens == 1
      ReqLLM.StreamResponse.close(response)

      Writer.flush()
      assert [one, two] = rows(caller)

      assert {one.attempt, one.status, one.stalled, one.finish_reason} ==
               {1, :failed, true, "error"}

      assert {two.attempt, two.status, two.stalled, two.finish_reason} ==
               {2, :completed, false, "stop"}

      assert [stalled_span] = spans(trace, 1)
      assert stalled_span.status == :error and stalled_span.attributes["harness.stalled"] == true
      assert [answer_span] = spans(trace, 2)
      assert answer_span.status == :ok and answer_span.attributes["harness.attempt"] == 2
      refute Map.has_key?(answer_span.attributes, "harness.stalled")
    end
  end

  # --- helpers ---------------------------------------------------------------

  defp rows(caller) do
    Harness.ModelCall
    |> Ash.Query.filter(caller == ^caller)
    |> Ash.Query.sort(attempt: :asc)
    |> Ash.read!(actor: @owner)
  end

  defp spans(trace, attempt) do
    Harness.Telemetry.Span
    |> Ash.Query.filter(trace_id == ^trace)
    |> Ash.read!(authorize?: false)
    |> Enum.filter(&(&1.attributes["harness.attempt"] == attempt))
  end

  defp delete_rows(caller) do
    Ecto.Adapters.SQL.query!(Repo, "DELETE FROM model_calls WHERE caller = $1", [caller])
  end

  defp idle_call(caller, port) do
    GuardedReqLLM.stream_text(
      %{id: "x/y", provider: :openrouter},
      [ReqLLM.Context.user("hi")],
      caller: caller,
      base_url: "http://127.0.0.1:#{port}/v1",
      api_key: "k",
      max_tokens: 10,
      stream_idle_timeout: 900_000
    )
  end

  # A one-process HTTP server: one scripted behaviour per connection. "silent" sends the headers of an event
  # stream and then nothing; "answer" sends a short completion; "trickle" reasons for 8 events, 150 ms
  # apart, then answers "done"; "reasoning" sends forty thinking deltas and no answer. `notify`, when given,
  # is sent each request as `{:request, raw}`.
  defp serve(behaviours, notify \\ nil) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    acceptor =
      spawn_link(fn ->
        Enum.each(behaviours, fn behaviour ->
          {:ok, socket} = :gen_tcp.accept(listener)
          spawn(fn -> converse(socket, behaviour, notify) end)
        end)

        Process.sleep(:infinity)
      end)

    on_exit(fn ->
      Process.unlink(acceptor)
      Process.exit(acceptor, :kill)
      :gen_tcp.close(listener)
    end)

    port
  end

  # The socket stays open (its acceptor owns it until the test ends): a silent connection must not close.
  defp converse(socket, behaviour, notify \\ nil) do
    request = read_request(socket, "")
    if notify, do: send(notify, {:request, request})

    :gen_tcp.send(
      socket,
      "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n"
    )

    if behaviour == "answer", do: send_answer(socket)
    if behaviour == "reasoning", do: send_reasoning(socket, 40)
    if behaviour == "trickle", do: send_trickle(socket)
    Process.sleep(:infinity)
  end

  defp read_request(socket, acc) do
    {:ok, data} = :gen_tcp.recv(socket, 0, 5_000)
    acc = acc <> data

    with [head, body] <- String.split(acc, "\r\n\r\n", parts: 2),
         [_, length] <- Regex.run(~r/content-length: (\d+)/i, head),
         true <- byte_size(body) < String.to_integer(length) do
      read_request(socket, acc)
    else
      _complete -> acc
    end
  end

  defp body(request) do
    [_head, json] = String.split(request, "\r\n\r\n", parts: 2)
    Jason.decode!(json)
  end

  defp send_reasoning(socket, n) do
    events =
      for _ <- 1..n, into: "" do
        ~s(data: {"id":"1","choices":[{"index":0,"delta":{"reasoning_content":"word "},"finish_reason":null}]}\n\n)
      end

    :gen_tcp.send(socket, Integer.to_string(byte_size(events), 16) <> "\r\n" <> events <> "\r\n")
  end

  defp send_trickle(socket) do
    for i <- 1..8 do
      send_event(
        socket,
        ~s(data: {"id":"1","choices":[{"index":0,"delta":{"role":"assistant","reasoning_content":"thinking #{i}"},"finish_reason":null}]}\n\n)
      )

      Process.sleep(150)
    end

    send_event(
      socket,
      ~s(data: {"id":"1","choices":[{"index":0,"delta":{"content":"done"},"finish_reason":null}]}\n\n) <>
        ~s(data: {"id":"1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":9,"total_tokens":12}}\n\n) <>
        "data: [DONE]\n\n"
    )

    :gen_tcp.send(socket, "0\r\n\r\n")
  end

  defp send_event(socket, events),
    do:
      :gen_tcp.send(
        socket,
        Integer.to_string(byte_size(events), 16) <> "\r\n" <> events <> "\r\n"
      )

  defp send_answer(socket) do
    events =
      ~s(data: {"id":"1","choices":[{"index":0,"delta":{"role":"assistant","content":"hi"},"finish_reason":null}]}\n\n) <>
        ~s(data: {"id":"1","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":3,"completion_tokens":1,"total_tokens":4}}\n\n) <>
        "data: [DONE]\n\n"

    :gen_tcp.send(
      socket,
      Integer.to_string(byte_size(events), 16) <> "\r\n" <> events <> "\r\n0\r\n\r\n"
    )
  end

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: answer.",
          model_profile: "default",
          toolset: [%{"target" => "Harness.ToolCall.kit_glob"}],
          limits: %{
            max_steps: 20,
            max_tool_calls: 20,
            deadline: 600,
            token_budget: 100_000,
            max_repairs: 2
          },
          output_type: "string"
        },
        action: :create_draft,
        actor: @owner
      )

    {:ok, published} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: @owner
      )

    published
  end

  defp start!(key) do
    {:ok, run} =
      Ash.create(Run, %{agent: key, input: "SYNTHETIC: say it."},
        action: :start,
        actor: @owner
      )

    Harness.RunInvariants.track(run)
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: @owner)

  defp reload(run), do: Ash.get!(Run, run.id, actor: @owner)

  defp await_status(run, status, tries \\ 100) do
    cond do
      reload(run).status == status -> :ok
      tries == 0 -> flunk("run never reached #{status}")
      true -> Process.sleep(20) && await_status(run, status, tries - 1)
    end
  end

  defp step_count(run) do
    {:ok, %{rows: [[count]]}} =
      Ecto.Adapters.SQL.query(Repo, "SELECT count(*) FROM agent_steps WHERE run_id = $1", [
        Ecto.UUID.dump!(run.id)
      ])

    count
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass($1)::text", [name]) do
      {:ok, %{rows: [[found]]}} -> found != nil
      _ -> false
    end
  end

  defp cleanup(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM model_calls WHERE caller IN (SELECT 'run:' || id::text || ':1' FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
