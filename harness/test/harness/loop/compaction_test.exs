defmodule Harness.Loop.CompactionTest do
  use ExUnit.Case, async: true

  alias Harness.Loop.Compaction

  @window 1_000

  # -- message helpers --------------------------------------------------------

  defp system(text), do: %{role: :system, content: text}
  defp user(text), do: %{role: :user, content: text}
  defp assistant(text), do: %{role: :assistant, content: text}

  defp calls(pairs) do
    %{
      role: :assistant,
      content: "",
      tool_calls:
        Enum.map(pairs, fn {id, name} ->
          %{id: id, name: name, arguments: %{}}
        end)
    }
  end

  defp tool(id, text), do: %{role: :tool, tool_call_id: id, name: "read_file", content: text}

  defp text_of(message) do
    case Map.get(message, :content) do
      [part | _] -> Map.get(part, :text, "")
      text when is_binary(text) -> text
    end
  end

  defp ok_result(pad),
    do: Jason.encode!(%{value: Jason.encode!(%{ok: true, result: String.duplicate("x", pad)})})

  defp failed_result,
    do: Jason.encode!(%{value: Jason.encode!(%{ok: false, error: "boom"})})

  # opts for a small window so fixtures stay readable: threshold 750 tokens,
  # min span 40 tokens, and a tight keep budget.
  defp opts(overrides \\ []) do
    Keyword.merge(
      [
        window: @window,
        summarise_at: 0.75,
        keep_turns: 4,
        keep_chars: 200_000,
        min_span: 40
      ],
      overrides
    )
  end

  # A conversation long enough to fire under @window, with every call answered
  # and no failures: `turns` user/assistant pairs, each opening and closing one
  # tool call.
  defp settled_conversation(turns, pad \\ 900) do
    [system("You are a coding harness.")]
    |> Enum.concat(
      Enum.flat_map(1..turns, fn n ->
        [
          user("turn #{n}"),
          calls([{"c#{n}", "read_file"}]),
          tool("c#{n}", ok_result(pad)),
          assistant("did #{n}")
        ]
      end)
    )
  end

  # -- the decision -----------------------------------------------------------

  test "plan/2 reads the OpenAI call shape the vendors record" do
    # The journal's tool calls arrive with a nested `function` map whose
    # `arguments` is a JSON string (OpenAI shape), not the flat
    # id/name/arguments form the fixtures build. The digest and the
    # summariser's input must accept both.
    messages =
      settled_conversation(6)
      |> Enum.map(fn
        %{role: :assistant, tool_calls: [%{id: id, name: name, arguments: args}]} = message ->
          %{
            message
            | tool_calls: [
                %{
                  id: id,
                  type: "function",
                  function: %{name: name, arguments: Jason.encode!(args)}
                }
              ]
          }

        other ->
          other
      end)

    assert {:ok, plan} = Compaction.plan(messages, opts())
    assert plan.span_digest =~ ~r/^[0-9a-f]{64}$/
    assert Compaction.serialise_input(plan) =~ "read_file"
  end

  test "a conversation under the threshold does not fire" do
    messages = settled_conversation(1)

    assert Compaction.plan(messages, opts()) == :none
  end

  test "a conversation past the threshold fires, boundary after the last settled turns" do
    messages = settled_conversation(6)

    # keep_turns 4 keeps the last four user turns verbatim; the leading system
    # message never enters the span
    {:ok, plan} = Compaction.plan(messages, opts())
    assert plan.boundary == 9
    assert plan.span == Enum.slice(messages, 1, 8)
    assert plan.previous == nil
    assert is_float(plan.span_tokens) and plan.span_tokens >= 40
    assert <<_::binary-size(64)>> = plan.span_digest

    # keeping one turn puts the boundary just before it
    {:ok, tight} = Compaction.plan(messages, opts(keep_turns: 1))
    assert tight.boundary == length(messages) - 4
  end

  test "keep_turns bounds the kept tail" do
    messages = settled_conversation(8)

    {:ok, plan} = Compaction.plan(messages, opts(keep_turns: 2))

    # two turns of 4 messages stay verbatim
    assert plan.boundary == length(messages) - 8
  end

  test "keep_chars bounds the kept tail" do
    messages = settled_conversation(8, 4_000)

    {:ok, plan} = Compaction.plan(messages, opts(keep_turns: 99, keep_chars: 9_000))

    # each settled turn is ~4_040 characters, so only two fit the 9_000 budget
    assert plan.boundary == length(messages) - 8
  end

  test "an open tool call at the tail holds the boundary before it" do
    messages =
      settled_conversation(6) ++
        [user("turn 7"), calls([{"c-open", "read_file"}])]

    # keeping only the last turn, the open one: the boundary cannot sit
    # between the call and its result
    {:ok, plan} = Compaction.plan(messages, opts(keep_turns: 1))

    assert plan.boundary == length(messages) - 2
    refute Enum.any?(plan.span, &(Map.get(&1, :tool_call_id) == "c-open"))
  end

  test "an open tool call older than the tail moves the boundary before its turn" do
    messages =
      [system("You are a coding harness.")] ++
        Enum.flat_map(1..2, fn n ->
          [
            user("early #{n}"),
            calls([{"old-#{n}", "read_file"}]),
            tool("old-#{n}", ok_result(900)),
            assistant("did #{n}")
          ]
        end) ++
        [user("early open"), calls([{"still-open", "read_file"}])] ++
        Enum.flat_map(1..4, fn n ->
          [
            user("late #{n}"),
            calls([{"late-#{n}", "read_file"}]),
            tool("late-#{n}", ok_result(900)),
            assistant("did #{n}")
          ]
        end)

    {:ok, plan} = Compaction.plan(messages, opts())

    # the still-open turn starts at its user message (index 9); the span
    # covers nothing from there on
    assert plan.boundary == 9
    assert Enum.at(messages, plan.boundary) == user("early open")
  end

  test "an unacknowledged failure refuses to be covered; an answered one does not" do
    failing =
      fn answered? ->
        [system("You are a coding harness.")] ++
          Enum.flat_map(1..5, fn n ->
            [
              user("turn #{n}"),
              calls([{"c#{n}", "read_file"}]),
              tool("c#{n}", ok_result(900)),
              assistant("did #{n}")
            ]
          end) ++
          [user("turn 6"), calls([{"c6", "run_tests"}]), tool("c6", failed_result())] ++
          if answered?, do: [assistant("it failed; retrying")], else: []
      end

    # keeping only the last turn: without an assistant answer after the
    # failure, the boundary moves before turn 6's start and the failure stays
    # verbatim
    refute_answered = failing.(false)
    {:ok, plan} = Compaction.plan(refute_answered, opts(keep_turns: 1))
    assert plan.boundary == length(refute_answered) - 3
    refute Enum.member?(plan.span, Enum.at(refute_answered, length(refute_answered) - 2))

    # the same failure with a later assistant turn is acknowledged: it is the
    # kept turn either way, so the boundary is the same
    answered = failing.(true)
    {:ok, plan_answered} = Compaction.plan(answered, opts(keep_turns: 1))
    assert plan_answered.boundary == length(answered) - 4

    # an older acknowledged failure, behind the keep window, is covered
    older =
      failing.(true) ++
        [
          user("turn 7"),
          calls([{"c7", "read_file"}]),
          tool("c7", ok_result(900)),
          assistant("did 7")
        ]

    {:ok, plan_older} = Compaction.plan(older, opts(keep_turns: 1))
    assert plan_older.boundary == length(older) - 4
    assert Enum.member?(plan_older.span, Enum.at(older, length(answered) - 2))
  end

  test "a span below min_span does not fire" do
    messages = settled_conversation(6)

    # everything above the threshold is inside the keep window, so the span
    # would be empty: refuse rather than summarise nothing
    assert Compaction.plan(messages, opts(min_span: 1_000_000)) == :none
  end

  test "the same conversation answers the same, and any span change moves the digest" do
    messages = settled_conversation(6)

    {:ok, plan} = Compaction.plan(messages, opts())
    {:ok, again} = Compaction.plan(messages, opts())
    assert plan == again

    {:ok, changed} =
      Compaction.plan(List.replace_at(messages, 2, tool("c1", ok_result(901))), opts())

    assert changed.span_digest != plan.span_digest
  end

  # -- the watermark ----------------------------------------------------------

  test "with a summary recorded, the plan fires only after regrowth past its watermark" do
    messages = settled_conversation(6)
    {:ok, plan} = Compaction.plan(messages, opts())

    recorded = Compaction.append_summary(messages, plan, "the first six turns read files")
    watermark = plan.watermark

    # the projection now fits easily: no summary yet, no growth
    assert Compaction.plan(recorded, opts()) == :none

    # growth under the regrowth budget (15% of 1_000 = 150 tokens ≈ 525 chars)
    grown = (recorded ++ settled_conversation(1, 100)) |> Enum.drop(1)
    assert Compaction.plan(grown, opts()) == :none

    # growth past the budget fires, and the new span starts after the summary
    regrown =
      recorded ++
        [
          user("wave 2"),
          calls([{"w2", "read_file"}]),
          tool("w2", ok_result(3_000)),
          assistant("did wave 2")
        ]

    {:ok, plan2} = Compaction.plan(regrown, opts())
    assert plan2.watermark > watermark
    assert plan2.previous != nil
    assert plan2.boundary == 14
    assert plan2.boundary > 9
    refute Enum.member?(plan2.span, hd(recorded))
  end

  # -- the record and the projection ------------------------------------------

  test "append then project: system, summary, tail — and the covered block is gone" do
    messages = settled_conversation(6)
    {:ok, plan} = Compaction.plan(messages, opts())

    recorded = Compaction.append_summary(messages, plan, "six turns of reads, all fine")
    projected = Compaction.project(recorded)

    assert [system_message, summary | tail] = projected
    assert system_message == system("You are a coding harness.")
    assert text_of(summary) |> String.starts_with?("[context summary]")
    assert tail == Enum.slice(messages, plan.boundary, length(messages) - plan.boundary)
    # append-only: the record keeps the covered messages
    assert length(recorded) == length(messages) + 1
  end

  test "projecting a record whose covered block drifted raises loudly" do
    messages = settled_conversation(6)
    {:ok, plan} = Compaction.plan(messages, opts())
    recorded = Compaction.append_summary(messages, plan, "summary")

    drifted = List.replace_at(recorded, 1, tool("c1", ok_result(123_456)))

    assert_raise ArgumentError, ~r/drifted from its own summary/, fn ->
      Compaction.project(drifted)
    end
  end

  test "projecting a conversation without a summary is the identity" do
    messages = settled_conversation(2)
    assert Compaction.project(messages) == messages
  end

  # -- the summariser's input, prompt and answer -------------------------------

  test "serialise_input renders turns and truncates long tool results" do
    messages = settled_conversation(3, 5_000)
    {:ok, plan} = Compaction.plan(messages, opts(min_span: 1, keep_turns: 1))

    input = Compaction.serialise_input(plan, tool_result_max_chars: 120)

    assert input =~ "[User]: turn 1"
    assert input =~ "[Assistant tool calls]: read_file(%{})#c1"
    assert input =~ "[Tool result]: "
    assert input =~ "characters left out"
    refute input =~ String.duplicate("x", 500)
  end

  test "serialise_input carries the previous summary as ordinary content" do
    messages = settled_conversation(6)
    {:ok, plan} = Compaction.plan(messages, opts())
    recorded = Compaction.append_summary(messages, plan, "earlier work summarised")

    # grow past the regrowth budget, or the plan correctly refuses a second
    # summarisation
    regrown =
      recorded ++
        [
          user("wave 2"),
          calls([{"w2", "read_file"}]),
          tool("w2", ok_result(3_000)),
          assistant("did wave 2")
        ]

    {:ok, plan2} = Compaction.plan(regrown, opts())
    input = Compaction.serialise_input(plan2)

    assert input =~ "Previous summary:\n[context summary]"
    assert input =~ "earlier work summarised"
  end

  test "the prompt demands the sectioned shape and exact identifiers" do
    prompt = Compaction.prompt("the conversation")

    assert prompt =~ "Goal:"
    assert prompt =~ "Progress:"
    assert prompt =~ "Preserve exact file paths, function names, and error messages"
    assert prompt =~ "Do not call any tool."
  end

  test "validate_summary accepts a complete non-empty answer and refuses the rest" do
    assert Compaction.validate_summary(%{finish_reason: :stop, text: "  a summary  "}) ==
             {:ok, "a summary"}

    assert Compaction.validate_summary(%{finish_reason: :stop, text: "   "}) ==
             {:error, :empty_summary}

    assert Compaction.validate_summary(%{finish_reason: :length, text: "half a"}) ==
             {:error, :truncated_summary}

    assert Compaction.validate_summary(%{finish_reason: :error, text: ""}) ==
             {:error, :errored_summary}
  end

  # -- the flag -----------------------------------------------------------------

  test "the flag is off until a person turns it on" do
    refute Compaction.enabled?()
    assert Compaction.context_window() > 0
  end

  # -- the log-only observation -------------------------------------------------

  test "observe returns the plan and emits the compaction event" do
    messages = settled_conversation(6)
    ref = make_ref()

    :ok =
      :telemetry.attach(
        "compaction-observe-test",
        [:harness, :loop, :compaction],
        &__MODULE__.on_event/4,
        {:tag, self(), ref}
      )

    on_exit(fn -> :telemetry.detach("compaction-observe-test") end)

    {:ok, plan} = Compaction.observe(messages, summarise_at: 0.0, min_span: 1)
    assert plan.boundary > 0

    assert_receive {:compaction, ^ref, %{span_tokens: tokens}, meta}, 1_000
    assert tokens == plan.span_tokens
    assert meta.boundary == plan.boundary
    assert meta.span_messages == length(plan.span)
    assert meta.merge? == false
  end

  test "observe answers :none under the threshold and emits nothing" do
    ref = make_ref()

    :ok =
      :telemetry.attach(
        "compaction-observe-none",
        [:harness, :loop, :compaction],
        &__MODULE__.on_event/4,
        {:tag, self(), ref}
      )

    on_exit(fn -> :telemetry.detach("compaction-observe-none") end)

    assert Compaction.observe(settled_conversation(1), summarise_at: 0.0, min_span: 1_000_000) ==
             :none

    refute_receive {:compaction, ^ref, _m, _meta}, 200
  end

  def on_event(_event, measurements, metadata, {:tag, pid, ref}),
    do: send(pid, {:compaction, ref, measurements, metadata})
end
