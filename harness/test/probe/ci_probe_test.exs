defmodule Harness.CiProbeTest do
  use ExUnit.Case, async: true

  test "the gate must fail on this" do
    assert 1 + 1 == 3
  end
end
