# SPDX-FileCopyrightText: 2026 Luke Galea
#
# SPDX-License-Identifier: MIT
defmodule Harness.TypedStop do
  @moduledoc """
  A typed stop: a run says why it cannot go on, and ends parked for a person with the
  reason as data (`AshAgent.Run.Park`), never as a pass or a failed attempt.

  The four reasons (`kinds/0`):

  * `:environment_broken` — what the run works in does not work: a dependency, a service
  * `:capability_missing` — it needs a tool or an access it was not given
  * `:test_looks_wrong` — the check it is held to seems to be wrong
  * `:scope_must_change` — the work does not fit the scope it was approved for

  The model reaches this through the `stop` tool (`Harness.ToolCall.stop`): the tool
  validates `kind` and `detail` (`new/1`) and returns a normal tool result. At the next
  model call, `from_messages/1` reads the conversation
  `Harness.AgentRuntime.prepare_messages/2` is about to send: a successful `stop` call in
  the current user turn parks the run as `{:park, :needs_person, park}`. Nothing before a
  person's `resume` note is read again, and a stop that failed validation is not a stop
  (the model sees the refusal and can retry).

  Nothing here changes a verdict, a scope or a tool permission: the run goes `waiting`
  on `blocked_on: :needs_person`, with `park_kind`, the detail in `blocked_reason` and
  the tool call id in `park_evidence`; a person reads it in `Harness.Drive.status/1` and
  lets the run go on with `Harness.Drive.resume/2`.
  """
  alias AshAgent.Run.Park
  alias Harness.Loop.ResultShape

  @kinds [:environment_broken, :capability_missing, :test_looks_wrong, :scope_must_change]
  @tool "stop"

  @doc "The four reasons a run may stop with."
  @spec kinds() :: [atom()]
  def kinds, do: @kinds

  @doc "The model-facing tool name."
  @spec tool() :: String.t()
  def tool, do: @tool

  @doc """
  A checked stop payload from the `stop` tool's arguments (`kind` as a string or atom,
  `detail` text): `{:ok, park}` or `{:error, reason}` naming what does not fit.
  """
  @spec new(map()) :: {:ok, Park.t()} | {:error, String.t()}
  def new(params) when is_map(params) do
    with {:ok, kind} <- kind(params["kind"] || params[:kind]),
         {:ok, detail} <- detail(params["detail"] || params[:detail]) do
      case Park.new(%{kind: kind, detail: detail}) do
        {:ok, park} -> {:ok, park}
        {:error, error} -> {:error, "the stop payload does not fit: " <> inspect(error, limit: 5)}
      end
    end
  end

  def new(_params), do: {:error, "stop takes an object with kind and detail"}

  defp kind(kind) when kind in @kinds, do: {:ok, kind}

  defp kind(kind) when is_binary(kind) do
    name = String.trim(kind)

    Enum.find_value(@kinds, fn k -> if Atom.to_string(k) == name, do: {:ok, k} end) ||
      {:error, "kind must be one of #{Enum.map_join(@kinds, ", ", &Atom.to_string/1)}"}
  end

  defp kind(_kind),
    do: {:error, "kind must be one of #{Enum.map_join(@kinds, ", ", &Atom.to_string/1)}"}

  defp detail(detail) when is_binary(detail) do
    if String.trim(detail) == "",
      do: {:error, "detail is required: a short text for the person"},
      else: {:ok, detail}
  end

  defp detail(_detail), do: {:error, "detail is required: a short text for the person"}

  @doc """
  The typed stop in `messages`, if one is in the current user turn: `{:ok, park}` with the
  tool call reference in `evidence`, or `:none`.
  """
  @spec from_messages([term()]) :: {:ok, Park.t()} | :none
  def from_messages(messages) when is_list(messages) do
    turn =
      messages
      |> Enum.reverse()
      |> Enum.take_while(&(role(&1) != :user))
      |> Enum.reverse()

    results =
      for m <- turn, role(m) == :tool, into: %{} do
        {field(m, :tool_call_id), text(m)}
      end
      |> Enum.reject(fn {id, _} -> not is_binary(id) end)
      |> Map.new()

    turn
    |> Enum.flat_map(fn m ->
      if role(m) == :assistant do
        List.wrap(field(m, :tool_calls))
      else
        []
      end
    end)
    |> Enum.reverse()
    |> Enum.find_value(:none, fn call ->
      {id, name, args} = call_parts(call)
      text = is_binary(id) && Map.get(results, id)

      with true <- tool_name(name) == @tool,
           true <- is_binary(text),
           true <- stopped?(text),
           {:ok, params} <- decode_args(args),
           {:ok, park} <- new(params) do
        evidence = if is_binary(id), do: ["tool_call:" <> id], else: []
        {:ok, %{park | evidence: evidence}}
      else
        _ -> nil
      end
    end)
  end

  def from_messages(_messages), do: :none

  defp stopped?(text) do
    case ResultShape.body(text) do
      %{"ok" => true, "result" => %{"stopped" => true}} -> true
      _ -> false
    end
  end

  defp decode_args(args) when is_map(args), do: {:ok, args}

  defp decode_args(args) when is_binary(args) do
    case Jason.decode(args) do
      {:ok, %{} = map} -> {:ok, map}
      _ -> {:error, "stop arguments are not a JSON object"}
    end
  end

  defp decode_args(_args), do: {:error, "stop arguments are not a JSON object"}

  defp call_parts(%{id: id, function: %{name: name, arguments: args}}), do: {id, name, args}

  defp call_parts(%{"id" => id, "function" => %{"name" => name, "arguments" => args}}),
    do: {id, name, args}

  defp call_parts(%{id: id, function: %{name: name}}), do: {id, name, nil}
  defp call_parts(%{"id" => id, "function" => %{"name" => name}}), do: {id, name, nil}
  defp call_parts(%{id: id, name: name}), do: {id, name, nil}
  defp call_parts(_call), do: {nil, "unknown", nil}

  defp tool_name(name), do: name |> to_string() |> String.split("__") |> List.last()

  defp role(m), do: field(m, :role)

  defp field(m, key) when is_map(m) do
    case Map.fetch(m, key) do
      {:ok, value} -> value
      :error -> Map.get(m, Atom.to_string(key))
    end
  end

  defp field(_m, _key), do: nil

  defp text(m) when is_map(m) do
    case field(m, :content) do
      content when is_binary(content) -> content
      parts when is_list(parts) -> Enum.map_join(parts, &part_text/1)
      _ -> ""
    end
  end

  defp text(_m), do: ""

  defp part_text(%{text: t}) when is_binary(t), do: t
  defp part_text(%{"text" => t}) when is_binary(t), do: t
  defp part_text(t) when is_binary(t), do: t
  defp part_text(_), do: ""
end
