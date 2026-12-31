defmodule Harness.ToolCall.ReplayClassTest do
  use ExUnit.Case, async: true

  alias AshAgent.Effects.Info
  alias AshAgent.Invocation.Failure

  @safe ~w(ash_describe ash_search ash_context ash_validate ash_can ash_forbidden ash_rules ash_transitions
           ash_processes ash_process_instance ash_decisions ash_daemon_status read_file list_files memory_search
           kit_read kit_grep kit_glob kit_write handle_peek handle_grep stop)a

  @unsafe ~w(ash_reload run_tests ash_edit kit_edit kit_apply_edit kit_shell kit_run kit_test kit_diagnostics kit_edit_symbol
             kit_edit_section kit_edit_json kit_rewrite)a

  test "every declared tool is classified" do
    declared = Info.effects(Harness.ToolCall) |> Enum.map(& &1.name)
    assert Enum.sort(declared) == Enum.sort(@safe ++ @unsafe)
  end

  test "reads and searches may run again: the reconciler requeues them" do
    for name <- @safe do
      effect = Info.effect(Harness.ToolCall, name)
      assert effect.idempotent? == true

      # the reconciler reads the recorded effects snapshot
      assert Failure.repeatable?(%{
               "idempotent" => effect.idempotent?,
               "open_world" => effect.open_world?
             })
    end
  end

  test "everything else stays with a person" do
    for name <- @unsafe do
      effect = Info.effect(Harness.ToolCall, name)
      assert effect.idempotent? == false

      refute Failure.repeatable?(%{
               "idempotent" => effect.idempotent?,
               "open_world" => effect.open_world?
             })
    end
  end
end
