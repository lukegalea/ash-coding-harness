defmodule Harness.Edit.FacadeInterpretTest do
  use ExUnit.Case, async: true

  alias Harness.Edit.Facade

  test "a rejected edit returns the task's JSON report" do
    stdout = ~s({"error":"post_edit_gate_failed","reverted?":true,"is_error?":true})

    assert {:error, {:edit_rejected, %{"error" => "post_edit_gate_failed", "reverted?" => true}}} =
             Facade.interpret(1, stdout, "")
  end

  test "non-baseline diagnostics ride along on the report" do
    assert {:error, {:edit_rejected, %{"diagnostics" => "warning: mine"}}} =
             Facade.interpret(1, ~s({"error":"x"}), "warning: mine")
  end

  test "a success decodes the report" do
    assert {:ok, 0, %{"current_digest" => "abc"}} =
             Facade.interpret(0, ~s({"current_digest":"abc"}\n), "")
  end

  test "a non-JSON failure keeps stdout and diagnostics, never raises" do
    assert {:error, {:nonzero_exit, 1, %{"stdout" => "boom", "diagnostics" => "error: x"}}} =
             Facade.interpret(1, "boom", "error: x")
  end
end
