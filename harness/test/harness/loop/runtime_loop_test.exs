defmodule Harness.Loop.RuntimeLoopTest do
  @moduledoc """
  The harness's side of the package's loop discipline: its tool names reach the
  guards, and the guards act on a history made of them.
  """
  use ExUnit.Case, async: false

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

  # ReqLLM message content: a plain string or a list of text parts.
  defp text_of(%{content: content}) when is_binary(content), do: content

  defp text_of(%{content: parts}) when is_list(parts) do
    Enum.map_join(parts, "", fn
      %{text: t} when is_binary(t) -> t
      t when is_binary(t) -> t
      _ -> ""
    end)
  end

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

  # The dynamic structured-edit note, gated by config
  # :harness, :edit_policy (runtime.exs reads HARNESS_EDIT_POLICY, defaulting
  # the policy on outside test; test ignores the variable — these tests set
  # the config explicitly).
  describe "the edit-policy note (config :harness, :edit_policy)" do
    setup do
      previous = Application.get_env(:harness, :edit_policy, false)
      Application.put_env(:harness, :edit_policy, true)
      on_exit(fn -> Application.put_env(:harness, :edit_policy, previous) end)
      :ok
    end

    defp big_edit_step do
      {"edit",
       %{
         "path" => "lib/harness/note.ex",
         "old_text" => "def a do\n  1\n  2\n  3\nend",
         "new_text" => "def a do\n  1\n  2\nend"
       }, @ok}
    end

    test "a big plain .ex edit appends a steering note message after the history" do
      msgs = history([big_edit_step()])
      assert {:ok, prepared} = Harness.AgentRuntime.prepare_messages(nil, msgs)

      # The package's guards may have appended their own note (an unverified
      # edit steers); ours is the one naming the file and the line count.
      assert [note] =
               Enum.filter(
                 prepared -- msgs,
                 &(text_of(&1) =~ "edit on lib/harness/note.ex rewrote")
               )

      assert %{role: :user} = note
      assert text_of(note) =~ "<steering>"
      assert text_of(note) =~ "edit_symbol"
    end

    test "no qualifying edit appends nothing of ours (the package's guards may still steer)" do
      msgs =
        history([
          {"edit", %{"path" => "lib/a.ex", "old_text" => "x = 1", "new_text" => "x = 2"}, @ok}
        ])

      assert {:ok, prepared} = Harness.AgentRuntime.prepare_messages(nil, msgs)
      refute Enum.any?(prepared -- msgs, &(text_of(&1) =~ "rewrote"))
    end

    test "flag off: nothing beyond the package's own steering is appended" do
      Application.put_env(:harness, :edit_policy, false)
      msgs = history([big_edit_step()])
      assert {:ok, off} = Harness.AgentRuntime.prepare_messages(nil, msgs)

      Application.put_env(:harness, :edit_policy, true)
      assert {:ok, on} = Harness.AgentRuntime.prepare_messages(nil, msgs)
      assert [%{role: :user} = ours] = on -- off
      assert text_of(ours) =~ "edit on lib/harness/note.ex rewrote 5 lines"
    end

    test "a package fail-fast still fails with the note machinery on" do
      msgs = history(List.duplicate({"read", %{"path" => "a"}, @ok}, 5))

      assert {:fail, :permanent, "loop_repeat", _} =
               Harness.AgentRuntime.prepare_messages(nil, msgs)
    end
  end
end
