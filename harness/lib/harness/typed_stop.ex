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
  validates `kind`, `detail` and the optional structured `needed` request (`new/1`) and
  returns a normal tool result. At the next model call, `from_messages/1` reads the
  conversation `Harness.AgentRuntime.prepare_messages/2` is about to send: a successful
  `stop` call in the current user turn parks the run as `{:park, :needs_person, park}`.
  Nothing before a person's `resume` note is read again, and a stop that failed
  validation is not a stop (the model sees the refusal and can retry).

  `needed` is a request for a person, never an action: capability_missing accepts
  `what` in `tool`, `command`, `dependency`, `data`, `network`, `service`;
  scope_must_change accepts `what` in `path` with a repo-relative path or glob. Each
  entry has a `name` and a `why`; 1 to 5 entries. A stop without `needed` remains valid,
  and `needed` on the other two kinds is refused.

  Nothing here changes a verdict, a scope or a tool permission: the run goes `waiting`
  on `blocked_on: :needs_person`, with `park_kind`, the detail in `blocked_reason` and
  the tool call id in `park_evidence`; a person reads it in `Harness.Drive.status/1` and
  lets the run go on with `Harness.Drive.resume/2`. The structured request is stored
  by `Harness.ParkRequest` with the park, listed across runs, and changes nothing about
  the run's tools, scope or child view.
  """
  alias AshAgent.Run.Park
  alias Harness.Loop.ResultShape

  @kinds [:environment_broken, :capability_missing, :test_looks_wrong, :scope_must_change]
  @needed_kinds [:capability_missing, :scope_must_change]
  @capability_what ~w(tool command dependency data network service)
  @scope_what ~w(path)
  @max_entries 5
  @max_name 500
  @max_why 1_000
  @tool "stop"

  @doc "The four reasons a run may stop with."
  @spec kinds() :: [atom()]
  def kinds, do: @kinds

  @doc "The model-facing tool name."
  @spec tool() :: String.t()
  def tool, do: @tool

  @doc """
  A checked stop payload from the `stop` tool's arguments (`kind` as a string or atom,
  `detail` text, optional `needed` list): `{:ok, park}` or `{:error, reason}` naming
  what does not fit. Kept as the existing caller-facing shape; `new_with_request/1`
  also returns the validated structured request.
  """
  @spec new(map()) :: {:ok, Park.t()} | {:error, String.t()}
  def new(params) do
    case new_with_request(params) do
      {:ok, park, _needed} -> {:ok, park}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Like `new/1`, returning the checked structured request (`[]` when `needed` was not
  given; a list of maps with `"what"`, `"name"` and `"why"` when it was).
  """
  @spec new_with_request(map()) :: {:ok, Park.t(), [map()]} | {:error, String.t()}
  def new_with_request(params) when is_map(params) do
    params = Harness.ToolArgs.unwrap(params)

    with {:ok, kind} <- kind(get(params, "kind")),
         {:ok, detail} <- detail(get(params, "detail")),
         {:ok, needed} <- needed(kind, params) do
      case Park.new(%{kind: kind, detail: detail}) do
        {:ok, park} -> {:ok, park, needed}
        {:error, error} -> {:error, "the stop payload does not fit: " <> inspect(error, limit: 5)}
      end
    end
  end

  def new_with_request(_params), do: {:error, "stop takes an object with kind and detail"}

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

  defp needed(kind, params) do
    value =
      cond do
        Map.has_key?(params, "needed") -> params["needed"]
        Map.has_key?(params, :needed) -> params[:needed]
        true -> nil
      end

    case normalize_needed(value) do
      {:ok, []} ->
        {:ok, []}

      {:ok, list} ->
        cond do
          kind not in @needed_kinds ->
            {:error,
             "needed is only allowed when kind is capability_missing or scope_must_change"}

          length(list) < 1 or length(list) > @max_entries ->
            {:error, "needed must have 1 to 5 entries"}

          true ->
            list
            |> Enum.with_index()
            |> Enum.reduce_while({:ok, []}, fn {entry, index}, {:ok, acc} ->
              case needed_entry(kind, entry, index) do
                {:ok, checked} -> {:cont, {:ok, acc ++ [checked]}}
                {:error, reason} -> {:halt, {:error, reason}}
              end
            end)
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # Small models often send an optional field as an empty list, empty text or null.
  # Those mean "not given" for every kind. A JSON string that decodes to a list or a
  # single object is accepted; any other shape is refused by field name.
  defp normalize_needed(nil), do: {:ok, []}
  defp normalize_needed([]), do: {:ok, []}
  defp normalize_needed(""), do: {:ok, []}

  defp normalize_needed(value) when is_binary(value) do
    trimmed = String.trim(value)

    if trimmed == "" do
      {:ok, []}
    else
      case Jason.decode(trimmed) do
        {:ok, []} -> {:ok, []}
        {:ok, list} when is_list(list) -> {:ok, list}
        {:ok, map} when is_map(map) -> {:ok, [map]}
        _ -> {:error, "needed must be a list of 1 to 5 entries or a JSON list/object"}
      end
    end
  end

  defp normalize_needed(list) when is_list(list), do: {:ok, list}
  defp normalize_needed(map) when is_map(map), do: {:ok, [map]}

  defp normalize_needed(_value) do
    {:error, "needed must be a list of 1 to 5 entries"}
  end

  defp needed_entry(kind, entry, index) when is_map(entry) do
    label = "needed[#{index}]"
    entry = string_keys(entry)
    what = entry["what"]
    name = entry["name"]
    why = entry["why"]
    allowed = if kind == :capability_missing, do: @capability_what, else: @scope_what

    with :ok <- needed_what(what, allowed, label),
         :ok <- needed_name(kind, name, label),
         :ok <- needed_why(why, label) do
      {:ok, %{"what" => what, "name" => name, "why" => why}}
    end
  end

  defp needed_entry(_kind, _entry, index) do
    {:error, "needed[#{index}] must be an object with what, name and why"}
  end

  defp needed_what(what, allowed, label) when is_binary(what) do
    if what in allowed do
      :ok
    else
      {:error, "#{label}.what must be one of #{Enum.join(allowed, ", ")}"}
    end
  end

  defp needed_what(_what, allowed, label) do
    {:error, "#{label}.what must be one of #{Enum.join(allowed, ", ")}"}
  end

  defp needed_name(:scope_must_change, name, label) when is_binary(name) do
    cond do
      String.trim(name) == "" ->
        {:error, "#{label}.name is required: a repo-relative path or glob"}

      String.length(name) > @max_name ->
        {:error, "#{label}.name must be at most #{@max_name} characters"}

      not String.valid?(name) ->
        {:error, "#{label}.name must be readable text"}

      String.starts_with?(name, "/") or String.starts_with?(name, "~") ->
        {:error, "#{label}.name must be repo-relative, not an absolute path"}

      Regex.match?(~r/^[A-Za-z]:[\\\/]/, name) ->
        {:error, "#{label}.name must be repo-relative, not an absolute path"}

      String.contains?(name, "\0") or
          Enum.any?(String.split(name, ~r/[\\\/]/), &(&1 == "..")) ->
        {:error, "#{label}.name must be a repo-relative path or glob without .."}

      true ->
        :ok
    end
  end

  defp needed_name(_kind, name, label) when is_binary(name) do
    cond do
      String.trim(name) == "" ->
        {:error, "#{label}.name is required"}

      String.length(name) > @max_name ->
        {:error, "#{label}.name must be at most #{@max_name} characters"}

      not String.valid?(name) ->
        {:error, "#{label}.name must be readable text"}

      true ->
        :ok
    end
  end

  defp needed_name(_kind, _name, label), do: {:error, "#{label}.name must be a string"}

  defp needed_why(why, label) when is_binary(why) do
    cond do
      String.trim(why) == "" ->
        {:error, "#{label}.why is required: why the run needs it"}

      String.length(why) > @max_why ->
        {:error, "#{label}.why must be at most #{@max_why} characters"}

      not String.valid?(why) ->
        {:error, "#{label}.why must be readable text"}

      true ->
        :ok
    end
  end

  defp needed_why(_why, label), do: {:error, "#{label}.why must be a string"}

  @doc """
  The typed stop in `messages`, if one is in the current user turn: `{:ok, park}` with the
  tool call reference in `evidence`, or `:none`.
  """
  @spec from_messages([term()]) :: {:ok, Park.t()} | :none
  def from_messages(messages) when is_list(messages) do
    case from_messages_with_request(messages) do
      {:ok, park, _needed} -> {:ok, park}
      :none -> :none
    end
  end

  def from_messages(_messages), do: :none

  @doc """
  Like `from_messages/1`, also returning the validated `needed` request (`[]` when the
  stop had none).
  """
  @spec from_messages_with_request([term()]) :: {:ok, Park.t(), [map()]} | :none
  def from_messages_with_request(messages) when is_list(messages) do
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
           {:ok, park, needed} <- new_with_request(params) do
        evidence = if is_binary(id), do: ["tool_call:" <> id], else: []
        {:ok, %{park | evidence: evidence}, needed}
      else
        _ -> nil
      end
    end)
  end

  def from_messages_with_request(_messages), do: :none

  defp stopped?(text) do
    case ResultShape.body(text) do
      %{"ok" => true, "result" => %{"stopped" => true}} -> true
      _ -> false
    end
  end

  defp decode_args(args), do: {:ok, Harness.ToolArgs.arguments(args)}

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

  defp get(map, key) do
    case Map.fetch(map, key) do
      {:ok, value} -> value
      :error -> Map.get(map, String.to_atom(key))
    end
  end

  defp string_keys(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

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
