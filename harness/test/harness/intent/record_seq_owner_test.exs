defmodule Harness.Intent.RecordSeqOwnerTest do
  @moduledoc """
  The seq counter's table must outlive the process that first used it. It used to be
  created (and so owned) by whichever process emitted the first record: an async test
  process or a run's step process. When that process ended, the table went with it and
  a concurrent caller's per-run counter vanished mid-run (a nil or restarted `seq`) —
  the `intent_record_test.exs` suite flake seen in the draw 9 catalog arm.

  Not async: it removes the shared table to force a first caller, which would race
  the async tests that use it.
  """
  use ExUnit.Case, async: false

  alias Harness.Intent.Record

  @table :harness_intent_seq

  defp row(run_id) do
    %{
      "run_id" => run_id,
      "tool" => "apply_edit",
      "args" => "{}",
      "result" => Jason.encode!(%{"ok" => true, "result" => %{"mechanism" => "text"}}),
      "exit_code" => 0
    }
  end

  test "a counter survives the process that created the table" do
    if :ets.whereis(@table) != :undefined, do: :ets.delete(@table)

    # The first caller is a short-lived process; it ends before the next record.
    first = Task.async(fn -> Record.from_tool_call(row("owner-run")) end) |> Task.await()
    assert first.seq == 1

    refute :ets.whereis(@table) == :undefined
    assert Record.from_tool_call(row("owner-run")).seq == 2
  end
end
