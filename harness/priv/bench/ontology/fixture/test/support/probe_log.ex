defmodule Fixture.ProbeLog do
  @moduledoc """
  Keeps what a read-path test observed, one JSON line per observation, in the file
  `FIXTURE_PROBE_LOG` names. With the variable unset it keeps nothing.
  """

  @doc "Records `observed` under `item`."
  def record(item, observed) do
    case System.get_env("FIXTURE_PROBE_LOG") do
      nil ->
        :ok

      path ->
        line = Jason.encode!(%{item: item, observed: plain(observed)})
        File.write!(path, line <> "\n", [:append])
    end
  end

  defp plain(value) when is_map(value) and not is_struct(value),
    do: Map.new(value, fn {k, v} -> {to_string(k), plain(v)} end)

  defp plain(value) when is_list(value), do: Enum.map(value, &plain/1)
  defp plain(value) when is_binary(value) or is_number(value) or is_boolean(value), do: value
  defp plain(nil), do: nil
  defp plain(value) when is_atom(value), do: inspect(value)
  defp plain(value) when is_tuple(value), do: value |> Tuple.to_list() |> plain()
  defp plain(value), do: inspect(value)
end
