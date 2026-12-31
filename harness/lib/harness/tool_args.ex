# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.ToolArgs do
  @moduledoc """
  The arguments a model recorded for a tool call, read the same way everywhere.

  A tool call's arguments arrive as a JSON object string, a map, or a map
  whose action input sits under `"input"`: the package serializes tool calls
  as `{"input": {...}}` for a real provider, while a flat call reaches the
  same host-side readers in tests and direct integrations. `arguments/1`
  decodes the recorded form and unwraps the action-input wrapper, so a reader
  that names a tool argument sees the same map the tool loop dispatches.
  """
  @type arguments :: map()

  @doc "Decode recorded arguments (a JSON string or a map) to a map; anything else is empty."
  @spec decode(term()) :: map()
  def decode(nil), do: %{}

  def decode(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = map} -> map
      _ -> %{}
    end
  end

  def decode(%{} = map), do: map
  def decode(_), do: %{}

  @doc "Unwrap an action-input wrapper (`%{\"input\" => %{...}}`) when present."
  @spec unwrap(term()) :: map()
  def unwrap(%{"input" => %{} = inner}), do: inner
  def unwrap(%{input: %{} = inner}), do: inner
  def unwrap(%{} = args), do: args
  def unwrap(_), do: %{}

  @doc "A model tool call's arguments, decoded and unwrapped."
  @spec arguments(term()) :: arguments()
  def arguments(raw), do: raw |> decode() |> unwrap()
end
