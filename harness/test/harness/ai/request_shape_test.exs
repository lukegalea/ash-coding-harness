defmodule Harness.AI.RequestShapeTest do
  @moduledoc """
  The give-up summary carries sizes only, and every number in it is the JSON
  the provider is sent: the messages as encoded, the tools as their openai
  schema. No content of a message or tool schema is asserted here.
  """
  use ExUnit.Case, async: true

  alias Harness.AI.RequestShape

  # Built per call: a callback cannot live in a module attribute.
  defp tool do
    ReqLLM.Tool.new!(
      name: "get_weather",
      description: "Get current weather for a location",
      parameter_schema: [
        location: [type: :string, required: true, doc: "City name"]
      ],
      callback: fn _args -> {:ok, "sunny"} end
    )
  end

  test "summary reports exact sizes of the encoded request" do
    messages = [
      %{role: "user", content: "hello"},
      %{role: "assistant", content: "hello back, quite a bit longer"}
    ]

    tool = tool()
    tool_schema = ReqLLM.Tool.to_schema(tool)
    sizes = Enum.map(messages, &byte_size(Jason.encode!(&1)))
    {largest, index} = sizes |> Enum.with_index() |> Enum.max_by(&elem(&1, 0))
    payload = byte_size(Jason.encode!(%{"messages" => messages, "tools" => [tool_schema]}))

    shape = RequestShape.summary(messages, tools: [tool])

    assert %RequestShape{} = shape
    assert shape.payload_bytes == payload
    assert shape.message_count == 2
    assert shape.largest_message_bytes == largest
    assert shape.largest_message_role == "assistant"
    assert shape.largest_message_index == index
    assert shape.tool_count == 1
    assert shape.tool_bytes == byte_size(Jason.encode!([tool_schema]))

    assert RequestShape.format(shape) ==
             "request #{payload} bytes, 2 messages, largest #{largest} bytes " <>
               "(role assistant, index #{index}), 1 tools #{byte_size(Jason.encode!([tool_schema]))} bytes"
  end

  test "no tools and no messages" do
    shape = RequestShape.summary([], [])

    assert shape == %RequestShape{
             payload_bytes: byte_size(Jason.encode!(%{"messages" => [], "tools" => []})),
             message_count: 0,
             largest_message_bytes: 0,
             largest_message_role: "none",
             largest_message_index: nil,
             tool_count: 0,
             tool_bytes: byte_size(Jason.encode!([]))
           }

    assert RequestShape.format(shape) =~
             "0 messages, largest 0 bytes (role none, index nil), 0 tools"
  end
end
