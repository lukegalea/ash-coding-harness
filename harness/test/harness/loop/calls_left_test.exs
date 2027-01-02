defmodule Harness.Loop.CallsLeftTest do
  use ExUnit.Case, async: true

  alias Harness.Loop.CallsLeft

  defp tool(id, text), do: %{role: :tool, tool_call_id: id, content: [%{text: text}]}
  defp assistant(id), do: %{role: :assistant, content: [], tool_calls: [%{id: id, name: "read"}]}

  defp text_of(%{content: content}) when is_binary(content), do: content

  defp text_of(%{content: parts}) when is_list(parts) do
    Enum.map_join(parts, "", fn
      %{text: text} when is_binary(text) -> text
      other -> to_string(other)
    end)
  end

  describe "annotate/3" do
    test "nothing changes while more than 20% of the calls remain" do
      messages = [assistant("c1"), tool("c1", "ok"), assistant("c2"), tool("c2", "ok")]

      assert CallsLeft.annotate(messages, 120, 95) == messages
    end

    test "at 20% the newest tool result carries the remaining count, and earlier results do not" do
      messages = [assistant("c1"), tool("c1", "first"), assistant("c2"), tool("c2", "second")]
      annotated = CallsLeft.annotate(messages, 120, 96)

      assert text_of(Enum.at(annotated, 1)) == "first"
      assert text_of(Enum.at(annotated, 3)) =~ "24 of 120 tool calls remain"
      refute text_of(Enum.at(annotated, 3)) =~ "final answer"
    end

    test "at the last few calls it says to finish with the final answer" do
      messages = [assistant("c1"), tool("c1", "ok")]

      assert text_of(Enum.at(CallsLeft.annotate(messages, 120, 118), 1)) =~
               "Only 2 of 120 tool calls remain"

      assert text_of(Enum.at(CallsLeft.annotate(messages, 20, 17), 1)) =~
               "Only 3 of 20 tool calls remain"

      assert text_of(Enum.at(CallsLeft.annotate(messages, 120, 118), 1)) =~ "final answer"
      assert text_of(Enum.at(CallsLeft.annotate(messages, 20, 17), 1)) =~ "final answer"
    end

    test "the threshold is 20% for a small budget too" do
      messages = [assistant("c1"), tool("c1", "ok")]

      assert text_of(Enum.at(CallsLeft.annotate(messages, 20, 16), 1)) =~
               "4 of 20 tool calls remain"

      refute text_of(Enum.at(CallsLeft.annotate(messages, 20, 16), 1)) =~ "final answer"
      assert CallsLeft.annotate(messages, 20, 15) == messages
    end

    test "no tool message means nothing to annotate" do
      messages = [%{role: :user, content: "go"}, assistant("c1")]
      assert CallsLeft.annotate(messages, 10, 10) == messages
    end

    test "a string content and string-keyed message are handled" do
      messages = [assistant("c1"), %{"role" => "tool", "content" => "plain"}]
      annotated = CallsLeft.annotate(messages, 10, 9)

      assert Enum.at(annotated, 1)["content"] =~
               "Only 1 of 10 tool calls remain"
    end

    test "an absent limit leaves the messages alone" do
      messages = [assistant("c1"), tool("c1", "ok")]
      assert CallsLeft.annotate(messages, nil, 10) == messages
    end
  end

  describe "the recorded setting" do
    test "record/1 adds on by default and keeps an explicit value" do
      assert CallsLeft.record(%{}) == %{"_harness_calls_left" => "on"}

      assert CallsLeft.record(%{"_harness_calls_left" => "off"}) == %{
               "_harness_calls_left" => "off"
             }
    end

    test "enabled?/1 is true only for a recorded on value" do
      assert CallsLeft.enabled?(%{variables: %{"_harness_calls_left" => "on"}})
      refute CallsLeft.enabled?(%{variables: %{"_harness_calls_left" => "off"}})
      refute CallsLeft.enabled?(%{variables: %{}})
      refute CallsLeft.enabled?(nil)
      refute CallsLeft.enabled?(:run)
    end
  end

  describe "Harness.AgentRuntime integration" do
    defp run(setting) do
      %{
        id: "run-calls-left",
        variables: setting && %{"_harness_calls_left" => setting},
        envelope: %{"tool_calls" => 20},
        tool_call_count: 17
      }
    end

    defp conversation do
      [
        %{role: :user, content: "go"},
        assistant("c1"),
        tool("c1", ~s({"ok":true}))
      ]
    end

    test "annotates the newest tool result only when the setting is recorded on" do
      assert {:ok, messages} =
               Harness.AgentRuntime.prepare_messages(run("on"), conversation())

      assert Enum.at(messages, 2) |> text_of() =~ "Only 3 of 20 tool calls remain"
      assert Enum.at(messages, 2) |> text_of() =~ "final answer"
    end

    test "leaves the conversation alone without the recorded setting" do
      messages = conversation()
      assert {:ok, ^messages} = Harness.AgentRuntime.prepare_messages(run(nil), messages)
      assert {:ok, ^messages} = Harness.AgentRuntime.prepare_messages(run("off"), messages)
    end

    test "uses the smaller of the envelope and the version limit, counting children too" do
      limited = %{
        id: "run-two-limits",
        variables: %{"_harness_calls_left" => "on"},
        envelope: %{"tool_calls" => 120},
        tool_call_count: 95,
        delegated: %{"spent" => %{"tool_calls" => 2}, "held" => %{}},
        __metadata__: %{agent_version: %{limits: %{max_tool_calls: 100}}}
      }

      assert {:ok, messages} =
               Harness.AgentRuntime.prepare_messages(limited, conversation())

      result = Enum.at(messages, 2) |> text_of()
      assert result =~ "Only 3 of 100 tool calls remain"
      assert result =~ "final answer"

      direct =
        limited
        |> Map.put(:tool_call_count, 97)
        |> Map.delete(:delegated)

      assert {:ok, direct_messages} =
               Harness.AgentRuntime.prepare_messages(direct, conversation())

      direct_result = Enum.at(direct_messages, 2) |> text_of()
      assert direct_result =~ "Only 3 of 100 tool calls remain"
    end
  end
end
