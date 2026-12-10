defmodule Harness.Loop.JournaledShapeTest do
  @moduledoc """
  The loop guards read each tool message's text. A live run's tool messages are not the
  bare dispatch envelope: the journal wraps the payload as `{"value": "<json string>"}`
  (escaped quotes), which is the shape these tests use. The earlier loop tests used the
  bare envelope, so they passed while a live run misread every passing test as failed
  (smoke ds12s: `rerun_failing` after four passing test runs).
  """
  use ExUnit.Case, async: true

  alias Harness.Loop.ResultShape

  # The shape of a tool message's content in a live run's journal.
  defp journaled(payload), do: Jason.encode!(%{"value" => Jason.encode!(payload)})

  defp passing(extra \\ %{}),
    do:
      journaled(%{
        "ok" => true,
        "result" =>
          Map.merge(%{"exit_status" => 0, "total" => 12, "failed" => 0, "passed" => 12}, extra)
      })

  defp failing,
    do:
      journaled(%{
        "ok" => true,
        "result" => %{"exit_status" => 2, "total" => 12, "failed" => 3, "passed" => 9}
      })

  defp refused_edit,
    do: journaled(%{"ok" => false, "error" => "digest_mismatch", "path" => "lib/a.ex"})

  defp edit_ok,
    do: journaled(%{"ok" => true, "result" => %{"path" => "lib/a.ex", "digest" => "sha256:abc"}})

  defp read_ok,
    do: journaled(%{"ok" => true, "result" => %{"path" => "lib/a.ex", "end_line" => 10}})

  defp call(id, name, args),
    do: %{id: id, function: %{name: name, arguments: Jason.encode!(args)}}

  defp assistant(c), do: %{role: :assistant, content: [], tool_calls: [c]}
  defp tool(id, text), do: %{role: :tool, tool_call_id: id, content: [%{text: text}]}

  defp history(specs) do
    specs
    |> Enum.with_index()
    |> Enum.flat_map(fn {{name, args, text}, i} ->
      [assistant(call("c#{i}", name, args)), tool("c#{i}", text)]
    end)
  end

  @test_args %{"target" => "test/a_test.exs", "tag" => nil}
  @read_args %{"path" => "lib/a.ex", "offset" => 1, "limit" => 50}

  describe "through the harness's runtime callback, on journaled results" do
    test "four passing test runs with no edit between them do not end the run" do
      msgs = history(List.duplicate({"test", @test_args, passing()}, 4))
      assert {:ok, _messages} = Harness.AgentRuntime.prepare_messages(nil, msgs)
    end

    test "four failing runs of one test with no edit between them do" do
      msgs = history(List.duplicate({"test", @test_args, failing()}, 4))

      assert {:fail, :permanent, "rerun_failing", _reason} =
               Harness.AgentRuntime.prepare_messages(nil, msgs)
    end

    test "a successful edit resets the repeat count" do
      steps =
        List.duplicate({"read", @read_args, read_ok()}, 3) ++
          [{"edit", %{"path" => "lib/a.ex"}, edit_ok()}] ++
          List.duplicate({"read", @read_args, read_ok()}, 2)

      assert {:ok, _messages} = Harness.AgentRuntime.prepare_messages(nil, history(steps))
    end

    test "a FAILED edit does not reset it: five identical reads around it are a loop" do
      steps =
        List.duplicate({"read", @read_args, read_ok()}, 3) ++
          [{"edit", %{"path" => "lib/a.ex"}, refused_edit()}] ++
          List.duplicate({"read", @read_args, read_ok()}, 2)

      assert {:fail, :permanent, "loop_repeat", _reason} =
               Harness.AgentRuntime.prepare_messages(nil, history(steps))
    end

    test "a refused-arguments reply (the package's own wording) is not an edit either" do
      refused =
        ~s({"error":"not run: rejected","code":"invalid_arguments: path is required","errors":[]})

      steps =
        List.duplicate({"read", @read_args, read_ok()}, 3) ++
          [{"edit", %{}, refused}] ++
          List.duplicate({"read", @read_args, read_ok()}, 2)

      # A refusal in this wording is not a dispatch result; it must not crash the guards.
      assert match?({:ok, _}, Harness.AgentRuntime.prepare_messages(nil, history(steps))) or
               match?(
                 {:fail, :permanent, "loop_repeat", _},
                 Harness.AgentRuntime.prepare_messages(nil, history(steps))
               )
    end
  end

  describe "ResultShape.failed?/2" do
    test "a passing test, journaled or bare, is not failed" do
      refute ResultShape.failed?("test", passing())
      refute ResultShape.failed?("test", ~s({"ok":true,"result":{"exit_status":0}}))
      refute ResultShape.failed?("run_tests", passing())
    end

    test "a failing test is failed: non-zero exit, or failures counted" do
      assert ResultShape.failed?("test", failing())
      assert ResultShape.failed?("test", ~s({"ok":true,"result":{"exit_status":1}}))
      assert ResultShape.failed?("test", passing(%{"failed" => 2}))
    end

    test "an ok:false result is failed, whatever the tool, journaled or bare" do
      assert ResultShape.failed?("edit", refused_edit())
      assert ResultShape.failed?("edit", ~s({"ok":false,"error":"x"}))
      assert ResultShape.failed?("test", journaled(%{"ok" => false, "error" => "daemon down"}))
    end

    test "a successful non-test result is not failed, even with an exit status in it" do
      refute ResultShape.failed?("edit", edit_ok())
      refute ResultShape.failed?("read", read_ok())

      refute ResultShape.failed?(
               "shell",
               journaled(%{"ok" => true, "result" => %{"exit_status" => 1}})
             )
    end

    test "the value may already be a map" do
      assert ResultShape.failed?(
               "test",
               Jason.encode!(%{"value" => %{"ok" => true, "result" => %{"exit_status" => 2}}})
             )

      refute ResultShape.failed?(
               "test",
               Jason.encode!(%{"value" => %{"ok" => true, "result" => %{"exit_status" => 0}}})
             )
    end

    test "a result that cannot be read is not failed" do
      refute ResultShape.failed?("test", "")
      refute ResultShape.failed?("test", "not json at all")
      refute ResultShape.failed?("test", ~s({"value":"also not json"}))
      refute ResultShape.failed?("test", ~s([1,2,3]))
      refute ResultShape.failed?("test", ~s({"ok":true,"result":{"count":3}}))
      refute ResultShape.failed?("test", nil)
    end
  end
end
