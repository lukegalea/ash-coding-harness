defmodule Harness.ToolCall.ApplyEditCastTest do
  @moduledoc """
  What reaches the router is what the action's argument cast leaves. Ash's
  string cast turns "" into nil by default, which made the documented way to
  delete (`new_text: ""`) indistinguishable from a forgotten `new_text`: 20 of
  the 558 apply_edit calls of the 12-10..12 journals. Pure — no
  database, no workspace.
  """

  use ExUnit.Case, async: true

  defp cast(args),
    do: Ash.ActionInput.for_action(Harness.ToolCall, :kit_apply_edit, Map.new(args)).arguments

  test "an empty new_text survives the cast, so an explicit deletion reaches the router" do
    assert %{new_text: ""} = cast(path: "a.ex", old_text: "dead()", new_text: "")
  end

  test "a whitespace-only new_text is also the empty string (a deletion), not nil" do
    assert %{new_text: ""} = cast(path: "a.ex", old_text: "dead()", new_text: " \n")
  end

  test "a missing new_text stays missing, distinct from an empty one" do
    refute Map.get(cast(path: "a.ex", old_text: "x"), :new_text)
    assert is_nil(Map.get(cast(path: "a.ex", old_text: "x", new_text: nil), :new_text))
  end
end
