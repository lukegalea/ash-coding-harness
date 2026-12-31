defmodule Harness.AI.RequestShape do
  @moduledoc """
  How large a provider request was, with none of its content: what the log says when a model
  call gives up. Sizes are of the JSON the provider is sent: each message as encoded, each
  tool as its openai schema (`ReqLLM.Tool.to_schema/1`).
  """
  defstruct [
    :payload_bytes,
    :message_count,
    :largest_message_bytes,
    :largest_message_role,
    :largest_message_index,
    :tool_count,
    :tool_bytes
  ]

  @type t :: %__MODULE__{
          payload_bytes: non_neg_integer(),
          message_count: non_neg_integer(),
          largest_message_bytes: non_neg_integer(),
          largest_message_role: String.t() | nil,
          largest_message_index: non_neg_integer() | nil,
          tool_count: non_neg_integer(),
          tool_bytes: non_neg_integer()
        }

  @spec summary(messages :: term(), keyword()) :: t()
  def summary(messages, opts) do
    messages = List.wrap(messages)
    tools = Keyword.get(opts, :tools, []) |> List.wrap() |> Enum.map(&schema/1)
    sizes = Enum.map(messages, &byte_size(Jason.encode!(&1)))
    {largest, index} = sizes |> Enum.with_index() |> Enum.max_by(&elem(&1, 0), fn -> {0, nil} end)

    %__MODULE__{
      payload_bytes: byte_size(Jason.encode!(%{"messages" => messages, "tools" => tools})),
      message_count: length(sizes),
      largest_message_bytes: largest,
      # `index` is nil for an empty list.
      largest_message_role: messages |> Enum.at(index || 0) |> role(),
      largest_message_index: index,
      tool_count: length(tools),
      tool_bytes: byte_size(Jason.encode!(tools))
    }
  end

  @spec format(t()) :: String.t()
  def format(%__MODULE__{} = s) do
    "request #{s.payload_bytes} bytes, #{s.message_count} messages, largest #{s.largest_message_bytes} bytes " <>
      "(role #{s.largest_message_role}, index #{inspect(s.largest_message_index)}), " <>
      "#{s.tool_count} tools #{s.tool_bytes} bytes"
  end

  # A tool is a `ReqLLM.Tool` (it carries a callback, so it is never encoded as is).
  defp schema(%ReqLLM.Tool{} = tool), do: ReqLLM.Tool.to_schema(tool)

  defp role(nil), do: "none"
  defp role(%{role: role}), do: to_string(role)
end
