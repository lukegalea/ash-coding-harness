defmodule Harness.Loop.CompactionWriterTest.Model do
  @moduledoc """
  Stands in for the guarded transport as the writer's engine: each
  `stream_text/3` answers with the next scripted reply and records the call.
  Synthetic text only; nothing reaches a network.
  """

  use Agent

  def script!(replies) do
    state = %{replies: replies, calls: 0, opts: nil}

    case Process.whereis(__MODULE__) do
      nil -> {:ok, _pid} = Agent.start(fn -> state end, name: __MODULE__)
      _pid -> Agent.update(__MODULE__, fn _ -> state end)
    end

    :ok
  end

  def calls, do: Agent.get(__MODULE__, & &1.calls)
  def remaining, do: Agent.get(__MODULE__, & &1.replies)
  def last_opts, do: Agent.get(__MODULE__, & &1.opts)

  def stream_text(model, messages, opts) do
    reply =
      Agent.get_and_update(__MODULE__, fn state ->
        {reply, replies} =
          case state.replies do
            [reply | rest] -> {reply, rest}
            [] -> {%{text: "synthetic: the script ran out", finish: :stop}, []}
          end

        {reply, %{state | replies: replies, calls: state.calls + 1, opts: opts}}
      end)

    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 20, output_tokens: 10}, finish_reason: reply.finish}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: [ReqLLM.StreamChunk.text(reply.text)],
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new(messages)
     }}
  end
end

defmodule Harness.Loop.CompactionWriterTest do
  # The writer mutates global application env and the record table, so the
  # suite runs alone.
  use ExUnit.Case, async: false

  alias Harness.Loop.{CompactionRecord, CompactionWriter}
  alias Harness.Loop.CompactionWriterTest.Model
  alias Harness.Repo

  defp system(text), do: %{role: :system, content: text}
  defp user(text), do: %{role: :user, content: text}
  defp assistant(text), do: %{role: :assistant, content: text}

  defp calls(pairs) do
    %{
      role: :assistant,
      content: "",
      tool_calls: Enum.map(pairs, fn {id, name} -> %{id: id, name: name, arguments: %{}} end)
    }
  end

  defp tool(id, text), do: %{role: :tool, tool_call_id: id, name: "read_file", content: text}

  defp ok_result(pad),
    do: Jason.encode!(%{value: Jason.encode!(%{ok: true, result: String.duplicate("x", pad)})})

  defp settled_conversation(turns, pad \\ 900) do
    [system("You are a coding harness.")]
    |> Enum.concat(
      Enum.flat_map(1..turns, fn n ->
        [
          user("turn #{n}"),
          calls([{"c#{n}", "read_file"}]),
          tool("c#{n}", ok_result(pad)),
          assistant("did #{n}")
        ]
      end)
    )
  end

  defp text(message) do
    message
    |> Map.get(:content)
    |> List.wrap()
    |> Enum.map_join(fn
      part when is_binary(part) -> part
      part -> Map.get(part, :text, "")
    end)
  end

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    unless table?("harness_loop_compactions") do
      raise "harness test database is not migrated (harness_loop_compactions missing): " <>
              "run `MIX_ENV=test mix ecto.migrate`"
    end

    :ok
  end

  setup do
    previous_loop = Application.get_env(:harness, :loop)
    previous_runtime = Application.get_env(:harness, Harness.AgentRuntime)

    on_exit(fn ->
      if previous_loop,
        do: Application.put_env(:harness, :loop, previous_loop),
        else: Application.delete_env(:harness, :loop)

      if previous_runtime,
        do: Application.put_env(:harness, Harness.AgentRuntime, previous_runtime),
        else: Application.delete_env(:harness, Harness.AgentRuntime)
    end)

    Application.put_env(:harness, Harness.AgentRuntime, model: "test-model", req_llm: Model)

    Application.put_env(
      :harness,
      :loop,
      compaction: [enabled: true, writer: true, summarise_at: 0.5, min_span: 1],
      context_window: 2_000
    )

    :ok
  end

  test "one accepted summary is committed and projected, on one model call" do
    run = %{id: Ecto.UUID.generate()}
    messages = settled_conversation(6)
    :ok = Model.script!([%{text: "Goal: done. Next: continue.", finish: :stop}])

    projected = CompactionWriter.write(run, messages)

    assert length(projected) < length(messages)
    assert Enum.any?(projected, &String.contains?(text(&1), "[context summary]"))
    assert Enum.any?(projected, &String.contains?(text(&1), "Goal: done. Next: continue."))
    assert Model.calls() == 1

    row = CompactionRecord.latest(run.id, length(projected))
    assert row
    assert row.covered > 0
    assert String.length(row.span_digest) == 64
    assert row.summary =~ "Goal: done"
  end

  test "a second pass reads the record back and makes no second model call" do
    run = %{id: Ecto.UUID.generate()}
    messages = settled_conversation(6)
    :ok = Model.script!([%{text: "Goal: one. Next: two.", finish: :stop}])

    first = CompactionWriter.write(run, messages)
    assert Model.calls() == 1

    second = CompactionWriter.write(run, messages)
    assert Model.calls() == 1
    assert second == first
  end

  test "a refused summary leaves the conversation byte-identical and records nothing" do
    run = %{id: Ecto.UUID.generate()}
    messages = settled_conversation(6)
    :ok = Model.script!([%{text: "cut off halfway", finish: :length}])

    assert CompactionWriter.write(run, messages) == messages
    assert CompactionRecord.latest(run.id, length(messages)) == nil
  end

  test "the summarisation call is labelled and carries its own short watchdogs" do
    run = %{id: Ecto.UUID.generate()}
    :ok = Model.script!([%{text: "Goal: labelled.", finish: :stop}])

    _ = CompactionWriter.write(run, settled_conversation(6))

    opts = Model.last_opts()
    assert opts[:caller] == :compaction
    assert opts[:total_timeout] == 120_000
    assert opts[:stream_idle_timeout] == 60_000
  end

  test "a covered block that no longer matches its summary raises loudly" do
    run = %{id: Ecto.UUID.generate()}
    messages = settled_conversation(6)
    :ok = Model.script!([])

    # A watermark above any estimate keeps the plan from firing, so the
    # projection is what runs - and it must refuse the drifted digest.
    {:ok, _row} =
      CompactionRecord.insert(run.id, 5, 3, 1.0e12, String.duplicate("0", 64), "stale summary")

    assert_raise ArgumentError, fn -> CompactionWriter.write(run, messages) end
  end

  test "the writer is inert with its flag off" do
    Application.put_env(:harness, :loop,
      compaction: [enabled: true, summarise_at: 0.5, min_span: 1],
      context_window: 2_000
    )

    run = %{id: Ecto.UUID.generate()}
    messages = settled_conversation(6)
    :ok = Model.script!([%{text: "never asked", finish: :stop}])

    assert CompactionWriter.write(run, messages) == messages
    assert Model.calls() == 0
    assert CompactionRecord.latest(run.id, length(messages)) == nil
  end

  test "prepare_messages hands the loop the projected conversation when the writer is on" do
    run = %{id: Ecto.UUID.generate()}
    messages = settled_conversation(6)
    :ok = Model.script!([%{text: "Goal: wired.", finish: :stop}])

    {:ok, prepared} = Harness.AgentRuntime.prepare_messages(run, messages)

    assert Enum.any?(prepared, &String.contains?(text(&1), "[context summary]"))
    assert Model.calls() == 1
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, %{rows: [[_]]}} -> true
    end
  end
end
