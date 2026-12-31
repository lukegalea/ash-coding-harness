defmodule HarnessMissionExUnitFormatter do
  @moduledoc false
  # Injected into an overlay test tree and loaded by its wrapper test_helper.
  # Writes the same checks envelope as AshAcceptance.ExUnitFormatter, without
  # requiring the project under test to depend on ash_acceptance.

  use GenServer

  @impl true
  def init(_opts) do
    {:ok,
     %{
       out: System.get_env("ASH_ACCEPTANCE_CHECKS_OUT"),
       suite: System.get_env("ASH_ACCEPTANCE_SUITE"),
       checks: []
     }}
  end

  @impl true
  def handle_cast({:test_finished, %ExUnit.Test{} = test}, state) do
    {:noreply, %{state | checks: [result(test, state.suite) | state.checks]}}
  end

  def handle_cast({:suite_finished, _times}, %{out: out} = state) when is_binary(out) do
    envelope = %{
      "format" => 1,
      "checks" =>
        Enum.sort_by(state.checks, &{&1["file"] || "", &1["name"] || ""})
    }

    File.mkdir_p!(Path.dirname(out))
    File.write!(out, json(envelope))
    {:noreply, state}
  end

  def handle_cast(_event, state), do: {:noreply, state}

  defp result(%ExUnit.Test{} = test, suite) do
    tags = Map.get(test, :tags, %{})
    ac = Map.get(tags, :ac) || Map.get(tags, "ac")
    file = Map.get(tags, :file) || Map.get(tags, "file")
    name = test.name |> to_string() |> String.replace_prefix("test ", "")

    %{
      "file" => relative(file),
      "name" => name,
      "suite" => suite,
      "status" => status(test.state)
    }
    |> then(fn result ->
      if is_nil(ac), do: result, else: Map.put(result, "tags", %{"ac" => ac})
    end)
    |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.new()
  end

  defp relative(file) when is_binary(file),
    do: file |> Path.relative_to(File.cwd!()) |> String.replace("\\", "/")

  defp relative(_file), do: nil

  defp status(nil), do: "passed"
  defp status({:failed, _}), do: "failed"
  defp status({:passed, _}), do: "passed"
  defp status(:passed), do: "passed"
  defp status({:skipped, _}), do: "skipped"
  defp status(_other), do: "skipped"

  # Minimal JSON for the envelope (checks.load/1 validates it with Jason).
  defp json(value), do: IO.iodata_to_binary(enc(value))

  defp enc(nil), do: "null"
  defp enc(true), do: "true"
  defp enc(false), do: "false"
  defp enc(n) when is_integer(n), do: Integer.to_string(n)
  defp enc(bin) when is_binary(bin), do: ["\"", escape(bin), "\""]

  defp enc(list) when is_list(list) do
    ["[", list |> Enum.map(&enc/1) |> Enum.intersperse(","), "]"]
  end

  defp enc(map) when is_map(map) do
    pairs =
      map
      |> Enum.map(fn {key, value} -> {to_string(key), value} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, value} -> [enc(key), ":", enc(value)] end)
      |> Enum.intersperse(",")

    ["{", pairs, "}"]
  end

  defp escape(bin) do
    for <<cp::utf8 <- bin>>, into: "" do
      case cp do
        34 -> "\\\""
        92 -> "\\\\"
        8 -> "\\b"
        10 -> "\\n"
        12 -> "\\f"
        13 -> "\\r"
        9 -> "\\t"
        c when c < 32 -> "\\u" <> String.pad_leading(Integer.to_string(c, 16), 4, "0")
        c -> <<c::utf8>>
      end
    end
  end
end
