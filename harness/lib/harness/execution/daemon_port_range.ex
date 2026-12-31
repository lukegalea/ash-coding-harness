# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.Execution.DaemonPortRange do
  @moduledoc """
  Parses `HARNESS_DAEMON_PORT_RANGE` (`START-END`). An unset value keeps the
  default range; a malformed value raises so a second runtime cannot silently
  fall back to the ports of another copy.
  """

  @default {4100, 4119}

  @spec parse!(String.t() | nil) :: {pos_integer(), pos_integer()}
  def parse!(nil), do: @default
  def parse!(""), do: @default

  def parse!(value) when is_binary(value) do
    with [first, last] <- String.split(value, "-", parts: 2),
         {a, ""} <- Integer.parse(first),
         {b, ""} <- Integer.parse(last),
         true <- a > 0 and b >= a and b <= 65_535 do
      {a, b}
    else
      _ ->
        raise ArgumentError,
              "HARNESS_DAEMON_PORT_RANGE must be START-END with 0 < START <= END <= 65535, got #{inspect(value)}"
    end
  end

  def parse!(value) do
    raise ArgumentError,
          "HARNESS_DAEMON_PORT_RANGE must be START-END, got #{inspect(value)}"
  end
end
