defmodule Harness.Edit.DiagnosticsTest do
  use ExUnit.Case, async: true

  alias Harness.Edit.Diagnostics

  @vendor """
  Compiling 2 files (.ex)
      warning: AshDecisions.Table.evaluate/2 is undefined (module AshDecisions.Table is not available or is yet to be defined)
      │
   12 │     AshDecisions.Table.evaluate(t, x)
      │
      └─ lib/ash_agent_tools/decisions.ex:12:5: AshAgentTools.Decisions.run/1

      warning: AshBpmn.Process.start/1 is undefined (module AshBpmn.Process is not available or is yet to be defined)
      │
      └─ lib/ash_agent_tools/bpmn.ex:3:1: AshAgentTools.Bpmn.start/1

      warning: variable "y" is unused
      │
      └─ /workspace/vendor/ash_judgments/lib/x.ex:4:3
  Generated harness app
  """

  test "the vendor baseline alone leaves nothing" do
    assert Diagnostics.new_only(@vendor) == ""
  end

  test "a new warning in the harness is kept, the baseline dropped" do
    mine = """
        warning: variable "z" is unused
        │
        └─ lib/harness/note.ex:9:3: Harness.Note
    """

    out = Diagnostics.new_only(@vendor <> mine)
    assert out =~ ~s(variable "z" is unused)
    assert out =~ "lib/harness/note.ex:9"
    refute out =~ "AshDecisions"
    refute out =~ "ash_judgments"
  end

  test "errors are always kept, even when they mention a vendor module" do
    err = "error: undefined function AshBpmn.go/0\n  lib/harness/x.ex:1\n"
    assert Diagnostics.new_only(err) =~ "AshBpmn.go/0"
  end
end
