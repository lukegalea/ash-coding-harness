defmodule Harness.Contracts.ReqLLMTest do
  @moduledoc """
  The `req_llm` surface the harness and the vendored stepper stand on (docs/design/test-suite/contracts.md),
  pinned at the version below (`mix.lock`; `Harness.Contracts.PinsTest` fails when they drift).

  What each part guards:

    * the message and tool-call **structs** the stepper accepts from `prepare_messages/2` and the
      journal replays (a bare map from `Compaction.summary_message/2` failed every compacting run;
      tests built the shape by hand and got it wrong);
    * the **stream chunk** and `StreamResponse` fields `Harness.AI.GuardedReqLLM` and the scripted models
      build and read, and what `StreamResponse.classify/1` makes of them (the tool loop's only input);
    * the `finish_reason` atoms `GuardedReqLLM` and the loop match on (`:length` is the runaway
      retry: a renamed atom turns it into a silent no-op);
    * the **error classes**: a req_llm error with no `AshAgent.FailureClass` implementation falls to the
      vendor's `Any` (`:unclassified`) and is retried until the run's deadline (the 11-30 P6 bench burned
      45 minutes on a 404), so a bump that adds an error module must add its class here first.

  After a bump, read the req_llm changelog, run `mix test --only contract`, then update `pins/0`.
  Pure: no database, no network.
  """
  use ExUnit.Case, async: true

  @moduletag :contract

  alias ReqLLM.{Context, StreamChunk, StreamResponse, ToolCall}
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.StreamResponse.MetadataHandle

  @doc "The versions this file was written against (`Harness.Contracts.PinsTest` compares them with `mix.lock`)."
  def pins, do: [req_llm: "1.31.0"]

  describe "messages the stepper accepts and the journal replays" do
    test "Context builders return %ReqLLM.Message{} with a list of typed content parts" do
      for {message, role} <- [
            {Context.user("hello"), :user},
            {Context.assistant("hello"), :assistant},
            {Context.system("hello"), :system}
          ] do
        assert %ReqLLM.Message{role: ^role, content: [%ContentPart{type: :text, text: "hello"}]} =
                 message
      end
    end

    test "a tool result is a :tool message that names the call it answers" do
      assert %ReqLLM.Message{
               role: :tool,
               tool_call_id: "call_1",
               content: [%ContentPart{type: :text, text: "{}"}]
             } =
               Context.tool_result("call_1", "{}")
    end

    test "the struct keeps the fields the harness reads and writes" do
      keys = %ReqLLM.Message{role: :user} |> Map.from_struct() |> Map.keys()

      for key <- [
            :role,
            :content,
            :tool_calls,
            :tool_call_id,
            :name,
            :metadata,
            :reasoning_details
          ],
          do: assert(key in keys, "ReqLLM.Message lost the field #{inspect(key)}")
    end

    test "a tool call carries its id, and its name and JSON arguments under :function" do
      call = ToolCall.new("call_1", "repo_file_read_file", ~s({"input":{"path":"a.ex"}}))

      assert %ToolCall{
               id: "call_1",
               type: "function",
               function: %{name: "repo_file_read_file", arguments: json}
             } = call

      assert is_binary(json)
      assert Jason.decode!(json) == %{"input" => %{"path" => "a.ex"}}
    end

    test "thinking parts exist (the stepper strips them when the prompt fingerprint changes)" do
      assert %ContentPart{type: :thinking, text: "t"} = ContentPart.thinking("t")
    end
  end

  describe "stream chunks and the stream response" do
    test "chunk constructors set the type the consumers match on" do
      assert %StreamChunk{type: :content, text: "x"} = StreamChunk.text("x")
      assert %StreamChunk{type: :thinking, text: "t"} = StreamChunk.thinking("t")

      assert %StreamChunk{
               type: :tool_call,
               name: "n",
               arguments: %{"a" => 1},
               metadata: %{id: "c1", index: 0}
             } =
               StreamChunk.tool_call("n", %{"a" => 1}, %{id: "c1", index: 0})

      assert %StreamChunk{type: :meta, metadata: %{finish_reason: "stop"}} =
               StreamChunk.meta(%{finish_reason: "stop"})
    end

    test "StreamResponse has the five fields a scripted model and GuardedReqLLM build" do
      fields = for %{field: field} <- StreamResponse.__info__(:struct), do: field

      for key <- [:stream, :metadata_handle, :cancel, :model, :context],
          do: assert(key in fields, "ReqLLM.StreamResponse lost the field #{inspect(key)}")
    end

    test "classify/1 reads a text stream as a final answer" do
      assert %{type: :final_answer, text: "hello", tool_calls: [], finish_reason: :stop} =
               classify([
                 StreamChunk.text("hel"),
                 StreamChunk.text("lo"),
                 StreamChunk.meta(%{finish_reason: "stop"})
               ])
    end

    test "classify/1 reads tool-call chunks as calls with an id, a name and decoded arguments" do
      assert %{type: :tool_calls, tool_calls: [call]} =
               classify([
                 StreamChunk.tool_call("repo_file_glob", %{"input" => %{"pattern" => "*.ex"}}, %{
                   id: "call_a",
                   index: 0
                 })
               ])

      assert %{
               id: "call_a",
               name: "repo_file_glob",
               arguments: %{"input" => %{"pattern" => "*.ex"}}
             } = call
    end

    test "classify/1 keeps two calls of one turn apart, in index order" do
      chunks = [
        StreamChunk.tool_call("a", %{}, %{id: "call_1", index: 0}),
        StreamChunk.tool_call("b", %{}, %{id: "call_2", index: 1})
      ]

      assert %{type: :tool_calls, tool_calls: calls} = classify(chunks)
      assert Enum.map(calls, & &1.id) == ["call_1", "call_2"]
    end

    test "a stream that stops at the output cap says :length (the runaway the guard retries once)" do
      assert %{finish_reason: :length} =
               classify([
                 StreamChunk.text("cut off"),
                 StreamChunk.meta(%{finish_reason: "length"})
               ])

      assert %{finish_reason: :length} =
               classify([StreamChunk.meta(%{finish_reason: "max_tokens"})])
    end
  end

  describe "finish_reason/1, the atoms the guard matches" do
    test "provider spellings normalise to :stop, :length and :tool_calls" do
      for {raw, expected} <- [
            {:stop, :stop},
            {"stop", :stop},
            {:end_turn, :stop},
            {:length, :length},
            {"length", :length},
            {:max_tokens, :length},
            {"max_tokens", :length},
            {:tool_calls, :tool_calls},
            {:tool_use, :tool_calls},
            {"tool_calls", :tool_calls}
          ] do
        assert expected == finish_reason(raw),
               "finish_reason #{inspect(raw)} -> #{inspect(finish_reason(raw))}, expected #{inspect(expected)}"
      end
    end

    test "a handle with no reason answers nil, not a guess" do
      {:ok, handle} = MetadataHandle.start_link(fn -> %{usage: %{}} end)
      assert nil == StreamResponse.finish_reason(response(handle))
    end

    test "close/1 releases the handle and may be called twice (GuardedReqLLM closes retried streams)" do
      {:ok, handle} = MetadataHandle.start_link(fn -> %{finish_reason: :stop} end)
      response = response(handle)
      assert :ok = StreamResponse.close(response)
      assert :ok = StreamResponse.close(response)
    end
  end

  describe "errors the harness classifies" do
    test "a timeout names its phase and a dropped stream carries its cause (what GuardedReqLLM calls a stall)" do
      timeout = %ReqLLM.Error.API.Timeout{kind: :stream_idle, timeout: 60_000}
      stream = %ReqLLM.Error.API.Stream{reason: "stream dropped", cause: timeout}

      assert %{kind: :stream_idle, timeout: 60_000} = timeout
      assert %{cause: ^timeout} = stream
      assert Exception.message(timeout) =~ "60000"
    end

    test "the harness's classes for the errors that decide a run's fate" do
      classify = &AshAgent.FailureClass.classify/1

      assert {:indeterminate, "timeout_total"} =
               classify.(%ReqLLM.Error.API.Timeout{kind: :total, timeout: 1})

      assert {:indeterminate, "stream_dropped"} =
               classify.(%ReqLLM.Error.API.Stream{reason: "x", cause: nil})

      assert {:permanent, "api_404"} =
               classify.(%ReqLLM.Error.API.Request{status: 404, reason: "no such model"})

      assert {:transient, "api_503"} =
               classify.(%ReqLLM.Error.API.Request{status: 503, reason: "overloaded"})
    end

    test "every leaf error module of the pinned req_llm has a harness FailureClass (none falls to Any)" do
      leaves = leaf_error_modules()

      assert length(leaves) >= 10,
             "found #{length(leaves)} ReqLLM.Error leaf modules: the scan stopped finding them (#{inspect(leaves)})"

      unclassified =
        for module <- leaves,
            AshAgent.FailureClass.impl_for(struct(module)) in [nil, AshAgent.FailureClass.Any],
            do: module

      assert unclassified == [],
             "req_llm errors with no AshAgent.FailureClass (they classify :unclassified and the run retries them " <>
               "until its deadline): add a defimpl to Harness.AI.ReqLLMFailureClass for #{inspect(unclassified)}"
    end
  end

  # -- helpers -----------------------------------------------------------------------------------

  defp classify(chunks) do
    {:ok, handle} = MetadataHandle.start_link(fn -> %{} end)
    StreamResponse.classify(%{response(handle) | stream: chunks})
  end

  defp finish_reason(raw) do
    {:ok, handle} = MetadataHandle.start_link(fn -> %{finish_reason: raw} end)
    StreamResponse.finish_reason(response(handle))
  end

  defp response(handle) do
    %StreamResponse{
      stream: [],
      metadata_handle: handle,
      cancel: fn -> :ok end,
      model: "test-model",
      context: Context.new([])
    }
  end

  # ReqLLM.Error.<Class>.<Leaf> (the Splode leaf structs); the class modules themselves aggregate errors.
  defp leaf_error_modules do
    {:ok, modules} = :application.get_key(:req_llm, :modules)

    for module <- modules,
        match?(["ReqLLM", "Error", _class, _leaf | _], Module.split(module)),
        Code.ensure_loaded?(module),
        function_exported?(module, :__struct__, 0),
        function_exported?(module, :exception, 1),
        do: module
  end
end
