defmodule Harness.Loop.ToolClassesTest do
  @moduledoc """
  The loop guards' edit class comes from the tool declarations. Before, `@loop_tools` named
  `ash_edit` only: a successful `apply_edit` between four failing reruns did not reset the count (24 of 24
  `rerun_failing` kills in a study of recorded runs), and the other two reset-by-edit guards (`loop_repeat`,
  `no_progress_reading`) counted straight through the run's edits too.

  The conversations are built in the journal's shape (`{"value": "<json string>"}`) and go through
  `Harness.AgentRuntime.prepare_messages/2`, the path a live run's every model call takes.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Effects.Info, as: Effects

  setup do
    before = Application.get_env(:harness, :rerun_guard)
    Application.put_env(:harness, :rerun_guard, nil)
    on_exit(fn -> Application.put_env(:harness, :rerun_guard, before) end)
  end

  defp journaled(payload), do: Jason.encode!(%{"value" => Jason.encode!(payload)})

  defp failing_test do
    journaled(%{
      "ok" => true,
      "result" => %{
        "exit_status" => 2,
        "total" => 8,
        "failed" => 1,
        "failures" => [
          %{
            "line" => 10,
            "message" => "left: 1",
            "module" => "Harness.NoteTest",
            "file" => "test/note_test.exs",
            "test" => "a"
          }
        ]
      }
    })
  end

  defp ok_result, do: journaled(%{"ok" => true, "result" => %{"path" => "lib/harness/note.ex"}})

  defp history(specs) do
    specs
    |> Enum.with_index()
    |> Enum.flat_map(fn {{name, args, text}, i} ->
      [
        %{
          role: :assistant,
          content: [],
          tool_calls: [%{id: "c#{i}", function: %{name: name, arguments: Jason.encode!(args)}}]
        },
        %{role: :tool, tool_call_id: "c#{i}", content: [%{text: text}]}
      ]
    end)
  end

  defp run_test_call, do: {"test", %{"target" => "test/note_test.exs"}, failing_test()}

  defp edit_call(tool, n \\ 0),
    do: {tool, %{"path" => "lib/harness/note.ex", "n" => n}, ok_result()}

  defp read_call(n), do: {"read", %{"path" => "lib/harness/file_#{n}.ex"}, ok_result()}

  defp guard(specs), do: Harness.AgentRuntime.prepare_messages(nil, history(specs))

  # the declared mutating tools, read here straight from the declarations (not through the module under test)
  defp declared_edit_tools do
    for %{name: name, action: action} <- AshAi.Info.tools(Harness.ToolCall),
        match?(
          %{kind: kind} when kind in [:edit, :delete, :move],
          Effects.effect(Harness.ToolCall, action)
        ),
        do: Atom.to_string(name)
  end

  describe "the declarations" do
    test "every model-facing tool's action carries an effects declaration" do
      for tool <- AshAi.Info.tools(Harness.ToolCall) do
        assert %{kind: kind} = Effects.effect(Harness.ToolCall, tool.action),
               "#{tool.name} has no effects declaration"

        assert kind in AshAgent.Effects.Effect.kinds()
      end
    end

    test "the file-changing tools the host exposes are all declared as edits" do
      assert ~w(apply_edit ash_edit edit edit_json edit_section edit_symbol rewrite write) --
               declared_edit_tools() == []
    end

    test "the test, shell and diagnostics tools are not edits: the guards must keep seeing a test as a test" do
      edit = Harness.Loop.ToolClasses.edit_tools()

      for tool <- ~w(test run_tests shell run diagnostics read grep glob read_file list_files),
          do: refute(tool in edit, tool)
    end

    test "edit_tools/0 is exactly the declared mutating tools" do
      assert Enum.sort(Harness.Loop.ToolClasses.edit_tools()) == Enum.sort(declared_edit_tools())
    end
  end

  describe "rerun_failing" do
    test "every declared mutating tool resets the count: two failing reruns, the edit, two more are no kill" do
      assert declared_edit_tools() != []

      for tool <- declared_edit_tools() do
        assert {:ok, _} =
                 guard([
                   run_test_call(),
                   run_test_call(),
                   edit_call(tool),
                   run_test_call(),
                   run_test_call()
                 ]),
               tool
      end
    end

    test "test, apply_edit, test, test, test: four failing runs of one test with an edit among them are not four in a row" do
      assert {:ok, _} =
               guard([
                 run_test_call(),
                 edit_call("apply_edit"),
                 run_test_call(),
                 run_test_call(),
                 run_test_call()
               ])
    end

    test "four identical failing tests with no edit between still end the run" do
      assert {:fail, :permanent, "rerun_failing", _} = guard(List.duplicate(run_test_call(), 4))
    end

    test "four failing reruns AFTER the last apply_edit still end the run" do
      specs = [run_test_call(), edit_call("apply_edit")] ++ List.duplicate(run_test_call(), 4)
      assert {:fail, :permanent, "rerun_failing", _} = guard(specs)
    end

    test "a failed apply_edit changes nothing and does not reset the count" do
      failed =
        {"apply_edit", %{"path" => "lib/harness/note.ex"},
         journaled(%{"ok" => false, "error" => "stale digest"})}

      assert {:fail, :permanent, "rerun_failing", _} =
               guard([run_test_call(), run_test_call(), failed, run_test_call(), run_test_call()])
    end
  end

  describe "loop_repeat and no_progress_reading" do
    test "the identical-call count runs from the last apply_edit: 4 + edit + 4 is no kill, 8 with no edit is" do
      assert {:ok, _} =
               guard(
                 List.duplicate(read_call(1), 4) ++
                   [edit_call("apply_edit")] ++ List.duplicate(read_call(1), 4)
               )

      assert {:fail, :permanent, "loop_repeat", _} = guard(List.duplicate(read_call(1), 8))
    end

    test "the reads-without-an-edit count runs from the last apply_edit: 30 + edit + 30 is no kill, 41 with no edit is" do
      reads = fn range -> for n <- range, do: read_call(n) end

      assert {:ok, _} = guard(reads.(1..30) ++ [edit_call("apply_edit")] ++ reads.(31..60))
      assert {:fail, :permanent, "no_progress_reading", _} = guard(reads.(1..41))
    end
  end
end
