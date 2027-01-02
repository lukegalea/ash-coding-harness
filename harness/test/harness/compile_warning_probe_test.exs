defmodule Harness.CompileWarningProbeTest do
  use ExUnit.Case, async: true

  @tag :compile_warning_probe
  test "test files compile for the warning gate" do
    assert is_binary(System.version())
  end
end
