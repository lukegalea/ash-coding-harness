defmodule Harness.Loop.ResultShape do
  @moduledoc """
  Reads a tool message's text the way a live run's journal writes it.

  A tool result reaches the model (and the loop guards) as `{"value": "<json string>"}`:
  the generic action's return value, JSON-encoded inside the invocation's `value`. The
  payload is the dispatch envelope, `{"ok": true, "result": {...}}` or
  `{"ok": false, "error": ...}`. `AshAgent.Loop.Guards`' default `failed?` expects the
  bare envelope, so on a live run it read every passing test as failed (and never saw an
  `ok: false`). `failed?/2` is this host's answer, passed to the guards.

  A result that cannot be read is not failed: the guards act on what they can see.
  """

  @test ~w(test run_tests)

  @doc """
  Whether tool `name`'s result `text` failed: an `ok: false` envelope for any tool, and
  for a test tool also a non-zero exit status or a failure count above zero.
  """
  @spec failed?(String.t(), term()) :: boolean()
  def failed?(name, text) when is_binary(text) do
    case body(text) do
      %{"ok" => false} -> true
      %{} = body -> test?(name) and test_failed?(Map.get(body, "result", body))
      nil -> false
    end
  end

  def failed?(_name, _text), do: false

  @doc """
  The dispatch envelope inside `text`: decodes the journal's `{"value": ...}` wrapper
  (a JSON string or a map) when there is one. `nil` when `text` holds no readable map.
  """
  @spec body(term()) :: map() | nil
  def body(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{} = map} -> unwrap(map)
      _ -> nil
    end
  end

  def body(_text), do: nil

  # The envelope itself has an "ok"; only the journal's wrapper is unwrapped.
  defp unwrap(%{"ok" => _} = envelope), do: envelope

  defp unwrap(%{"value" => value}) when is_binary(value) do
    case Jason.decode(value) do
      {:ok, %{} = map} -> map
      _ -> nil
    end
  end

  defp unwrap(%{"value" => %{} = value}), do: value
  defp unwrap(%{} = map), do: map

  defp test?(name),
    do: name |> to_string() |> String.split("__") |> List.last() |> then(&(&1 in @test))

  defp test_failed?(%{"exit_status" => n}) when is_integer(n) and n != 0, do: true
  defp test_failed?(%{"failed" => n}) when is_integer(n) and n > 0, do: true
  defp test_failed?(_result), do: false
end
