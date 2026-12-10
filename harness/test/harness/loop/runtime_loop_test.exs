defmodule Harness.Loop.RuntimeLoopTest do
  @moduledoc """
  The harness's side of the package's loop discipline: its tool names reach the
  guards, and the guards act on a history made of them.
  """
  use ExUnit.Case, async: true

  defp call(id, name, args),
    do: %{id: id, function: %{name: name, arguments: Jason.encode!(args)}}

  defp assistant(c), do: %{role: :assistant, content: [], tool_calls: [c]}
  defp result(id, text), do: %{role: :tool, tool_call_id: id, content: [%{text: text}]}

  defp history(specs) do
    specs
    |> Enum.with_index()
    |> Enum.flat_map(fn {{name, args, text}, i} ->
      [assistant(call("c#{i}", name, args)), result("c#{i}", text)]
    end)
  end

  @ok ~s({"ok":true})
  @green ~s({"ok":true,"result":{"exit_status":0}})

  test "a clean history passes through" do
    msgs = [%{role: :user, content: "go"}] ++ history([{"read", %{"path" => "a"}, @ok}])
    assert {:ok, ^msgs} = Harness.AgentRuntime.prepare_messages(nil, msgs)
  end

  test "five identical calls fail the run with the guard's code" do
    msgs = history(List.duplicate({"read", %{"path" => "a"}, @ok}, 5))

    assert {:fail, :permanent, "loop_repeat", _reason} =
             Harness.AgentRuntime.prepare_messages(nil, msgs)
  end

  test "edit, then the same test five times over, is not a repeat" do
    steps =
      for i <- 1..5,
          step <- [
            {"ash_edit", %{"name_path" => "X", "value" => i}, @ok},
            {"run_tests", %{"target" => "test/a_test.exs"}, @green}
          ],
          do: step

    assert {:ok, _messages} = Harness.AgentRuntime.prepare_messages(nil, history(steps))
  end

  test "this host's read tools count as reads" do
    msgs = history(for i <- 1..40, do: {"ash_describe", %{"name" => "r#{i}"}, @ok})

    assert {:fail, :permanent, "no_progress_reading", _reason} =
             Harness.AgentRuntime.prepare_messages(nil, msgs)
  end

  # The package fails closed: a guard or a callback that raises stops the run before the
  # model call. So the host must not hand it, or let it hit, a shape a live run produces.
  describe "fails closed, so shapes a live run produces must not raise" do
    test "the coding kit's own tool names (read, grep, glob, edit, write, shell, test, diagnostics)" do
      steps =
        for name <- ~w(read grep glob edit write shell test diagnostics memory_search handle_peek),
            do: {name, %{"path" => name}, @ok}

      assert {:ok, _messages} = Harness.AgentRuntime.prepare_messages(nil, history(steps))
    end

    test "arguments that are already a map, an empty map, or absent" do
      msgs = [
        %{role: :user, content: "go"},
        assistant(%{id: "m1", function: %{name: "read", arguments: %{"path" => "a"}}}),
        result("m1", @ok),
        assistant(%{id: "m2", function: %{name: "edit", arguments: "{}"}}),
        result("m2", ~s({"ok":false,"error":"invalid_arguments"})),
        assistant(%{id: "m3", function: %{name: "glob"}}),
        result("m3", @ok)
      ]

      assert {:ok, _messages} = Harness.AgentRuntime.prepare_messages(nil, msgs)
    end

    test "a tool message with no content, a plain-string content, and a text-only assistant turn" do
      msgs = [
        %{role: :system, content: "rules"},
        %{role: :user, content: "go"},
        %{role: :assistant, content: "thinking out loud", tool_calls: nil},
        assistant(call("n1", "read", %{"path" => "a"})),
        %{role: :tool, tool_call_id: "n1", content: nil},
        assistant(call("n2", "read", %{"path" => "b"})),
        %{role: :tool, tool_call_id: "n2", content: "plain text result"}
      ]

      assert {:ok, _messages} = Harness.AgentRuntime.prepare_messages(nil, msgs)
    end

    test "an empty conversation, and one with no assistant turn yet" do
      assert {:ok, []} = Harness.AgentRuntime.prepare_messages(nil, [])
      msgs = [%{role: :system, content: "rules"}, %{role: :user, content: "go"}]
      assert {:ok, ^msgs} = Harness.AgentRuntime.prepare_messages(nil, msgs)
    end
  end
end
