defmodule Harness.Loop.WindowGuardTest do
  @moduledoc """
  The window guard (`Harness.AgentRuntime.prepare_messages/2`): near the context window the call is
  made without replayed reasoning, and a conversation that still does not fit fails the run before
  the call, not on the provider's refusal.
  """
  use ExUnit.Case, async: false

  alias ReqLLM.Message.ContentPart

  # 14k-token window: the guard line is 12.6k tokens, i.e. about 9.7k of the package's estimate
  # (the guard multiplies it by 1.3); one fixture turn is about 1.2k estimated tokens.
  @window 14_000

  setup do
    loop = Application.get_env(:harness, :loop)
    Application.put_env(:harness, :loop, context_window: @window)

    on_exit(fn ->
      if loop,
        do: Application.put_env(:harness, :loop, loop),
        else: Application.delete_env(:harness, :loop)
    end)

    Process.whereis(Harness.Loop.Verdicts) || start_supervised!(Harness.Loop.Verdicts)
    :ok
  end

  defp turn(i) do
    assistant = %ReqLLM.Message{
      role: :assistant,
      content: [
        ContentPart.thinking("Reasoning for step #{i}: " <> String.duplicate("x", 4_000)),
        ContentPart.text("Step #{i}.")
      ],
      tool_calls: [
        ReqLLM.ToolCall.new("call_#{i}", "repo_file_read_file", ~s({"input":{"path":"f#{i}.ex"}}))
      ]
    }

    [assistant, ReqLLM.Context.tool_result("call_#{i}", ~s({"value":"ok"}))]
  end

  defp conversation(turns, user_chars \\ 40) do
    [
      ReqLLM.Context.system("You are the Ash harness agent."),
      ReqLLM.Context.user(String.duplicate("t", user_chars))
    ] ++ Enum.flat_map(1..turns, &turn/1)
  end

  defp reasoning_steps(messages) do
    for %{role: :assistant, content: parts} <- messages,
        %{type: :thinking, text: "Reasoning for step " <> rest} <- parts,
        do: rest |> Integer.parse() |> elem(0)
  end

  test "below the line the conversation is untouched" do
    {:ok, prepared} = Harness.AgentRuntime.prepare_messages(nil, conversation(3))
    assert reasoning_steps(prepared) == [1, 2, 3]
  end

  test "past the line only the latest turns keep their reasoning" do
    {:ok, prepared} = Harness.AgentRuntime.prepare_messages(nil, conversation(9))
    steps = reasoning_steps(prepared)

    assert steps != []
    assert length(steps) < 9
    assert Enum.max(steps) == 9
    assert Enum.min(steps) > 1
  end

  test "when the latest turns' reasoning does not fit either, none is sent" do
    {:ok, prepared} = Harness.AgentRuntime.prepare_messages(nil, conversation(11, 25_000))
    assert reasoning_steps(prepared) == []
  end

  test "a conversation that does not fit without reasoning fails the run before the call" do
    assert {:fail, :permanent, "context_window", reason} =
             Harness.AgentRuntime.prepare_messages(nil, conversation(2, 60_000))

    assert reason =~ "of #{@window} tokens"
  end

  test "turned off, the guard leaves a conversation over the line alone" do
    Application.put_env(:harness, :loop, context_window: @window, window_guard: false)
    {:ok, prepared} = Harness.AgentRuntime.prepare_messages(nil, conversation(9))
    assert reasoning_steps(prepared) == Enum.to_list(1..9)
  end

  describe "context_window/0" do
    test "follows the active registry model, and the override wins" do
      reg = Application.get_env(:harness, Harness.Model.Registry)

      on_exit(fn -> Application.put_env(:harness, Harness.Model.Registry, reg) end)

      Application.put_env(
        :harness,
        Harness.Model.Registry,
        Keyword.put(reg || [], :active, "sonnet-5-5")
      )

      Application.delete_env(:harness, :loop)
      assert Harness.AgentRuntime.context_window() == 1_000_000

      Application.put_env(:harness, :loop, context_window: 50_000)
      assert Harness.AgentRuntime.context_window() == 50_000
    end
  end
end
