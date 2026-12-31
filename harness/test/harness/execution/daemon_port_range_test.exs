defmodule Harness.Execution.DaemonPortRangeTest do
  use ExUnit.Case, async: true

  alias Harness.Execution.DaemonPortRange

  test "parses a valid range and keeps the default when unset" do
    assert DaemonPortRange.parse!(nil) == {4100, 4119}
    assert DaemonPortRange.parse!("") == {4100, 4119}
    assert DaemonPortRange.parse!("4120-4139") == {4120, 4139}
  end

  test "refuses a malformed range instead of silently using the default" do
    for bad <- ["4120", "a-b", "0-10", "12-11", "1-70000", "4120-", "-4139"] do
      assert_raise ArgumentError, ~r/HARNESS_DAEMON_PORT_RANGE/, fn ->
        DaemonPortRange.parse!(bad)
      end
    end
  end
end
