defmodule Harness.Loop.CompactionPrefixTest.Model do
  @moduledoc "A scripted summariser standing in for the guarded transport; nothing reaches a network."

  def stream_text(model, messages, _opts) do
    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 20, output_tokens: 10}, finish_reason: :stop}
      end)

    send(Process.get(:compaction_test_pid) || self(), :summarised)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: [ReqLLM.StreamChunk.text("Goal: continue the work. Next: finish the edit.")],
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new(messages)
     }}
  end
end

defmodule Harness.Loop.CompactionPrefixTest do
  @moduledoc """
  Compaction and the server's prompt cache. A compaction is a deliberate
  rewrite of the conversation's prefix, once per trigger; everything else about the
  rendering must stay prefix-stable around it:

    * the call that fires the compaction is the only call whose rendering is not an extension
      of the previous call's (the summary text is read back from the record, never re-derived,
      so it is the same bytes on every later call);
    * what `prepare_messages/2` hands the stepper is made of `%ReqLLM.Message{}` structs, which
      is the only shape the stepper accepts (anything else fails the run permanently with
      `prepare_messages_invalid`).
  """
  use ExUnit.Case, async: false

  alias Harness.Loop.CompactionPrefixTest.Model
  alias ReqLLM.Message.ContentPart

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  setup do
    loop = Application.get_env(:harness, :loop)
    runtime = Application.get_env(:harness, Harness.AgentRuntime)

    on_exit(fn ->
      if loop,
        do: Application.put_env(:harness, :loop, loop),
        else: Application.delete_env(:harness, :loop)

      if runtime,
        do: Application.put_env(:harness, Harness.AgentRuntime, runtime),
        else: Application.delete_env(:harness, Harness.AgentRuntime)
    end)

    Process.put(:compaction_test_pid, self())
    Application.put_env(:harness, Harness.AgentRuntime, model: "test-model", req_llm: Model)

    # A window large enough that the fold stays out of the way: the compaction is the subject.
    Application.put_env(:harness, :loop,
      compaction: [enabled: true, writer: true, summarise_at: 0.5, regrowth: 0.3, min_span: 1],
      context_window: 10_000
    )

    :ok
  end

  defp turn(n) do
    args = Jason.encode!(%{"input" => %{"path" => "lib/file_#{n}.ex"}})

    [
      ReqLLM.Context.user("turn #{n}: continue"),
      %ReqLLM.Message{
        role: :assistant,
        content: [ContentPart.thinking("thinking #{n}"), ContentPart.text("calling read #{n}")],
        tool_calls: [ReqLLM.ToolCall.new("call_#{n}", "repo_file_read_file", args)]
      },
      ReqLLM.Context.tool_result(
        "call_#{n}",
        Jason.encode!(%{
          "value" => Jason.encode!(%{"ok" => true, "result" => String.duplicate("x", 900)})
        })
      ),
      ReqLLM.Context.assistant("done with #{n}")
    ]
  end

  defp conversation(turns) do
    [ReqLLM.Context.system("You are a coding harness.")] ++ Enum.flat_map(1..turns, &turn/1)
  end

  defp render(prepared) do
    body =
      ReqLLM.Providers.OpenAI.ChatAPI.Request.build_body(
        ReqLLM.Context.new(prepared),
        "local-model",
        [stream: true],
        :chat
      )

    Enum.map(body[:messages] || body["messages"], &Jason.encode!/1)
  end

  defp summarised? do
    receive do
      :summarised -> true
    after
      0 -> false
    end
  end

  defp common_prefix(a, b),
    do: a |> Enum.zip(b) |> Enum.take_while(fn {x, y} -> x == y end) |> length()

  defp without_trailing_steering(rendered) do
    {init, [last]} = Enum.split(rendered, -1)
    if String.contains?(last, "<steering>"), do: init, else: rendered
  end

  test "a compaction breaks the prefix on the call that fires it and on no other call" do
    run = %{id: Ecto.UUID.generate()}

    steps =
      for n <- 1..40 do
        {:ok, prepared} = Harness.AgentRuntime.prepare_messages(run, conversation(n))

        assert Enum.all?(prepared, &match?(%ReqLLM.Message{}, &1)),
               "step #{n}: the stepper accepts only %ReqLLM.Message{} from prepare_messages " <>
                 "(anything else fails the run: prepare_messages_invalid)"

        %{n: n, fired?: summarised?(), render: render(prepared)}
      end

    fires = Enum.count(steps, & &1.fired?)
    assert fires >= 1, "the fixture must compact at least once, or the test proves nothing"
    assert fires < 10, "compaction is rare: once per trigger, not on every step"

    for {this, next} <- Enum.zip(steps, tl(steps)) do
      stable = without_trailing_steering(this.render)
      extends? = common_prefix(stable, next.render) == length(stable)

      if next.fired? do
        refute extends?, "step #{next.n} compacted, so it rewrites the prefix"
      else
        assert extends?, "step #{next.n} made no compaction yet its prefix moved"
      end
    end
  end
end
