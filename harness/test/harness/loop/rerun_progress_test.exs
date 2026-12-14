defmodule Harness.Loop.RerunProgressTest do
  @moduledoc """
  The progress-aware `rerun_failing` guard. The conversations are built in the journal's
  shape (`{"value": "<json string>"}`), as in `JournaledShapeTest`; the pattern under test is the one the
  study read on every recorded kill: four failing runs of ONE test call, `apply_edit` calls between them,
  a different failure each time.
  """
  use ExUnit.Case, async: false

  alias Harness.Loop.RerunProgress

  defp journaled(payload), do: Jason.encode!(%{"value" => Jason.encode!(payload)})

  defp failing(tests, opts \\ []) do
    failures =
      for t <- tests do
        %{
          "line" => Keyword.get(opts, :line, 10),
          "message" => Keyword.get(opts, :message, "Assertion with == failed\nleft: 1\nright: 2"),
          "module" => "Harness.NoteTest",
          "file" => "test/harness/note_test.exs",
          "test" => t
        }
      end

    journaled(%{
      "ok" => true,
      "result" => %{
        "exit_status" => 2,
        "total" => 8,
        "failed" => length(tests),
        "failures" => failures
      }
    })
  end

  defp edit_ok,
    do:
      journaled(%{
        "ok" => true,
        "result" => %{"path" => "test/harness/note_test.exs", "diff" => "..."}
      })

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

  @test_args %{"target" => "test/harness/note_test.exs", "tag" => nil}
  @edit_args %{"path" => "test/harness/note_test.exs", "old_text" => "a", "new_text" => "b"}

  # the recorded shape of a killed run: test, apply_edit, test, apply_edit, test, apply_edit, test
  defp moving_failures(names_by_run, mutator \\ "apply_edit") do
    names_by_run
    |> Enum.with_index()
    |> Enum.flat_map(fn {names, i} ->
      run = {"test", @test_args, failing(names, line: 10 + i)}

      if i == 0,
        do: [run],
        else: [{mutator, Map.put(@edit_args, "new_text", "b#{i}"), edit_ok()}, run]
    end)
  end

  describe "stalled?/2" do
    test "four reruns of one failure that does not move are a loop (line numbers and timings are noise)" do
      msgs =
        history(
          for i <- 1..4,
              do:
                {"test", @test_args,
                 failing(["a", "b"], line: 10 + i, message: "Finished in 0.#{i} seconds\nleft: 1")}
        )

      assert RerunProgress.stalled?(msgs)
    end

    test "four reruns whose failing set changes are progress" do
      msgs =
        history(
          for names <- [["a", "b"], ["a", "b"], ["a"], ["a"]],
              do: {"test", @test_args, failing(names)}
        )

      refute RerunProgress.stalled?(msgs)
    end

    test "the same failing test with a different error each time is progress" do
      msgs =
        history(
          for m <- [
                "undefined function f/1",
                "undefined function g/2",
                "key :x not found",
                "key :y not found"
              ],
              do: {"test", @test_args, failing(["a"], message: m)}
        )

      refute RerunProgress.stalled?(msgs)
    end

    test "only the LAST four reruns count: earlier movement is forgotten once the failure stops moving" do
      msgs =
        history([
          {"test", @test_args, failing(["a", "b", "c"])},
          {"test", @test_args, failing(["a"])},
          {"test", @test_args, failing(["a"])},
          {"test", @test_args, failing(["a"])},
          {"test", @test_args, failing(["a"])}
        ])

      assert RerunProgress.stalled?(msgs)
    end

    test "fewer than four reruns are not stalled, and a chain ended by a passing run is not a chain" do
      refute RerunProgress.stalled?(
               history(for _ <- 1..3, do: {"test", @test_args, failing(["a"])})
             )

      passing =
        journaled(%{"ok" => true, "result" => %{"exit_status" => 0, "total" => 8, "failed" => 0}})

      refute RerunProgress.stalled?(
               history(
                 List.duplicate({"test", @test_args, failing(["a"])}, 4) ++
                   [{"test", @test_args, passing}]
               )
             )
    end

    test "a successful apply_edit ends the chain; an unchanged failure after it needs four reruns again" do
      stuck = List.duplicate({"test", @test_args, failing(["a"])}, 3)
      msgs = history(stuck ++ [{"apply_edit", @edit_args, edit_ok()}] ++ stuck)
      refute RerunProgress.stalled?(msgs)

      assert RerunProgress.stalled?(
               history(
                 stuck ++
                   [{"apply_edit", @edit_args, edit_ok()}] ++
                   stuck ++ [{"test", @test_args, failing(["a"])}]
               )
             )
    end
  end

  describe "through Harness.AgentRuntime.prepare_messages/2" do
    setup do
      before = Application.get_env(:harness, :rerun_guard)
      on_exit(fn -> Application.put_env(:harness, :rerun_guard, before) end)
      :ok
    end

    test "the recorded kill pattern (reruns across successful apply_edit calls) is no kill with the flag off or on: apply_edit is an edit" do
      msgs = history(moving_failures([["a", "b"], ["a", "b"], ["a"], ["a"]]))

      for flag <- [nil, :progress] do
        Application.put_env(:harness, :rerun_guard, flag)
        assert {:ok, _messages} = Harness.AgentRuntime.prepare_messages(nil, msgs)
      end
    end

    test "a workspace change the guard does not know as an edit (a shell call between the reruns): the kill is overruled only when the failure moved" do
      msgs = history(moving_failures([["a", "b"], ["a", "b"], ["a"], ["a"]], "shell"))
      same = history(moving_failures([["a"], ["a"], ["a"], ["a"]], "shell"))

      Application.put_env(:harness, :rerun_guard, nil)

      assert {:fail, :permanent, "rerun_failing", _} =
               Harness.AgentRuntime.prepare_messages(nil, msgs)

      Application.put_env(:harness, :rerun_guard, :progress)
      assert {:ok, _messages} = Harness.AgentRuntime.prepare_messages(nil, msgs)

      assert {:fail, :permanent, "rerun_failing", _} =
               Harness.AgentRuntime.prepare_messages(nil, same)
    end

    test "flag on: with no edit between them, four identical failures still end the run" do
      Application.put_env(:harness, :rerun_guard, :progress)
      msgs = history(List.duplicate({"test", @test_args, failing(["a"])}, 4))

      assert {:fail, :permanent, "rerun_failing", _} =
               Harness.AgentRuntime.prepare_messages(nil, msgs)
    end

    test "flag on: four identical failures after the last apply_edit still end the run" do
      Application.put_env(:harness, :rerun_guard, :progress)

      msgs =
        history(
          [{"test", @test_args, failing(["z"])}, {"apply_edit", @edit_args, edit_ok()}] ++
            List.duplicate({"test", @test_args, failing(["a"], line: 7)}, 4)
        )

      assert {:fail, :permanent, "rerun_failing", _} =
               Harness.AgentRuntime.prepare_messages(nil, msgs)
    end

    test "flag on: a failure that moved is not a free pass once it stops moving for four reruns" do
      Application.put_env(:harness, :rerun_guard, :progress)

      # the package's chain: four failing reruns across successful apply_edit calls (edit-class, so these edits
      # reset it); after the last edit the failure is unchanged four times
      msgs =
        history(
          moving_failures([["a", "b"], ["a"]]) ++
            [{"apply_edit", @edit_args, edit_ok()}] ++
            List.duplicate({"test", @test_args, failing(["a"])}, 4)
        )

      assert {:fail, :permanent, "rerun_failing", _} =
               Harness.AgentRuntime.prepare_messages(nil, msgs)
    end
  end
end
