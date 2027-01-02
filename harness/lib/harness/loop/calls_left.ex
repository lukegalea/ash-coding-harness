defmodule Harness.Loop.CallsLeft do
  @moduledoc """
  The remaining tool-call budget notice, appended to the latest tool result
  only once 20% or fewer of the run's tool calls remain. At the last few calls
  it says to finish with the answer.

  Off by default for a run that has no recorded setting: `Harness.Drive` and
  `Harness.Mission.Missions` record `variables["_harness_calls_left"] = "on"`
  when they start a run. A frozen bench row (a direct `AshAgent.Run` start,
  or a row recorded before the setting existed) has no such key, so its model
  reads exactly what it read before. `"off"` opts a started run out.

  The notice is added to the prepared conversation for one model call; it is
  not recorded on the run or in the journal, the same way the loop's steering
  notes are not. Before the threshold no message is touched.
  """

  @setting "_harness_calls_left"
  @last_few 3

  @doc "Add the setting (default `\"on\"`) to a run's variables, preserving an explicit one."
  @spec record(map() | nil) :: map()
  def record(variables) when is_map(variables), do: Map.put_new(variables, @setting, "on")
  def record(_), do: %{@setting => "on"}

  @doc "Whether the run carries the recorded setting."
  @spec enabled?(map() | nil) :: boolean()
  def enabled?(%{} = run) do
    variables = Map.get(run, :variables) || Map.get(run, "variables") || %{}

    case Map.get(variables, @setting) || Map.get(variables, String.to_atom(@setting)) do
      value when value in [true, "on", "true", "1"] -> true
      _ -> false
    end
  end

  # A caller without a run record (a stand-in, a conversation prepared outside a
  # run) carries no setting.
  def enabled?(_), do: false

  @doc """
  Append the remaining-calls note to the newest `:tool` message when `used`
  is at or past the threshold. `messages` is the prepared conversation.
  """
  @spec annotate([map()] | term(), pos_integer() | nil, non_neg_integer() | nil) ::
          [map()] | term()
  def annotate(messages, max, used) when is_list(messages) and is_integer(max) and max > 0 do
    remaining = max - if(is_integer(used), do: used, else: 0)

    if remaining <= div(max, 5) do
      case last_tool_index(messages) do
        nil -> messages
        index -> List.update_at(messages, index, &append_note(&1, note(remaining, max)))
      end
    else
      messages
    end
  end

  def annotate(messages, _max, _used), do: messages

  @doc "The note text for `remaining` of `max` calls."
  @spec note(integer(), pos_integer()) :: String.t()
  def note(remaining, max) do
    remaining = max(remaining, 0)
    threshold = div(max, 5)
    last_few = min(@last_few, threshold)

    cond do
      remaining <= 0 ->
        "\n\n[harness] No tool calls remain. Finish now with your final answer."

      remaining <= last_few ->
        "\n\n[harness] Only #{remaining} of #{max} tool calls remain. " <>
          "Stop calling tools after any needed fix and finish with your final answer."

      remaining <= threshold ->
        "\n\n[harness] #{remaining} of #{max} tool calls remain."

      true ->
        ""
    end
  end

  defp last_tool_index(messages) do
    messages
    |> Enum.with_index()
    |> Enum.filter(fn {message, _index} -> tool_message?(message) end)
    |> List.last()
    |> case do
      {_message, index} -> index
      nil -> nil
    end
  end

  defp tool_message?(%{role: :tool}), do: true
  defp tool_message?(%{"role" => "tool"}), do: true
  defp tool_message?(_message), do: false

  defp append_note(message, note) do
    case content(message) do
      text when is_binary(text) ->
        put_content(message, text <> note)

      parts when is_list(parts) ->
        put_content(message, parts ++ [ReqLLM.Message.ContentPart.text(note)])

      _ ->
        put_content(message, [ReqLLM.Message.ContentPart.text(note)])
    end
  end

  defp content(message) do
    case Map.get(message, :content) do
      nil -> Map.get(message, "content")
      value -> value
    end
  end

  defp put_content(message, value) do
    if Map.has_key?(message, :content) or not Map.has_key?(message, "content") do
      Map.put(message, :content, value)
    else
      Map.put(message, "content", value)
    end
  end
end
