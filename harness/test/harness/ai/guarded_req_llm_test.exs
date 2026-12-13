defmodule Harness.AI.GuardedReqLLMTest.Transport do
  @moduledoc """
  Stands in for `ReqLLM` as `Harness.AI.GuardedReqLLM`'s `transport:`. Each `stream_text/3` call takes the
  next scripted behaviour and records the options it was given. Synthetic only; nothing reaches a network.

    * `:stall`: a stream that makes no progress until its `:total_timeout` runs out, then fails the way
      req_llm does (a `ReqLLM.Error.API.Stream` whose cause is a `Timeout`). A call that carries no
      limit fails at once with the vendor's idle timeout, so the test does not hang;
    * `{:fail, error}`: a stream that raises `error` after its first chunk;
    * `{:tools, calls}` / `{:text, text}`: a finished stream (`{id, name, arguments}` calls).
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
  defp finish(_), do: :stop

  defp stream(:stall, opts) do
    Elixir.Stream.resource(
      fn -> :ok end,
      fn :ok ->
        case Keyword.fetch(opts, :total_timeout) do
          {:ok, limit} ->
            # the call watchdog's own limit (15 minutes) is not waited out in a test
            Process.sleep(min(limit, 1_000))

            raise Stream,
              reason: "stream failed",
              cause: Timeout.exception(kind: :total, timeout: limit)

          :error ->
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
  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Repo
  alias Harness.Telemetry.Writer

  @owner Identity.owner_actor()
  @stall_ms 60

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
    on_exit(fn -> Application.put_env(:harness, GuardedReqLLM, guarded) end)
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

    test "attempts are bounded; the last carries no stall limit (only the call watchdog) and its failure is raised as before" do
      Transport.script!([:stall, :stall, :stall, {:text, "never asked"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert_raise ReqLLM.Error.API.Stream, fn -> call(caller) end

      assert [one, two, three] = Transport.calls()
      assert one[:total_timeout] == @stall_ms
      assert two[:total_timeout] == @stall_ms
      # the last attempt carries only the call watchdog, never the stall limit
      assert three[:total_timeout] == 15 * 60 * 1_000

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

    test "without a stall limit there is one attempt, under the call watchdog only" do
      use_transport([])
      Transport.script!([{:text, "plain"}])
      caller = caller()
      on_exit(fn -> delete_rows(caller) end)

      assert {:ok, _response} = call(caller)

      assert [only] = Transport.calls()
      assert only[:total_timeout] == 15 * 60 * 1_000
      assert [row] = rows(caller)
      assert {row.attempt, row.status, row.stalled} == {1, :completed, false}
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

  # A one-process HTTP server: one scripted behaviour per connection. "silent" sends the headers of an event
  # stream and then nothing; "answer" sends a short completion.
  defp serve(behaviours) do
    {:ok, listener} = :gen_tcp.listen(0, [:binary, active: false, reuseaddr: true])
    {:ok, port} = :inet.port(listener)

    acceptor =
      spawn_link(fn ->
        Enum.each(behaviours, fn behaviour ->
          {:ok, socket} = :gen_tcp.accept(listener)
          spawn(fn -> converse(socket, behaviour) end)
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
  defp converse(socket, behaviour) do
    read_request(socket, "")

    :gen_tcp.send(
      socket,
      "HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n"
    )

    if behaviour == "answer", do: send_answer(socket)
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
      _complete -> :ok
    end
  end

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

    run
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: @owner)

  defp reload(run), do: Ash.get!(Run, run.id, actor: @owner)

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
