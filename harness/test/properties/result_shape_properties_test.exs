Code.require_file("../support/properties.exs", __DIR__)

defmodule Harness.Loop.ResultShapeProperties do
  @moduledoc """
  `Harness.Loop.ResultShape` reads a tool message the way a live run's journal writes it (the loop guards read the bare envelope while the journal stores
  `{"value": "<json string>"}`, and every passing test read as failing until `rerun_failing` killed a finished
  run). The cases of `journaled_shape_test.exs` are hand-written; here the text is produced by the writers
  themselves, for generated payloads:

    * the dispatch envelope is what `Harness.ToolCall.Actions` returns (`{"ok": true, "result": ...}` /
      `{"ok": false, "error": ...}`), capped by `Actions.cap_result/2` as the model sees it;
    * the journal's wrapper is the invocation target's `%{"value" => AshAgent.Digest.canonical(result)}` (vendor
      `ash_agent`, `Invocation.Target.summarize/1`) JSON-encoded by the stepper.

  The properties: the envelope comes back whole from every shape the journal can store; `failed?/2` is a function
  of the envelope and the tool, not of how it was wrapped; and no input, however damaged, raises.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Harness.Loop.ResultShape
  alias Harness.ToolCall.Actions

  defp plan(label, gate_runs), do: Harness.Properties.plan("ResultShape: " <> label, gate_runs)

  defp probe(label, generator, fun, opts),
    do: Harness.Properties.probe(label, generator, fun, opts)

  # --- generators ---------------------------------------------------------------------------------------

  defp json_text, do: StreamData.string(:printable, max_length: 20)

  defp json_leaf do
    StreamData.one_of([
      StreamData.constant(nil),
      StreamData.boolean(),
      StreamData.integer(-1_000..1_000),
      json_text(),
      StreamData.member_of([
        "\"",
        "\\",
        "{\"ok\":false}",
        "{\"value\":\"x\"}",
        "line\nbreak",
        "└─ 😀"
      ])
    ])
  end

  defp json do
    StreamData.tree(json_leaf(), fn child ->
      StreamData.one_of([
        StreamData.list_of(child, max_length: 4),
        StreamData.map_of(json_text(), child, max_length: 4)
      ])
    end)
  end

  # What a test tool's result carries: counts that make it pass or fail.
  defp test_result do
    gen all(
          exit_status <-
            StreamData.one_of([
              StreamData.constant(:none),
              StreamData.integer(-1..3),
              StreamData.member_of(["0", nil])
            ]),
          failed <-
            StreamData.one_of([
              StreamData.constant(:none),
              StreamData.integer(-1..4),
              StreamData.member_of(["3", nil])
            ]),
          extra <- StreamData.map_of(json_text(), json_leaf(), max_length: 3)
        ) do
      extra
      |> then(&if exit_status == :none, do: &1, else: Map.put(&1, "exit_status", exit_status))
      |> then(&if failed == :none, do: &1, else: Map.put(&1, "failed", failed))
    end
  end

  defp envelope do
    StreamData.one_of([
      StreamData.map(test_result(), &%{"ok" => true, "result" => &1}),
      StreamData.map(json(), &%{"ok" => true, "result" => &1}),
      StreamData.map(json(), &%{"ok" => false, "error" => &1})
    ])
  end

  defp tool,
    do:
      StreamData.member_of([
        "test",
        "run_tests",
        "mcp__srv__test",
        "mcp__srv__run_tests",
        "read",
        "apply_edit",
        "shell",
        "tests",
        "testing"
      ])

  # The text of a tool message in every form the journal and the model's view can hold.
  defp shapes(envelope) do
    result = Jason.encode!(envelope)

    %{
      # `Harness.ToolCall.Actions`' return value, as the model's view
      bare: result,
      # the invocation's stored result: `%{"value" => <the action's return value>}`
      journaled:
        Jason.encode!(%{"value" => AshAgent.Digest.canonical(Actions.cap_result(result))}),
      # the same with the value kept as data rather than as the string
      structured: Jason.encode!(%{"value" => envelope})
    }
  end

  # The oracle, written from the moduledoc: a failed envelope fails for any tool; a test tool also fails on a
  # non-zero integer exit status or a failure count above zero in its result.
  defp failed?(_name, %{"ok" => false}), do: true

  defp failed?(name, %{"result" => %{} = result}),
    do: tool_name?(name) and (nonzero?(result["exit_status"]) or positive?(result["failed"]))

  defp failed?(_name, _envelope), do: false

  defp tool_name?(name),
    do: name |> String.split("__") |> List.last() |> Kernel.in(["test", "run_tests"])

  defp nonzero?(n), do: is_integer(n) and n != 0
  defp positive?(n), do: is_integer(n) and n > 0

  # --- the properties --------------------------------------------------------------------------------------

  property "the envelope comes back whole from every shape the journal stores" do
    probe(
      "ResultShape: body",
      envelope(),
      fn envelope ->
        case Enum.find(shapes(envelope), fn {_shape, text} ->
               ResultShape.body(text) != envelope
             end) do
          nil ->
            :ok

          {_shape, text} ->
            {:error, %{input: envelope, observed: ResultShape.body(text), expected: envelope}}
        end
      end,
      gate_runs: 300
    )
  end

  property "failed?/2 depends on the envelope and the tool, never on the wrapper" do
    probe(
      "ResultShape: failed?",
      StreamData.tuple({envelope(), tool()}),
      fn {envelope, name} ->
        expected = failed?(name, envelope)

        case Enum.find(shapes(envelope), fn {_shape, text} ->
               ResultShape.failed?(name, text) != expected
             end) do
          nil ->
            :ok

          {_shape, text} ->
            {:error,
             %{
               input: {envelope, name},
               observed: ResultShape.failed?(name, text),
               expected: expected
             }}
        end
      end,
      gate_runs: 500
    )
  end

  property "an envelope capped by the model's view is read without raising, and a read one is whole" do
    probe(
      "ResultShape: capped",
      StreamData.tuple({StreamData.integer(31_000..40_000), StreamData.boolean(), tool()}),
      fn {size, ok?, name} ->
        payload = String.duplicate("x", size)

        envelope =
          if ok?,
            do: %{"ok" => true, "result" => %{"out" => payload, "failed" => 2}},
            else: %{"ok" => false, "error" => payload}

        texts = [
          Actions.cap_result(Jason.encode!(envelope)),
          Jason.encode!(%{"value" => Actions.cap_result(Jason.encode!(envelope))})
        ]

        bad =
          Enum.find(texts, fn text ->
            body = ResultShape.body(text)

            not (is_nil(body) or body == envelope) or
              not is_boolean(ResultShape.failed?(name, text))
          end)

        if bad,
          do:
            {:error,
             %{
               input: {size, ok?, name},
               observed: ResultShape.body(bad),
               expected: if(ok?, do: envelope, else: nil)
             }},
          else: :ok
      end,
      gate_runs: 60
    )
  end

  property "no text, however damaged, raises: a map or nil, never failed for what cannot be read" do
    damaged =
      StreamData.one_of([
        StreamData.binary(max_length: 60),
        StreamData.string(:printable, max_length: 60),
        StreamData.map(json(), &Jason.encode!/1),
        StreamData.map(json(), &Jason.encode!(%{"value" => &1})),
        StreamData.map(json(), &Jason.encode!(%{"value" => Jason.encode!(&1)})),
        StreamData.map(envelope(), fn e ->
          binary_part(Jason.encode!(e), 0, div(byte_size(Jason.encode!(e)), 2))
        end)
      ])

    probe(
      "ResultShape: totality",
      StreamData.tuple({damaged, tool()}),
      fn {text, name} ->
        body = ResultShape.body(text)

        # text that holds no envelope is not failed
        holds? =
          (is_nil(body) or is_map(body)) and
            is_boolean(ResultShape.failed?(name, text)) and
            (not is_nil(body) or not ResultShape.failed?(name, text))

        if holds?,
          do: :ok,
          else:
            {:error, %{input: {text, name}, observed: body, expected: "map or nil, not failed"}}
      end,
      gate_runs: 500
    )

    for other <- [nil, 1, :x, [], %{}, {:a}] do
      assert ResultShape.body(other) == nil
      refute ResultShape.failed?("test", other)
    end
  end
end
