defmodule Harness.ToolArgsTest do
  use ExUnit.Case, async: true

  alias Harness.ToolArgs

  test "reads flat and input-wrapped arguments from JSON strings and maps" do
    flat = %{"path" => "lib/a.ex", "old_text" => "a"}

    assert ToolArgs.arguments(flat) == flat
    assert ToolArgs.arguments(Jason.encode!(flat)) == flat
    assert ToolArgs.arguments(%{"input" => flat}) == flat
    assert ToolArgs.arguments(Jason.encode!(%{"input" => flat})) == flat
    assert ToolArgs.arguments(%{input: flat}) == flat
  end

  test "non-object or invalid input is empty" do
    assert ToolArgs.arguments(nil) == %{}
    assert ToolArgs.arguments("not json") == %{}
    assert ToolArgs.arguments("[]") == %{}
    assert ToolArgs.arguments(42) == %{}
  end
end
