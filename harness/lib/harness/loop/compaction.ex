defmodule Harness.Loop.Compaction do
  @moduledoc """
  Context compaction by an appended summary: the decision is a pure function,
  the summary is written once through the governed path, and what the model
  sees is a pure projection of the record. Design: `docs/design/compaction-summary.md`
  (mechanism mined from Hiness's session compaction; Hiness is never a
  dependency).

  Fold (`AshAgent.Loop.Fold`) stays the safety net that holds the window even
  when summarisation is skipped or rejected. Compaction sits above it and
  replaces the old span with one summary message, so fold's cut rarely fires
  again.

  Three concerns, separated:

    * `plan/2` — whether to compact, and where the boundary cuts. Reads
      nothing but its arguments: no database, no clock, no process state, so
      a replayed conversation answers identically. Open tool calls, and any
      `ok: false` result the model has not answered yet, are untouchable:
      the boundary moves before them.
    * `append_summary/3` — the accepted summary joins the run's recorded
      conversation as one message, placed before the kept tail. Append-only:
      the covered messages stay in the record, and their full text remains
      recoverable from the journal.
    * `project/1` — what the model sees on every later call:
      `[system messages] ++ [summary message] ++ [the kept tail]`, with the
      covered block verified against the summary's digest before it is
      dropped. A mismatch is a loud failure, not a silent re-summarise.

  The summary text itself is model output — slice two writes it through
  `Harness.AI.GuardedReqLLM` under the `:compaction` caller label, validating
  the answer with `validate_summary/1` before anything is appended. Everything
  here is pure and flag-gated: `enabled?/0` is false until a person turns the
  flag on, and nothing in the tree calls `plan/2` yet.

  ## Options (all through `opts`, none through application env)

    * `:window` — the model's context window in tokens (required; the same
      number `Harness.AgentRuntime.prepare_messages/2` names);
    * `:summarise_at` — fire above this fraction of the window, default
      `0.75` (deliberately above fold's `0.6`, so fold has already trimmed);
    * `:regrowth` — with a summary already recorded, fire again only after
      the estimate grows this fraction of the window over the watermark
      recorded on that summary, default `0.15`;
    * `:keep_turns` — complete turns kept verbatim, default `4`;
    * `:keep_chars` — character budget of the kept tail, default `20_000`;
    * `:min_span` — a span worth fewer than this many tokens is not worth a
      call, default `8_000`.
  """

  @marker "[context summary]"
  @default_context_window 128_000

  alias Harness.Loop.ResultShape

  @type plan :: %{
          required(:boundary) => non_neg_integer(),
          required(:span) => [map()],
          required(:span_digest) => String.t(),
          required(:span_tokens) => float(),
          required(:watermark) => float(),
          required(:previous) => map() | nil
        }

  @doc "Whether the compaction flag is on. False until a person turns it on."
  @spec enabled?() :: boolean()
  def enabled? do
    :harness
    |> Application.get_env(:loop, [])
    |> Keyword.get(:compaction, [])
    |> Keyword.get(:enabled, false)
  end

  @doc "The configured context window (`Harness.AgentRuntime`'s number)."
  @spec context_window() :: pos_integer()
  def context_window do
    Application.get_env(:harness, :loop, [])[:context_window] || @default_context_window
  end

  @doc """
  Log-only observation (rollout stage two): the plan this conversation would
  take, emitted as `[:harness, :loop, :compaction]` telemetry — the
  would-boundary, the span's size and token estimate, the watermark state —
  and returned to the caller. No model call, no conversation change: fold
  stays the only mechanism touching the window until a person turns the
  writer on. `opts` are `plan/2`'s options minus `:window`, which comes from
  the configuration.
  """
  @spec observe([map()], keyword()) :: {:ok, plan()} | :none
  def observe(messages, opts \\ []) do
    case plan(messages, [window: context_window()] ++ opts) do
      {:ok, plan} ->
        :telemetry.execute([:harness, :loop, :compaction], %{span_tokens: plan.span_tokens}, %{
          boundary: plan.boundary,
          span_messages: length(plan.span),
          watermark: trunc(plan.watermark),
          merge?: plan.previous != nil
        })

        {:ok, plan}

      :none ->
        :none
    end
  end

  @doc """
  Whether to compact, and where the boundary cuts: `{:ok, plan}` or `:none`.
  Pure — the same conversation and options always answer the same.
  """
  @spec plan([map()], keyword()) :: {:ok, plan()} | :none
  def plan(messages, opts) do
    window = Keyword.fetch!(opts, :window)
    summarise_at = Keyword.get(opts, :summarise_at, 0.75)
    regrowth = Keyword.get(opts, :regrowth, 0.15)
    keep_turns = Keyword.get(opts, :keep_turns, 4)
    keep_chars = Keyword.get(opts, :keep_chars, 20_000)
    min_span = Keyword.get(opts, :min_span, 8_000)

    estimate = AshAgent.Loop.Fold.tokens(messages)
    span_start = span_start(messages) |> skip_systems(messages)
    previous = previous_summary(messages)

    boundary =
      messages
      |> kept_tail_boundary(keep_turns, keep_chars, span_start)
      |> verbatim_boundary(messages, span_start)

    span =
      if is_integer(boundary) and boundary > span_start,
        do: Enum.slice(messages, span_start, boundary - span_start)

    span_tokens = span && AshAgent.Loop.Fold.tokens(span)

    if fires?(messages, estimate, window, summarise_at, regrowth) and is_list(span) and
         span_tokens >= min_span do
      {:ok,
       %{
         boundary: boundary,
         span: span,
         span_digest: AshAgent.Digest.sha256_hex(span_json(span)),
         span_tokens: span_tokens,
         watermark: estimate,
         previous: previous
       }}
    else
      :none
    end
  end

  # Fires above `summarise_at` of the window without a summary; with one, only
  # after the estimate grows past `regrowth` of the window over the watermark
  # recorded on that summary. The watermark lives on the conversation, so a
  # replayed run answers identically.
  defp fires?(messages, estimate, window, summarise_at, regrowth) do
    case previous_summary(messages) do
      nil ->
        estimate >= window * summarise_at

      summary ->
        watermark = recorded(summary, "watermark_tokens") * 1.0
        estimate >= watermark + window * regrowth
    end
  end

  # -- the boundary ----------------------------------------------------------

  # The kept tail begins at the most recent `keep_turns` complete turns plus
  # their tool messages, whichever of turn count or `keep_chars` binds first.
  # The last turn is always kept. `:none` when the conversation has no turn.
  defp kept_tail_boundary(messages, keep_turns, keep_chars, span_start) do
    case messages |> turn_starts(span_start, length(messages)) |> Enum.reverse() do
      [] ->
        :none

      [last | rest] ->
        {boundary, _kept, _chars} =
          Enum.reduce(rest, {last, 1, turn_chars(messages, last, length(messages))}, fn start,
                                                                                        {b, kept,
                                                                                         chars} ->
            turn = turn_chars(messages, start, b)

            cond do
              kept >= keep_turns -> {b, kept, chars}
              chars + turn > keep_chars -> {b, kept, chars}
              true -> {start, kept + 1, chars + turn}
            end
          end)

        boundary
    end
  end

  # Open tool calls and unanswered errors are untouchable: the boundary moves
  # before the last turn in the would-be span that still carries either, so
  # the span never covers them. A tool call whose result has not arrived is
  # never summarised; neither is an error the model has not read. A system
  # message inside the span moves the boundary before it: systems stay
  # verbatim, always.
  defp verbatim_boundary(boundary, messages, span_start)

  defp verbatim_boundary(:none, _messages, _span_start), do: :none

  defp verbatim_boundary(boundary, messages, span_start) do
    boundary
    |> min(last_unsettled_turn_start(messages, span_start, boundary) || boundary)
    |> min(last_unanswered_error_turn_start(messages, span_start, boundary) || boundary)
    |> min(last_system_in_span(messages, span_start, boundary) || boundary)
  end

  defp last_system_in_span(messages, span_start, boundary) do
    messages
    |> Enum.slice(span_start, boundary - span_start)
    |> Enum.with_index(span_start)
    |> Enum.filter(&(elem(&1, 0) |> Map.get(:role) == :system))
    |> Enum.map(&elem(&1, 1))
    |> case do
      [] -> nil
      indexes -> Enum.min(indexes)
    end
  end

  defp last_unsettled_turn_start(messages, span_start, boundary) do
    messages
    |> Enum.slice(span_start, boundary - span_start)
    |> Enum.with_index(span_start)
    |> Enum.reverse()
    |> Enum.find_value(fn {message, index} ->
      calls = List.wrap(Map.get(message, :tool_calls))

      if calls != [] and not settled?(calls, messages, index) do
        turn_start(messages, index)
      end
    end)
  end

  # A turn is settled when every call in its assistant message has a matching
  # tool message after it — the pairing the loop guards already do by id.
  defp settled?(calls, messages, start) do
    ids = MapSet.new(calls, &call_id/1)

    answered =
      messages
      |> Enum.drop(start + 1)
      |> Enum.filter(&(Map.get(&1, :role) == :tool))
      |> MapSet.new(&Map.get(&1, :tool_call_id))

    MapSet.subset?(ids, answered)
  end

  defp call_id(call), do: to_string(Map.get(call, :id) || Map.get(call, :tool_call_id) || "")

  defp last_unanswered_error_turn_start(messages, span_start, boundary) do
    messages
    |> Enum.slice(span_start, boundary - span_start)
    |> Enum.with_index(span_start)
    |> Enum.reverse()
    |> Enum.find_value(fn {message, index} ->
      error? =
        Map.get(message, :role) == :tool and
          ResultShape.failed?(Map.get(message, :name, ""), message_text(message)) and
          not acknowledged?(messages, index)

      error? && turn_start(messages, index)
    end)
  end

  # The model has answered a result when an assistant message follows it: the
  # next turn was produced after the model saw the text.
  defp acknowledged?(messages, index) do
    messages
    |> Enum.drop(index + 1)
    |> Enum.any?(&(Map.get(&1, :role) == :assistant))
  end

  # An index starts a turn when its message is a user message, or an
  # assistant message that neither follows a user message (that would be the
  # same turn's tool phase) nor a tool result (that would be the same turn's
  # answer). A turn therefore runs from its start through its tool calls and
  # results to the next start. Turn starts inside [from, to).
  defp turn_starts(messages, from, to) do
    messages
    |> Enum.slice(from, to - from)
    |> Enum.with_index(from)
    |> Enum.filter(fn {message, index} ->
      role = Map.get(message, :role)
      previous = index > 0 && Map.get(Enum.at(messages, index - 1), :role)

      cond do
        role == :user -> true
        role == :assistant -> previous not in [:user, :tool]
        true -> false
      end
    end)
    |> Enum.map(&elem(&1, 1))
  end

  # The turn a message belongs to: the nearest turn start at or before its
  # index (the same predicate `turn_starts/3` filters by).
  defp turn_start(messages, index) do
    messages
    |> Enum.take(index + 1)
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn {message, i} ->
      role = Map.get(message, :role)
      previous = i > 0 && Map.get(Enum.at(messages, i - 1), :role)

      starts? =
        cond do
          role == :user -> true
          role == :assistant -> previous not in [:user, :tool]
          true -> false
        end

      starts? && i
    end) || index
  end

  # The span never begins on a system message: they stay verbatim, always.
  defp skip_systems(span_start, messages) do
    case Enum.at(messages, span_start) do
      %{role: :system} -> skip_systems(span_start + 1, messages)
      _other -> span_start
    end
  end

  defp turn_chars(messages, from, to),
    do: messages |> Enum.slice(from, to - from) |> Enum.map(&message_text/1) |> total_chars()

  defp total_chars(texts), do: texts |> Enum.map(&String.length/1) |> Enum.sum()

  # -- the record ------------------------------------------------------------

  @doc "The record message carrying `text`, bound to `plan`'s span."
  @spec summary_message(String.t(), plan()) :: ReqLLM.Message.t()
  def summary_message(text, plan) do
    body =
      Enum.join(
        [
          @marker,
          "covered: #{length(plan.span)}",
          "watermark_tokens: #{trunc(plan.watermark)}",
          "span_digest: #{plan.span_digest}",
          "",
          String.trim_trailing(text)
        ],
        "\n"
      )

    # A ReqLLM message, not a bare map: the stepper accepts only `%ReqLLM.Message{}` from
    # `prepare_messages/2` and fails the run permanently on anything else.
    ReqLLM.Context.user(body)
  end

  @doc """
  The recorded conversation with the summary appended before the kept tail.
  Append-only: the covered messages stay in the record.
  """
  @spec append_summary([map()], plan(), String.t()) :: [map()]
  def append_summary(messages, plan, text) do
    Enum.slice(messages, 0, plan.boundary) ++
      [summary_message(text, plan)] ++
      Enum.slice(messages, plan.boundary, length(messages) - plan.boundary)
  end

  @doc """
  What the model sees: the system messages before the last summary, the
  summary, then everything after it. The covered block is verified against
  the summary's digest before it is dropped — a mismatch raises, because the
  record has drifted from its own summary and a person looks at that.
  """
  @spec project([map()]) :: [map()]
  def project(messages) do
    case last_summary(messages) do
      nil ->
        messages

      {index, summary} ->
        covered_count = recorded(summary, "covered")
        digest = recorded(summary, "span_digest")
        tail_start = index - covered_count

        if tail_start < 0 do
          raise ArgumentError,
                "the summary's covered block reaches before the conversation's start"
        end

        covered = Enum.slice(messages, tail_start, covered_count)

        if AshAgent.Digest.sha256_hex(span_json(covered)) != digest do
          raise ArgumentError,
                "the record drifted from its own summary: the covered block's digest does not match"
        end

        system =
          messages
          |> Enum.slice(0, tail_start)
          |> Enum.filter(&(Map.get(&1, :role) == :system))

        system ++ [summary] ++ Enum.slice(messages, index + 1, length(messages) - index - 1)
    end
  end

  # -- the summariser's input, prompt and answer ------------------------------

  @doc """
  The summarisation call's input text: the previous summary (when one exists)
  as ordinary content, then the span rendered turn by turn. Tool results are
  truncated at `:tool_result_max_chars` (default `2_000`); thinking blocks
  and images are omitted.
  """
  @spec serialise_input(plan(), keyword()) :: String.t()
  def serialise_input(plan, opts \\ []) do
    max = Keyword.get(opts, :tool_result_max_chars, 2_000)

    previous =
      case previous_summary_text(plan.previous) do
        nil -> ""
        text -> "Previous summary:\n#{String.trim(text)}\n\n"
      end

    previous <> Enum.map_join(plan.span, "\n", &render(&1, max))
  end

  @doc "The summarisation prompt over `input`. Byte-stable: it is part of the record's identity."
  @spec prompt(String.t()) :: String.t()
  def prompt(input) do
    """
    Summarise the conversation below so work can continue with only this summary and the recent turns.

    Sections, in this order:
    - Goal: what the work is trying to achieve.
    - Progress: what is Done, what is In Progress, what is Blocked.
    - Key Decisions: choices made and why.
    - Next Steps: what to do next, concretely.
    - Critical Context: facts needed to continue.

    Preserve exact file paths, function names, and error messages. Do not
    present unverified conclusions as facts. Do not call any tool.

    Conversation:
    #{input}
    """
  end

  @doc """
  Whether a summarisation response is usable. `response` is `%{finish_reason:
  reason, text: text}` — the shape the writer maps the guarded transport's
  answer into. A summary truncated at the cap, one that errored, or an empty
  one is refused; a refused summary is a no-op for that step: the conversation
  is unchanged, fold still holds the window, and the plan re-fires only after
  the watermark's growth condition is met again.
  """
  @spec validate_summary(%{:finish_reason => term(), :text => term(), optional(atom()) => term()}) ::
          {:ok, String.t()} | {:error, :empty_summary | :truncated_summary | :errored_summary}
  def validate_summary(%{finish_reason: finish, text: text}) do
    cond do
      finish in [:stop, "stop"] -> valid_text?(text)
      finish in [:length, "length"] -> {:error, :truncated_summary}
      true -> {:error, :errored_summary}
    end
  end

  defp valid_text?(text) when is_binary(text) do
    if String.trim(text) == "", do: {:error, :empty_summary}, else: {:ok, String.trim(text)}
  end

  defp valid_text?(_other), do: {:error, :empty_summary}

  # -- reading the record back -----------------------------------------------

  defp span_start(messages) do
    case last_summary(messages) do
      nil -> 0
      {index, _summary} -> index + 1
    end
  end

  defp previous_summary(messages) do
    case last_summary(messages) do
      nil -> nil
      {_index, summary} -> summary
    end
  end

  defp last_summary(messages) do
    messages
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find(fn {message, _index} -> summary_message?(message) end)
    |> case do
      nil -> nil
      {message, index} -> {index, message}
    end
  end

  defp summary_message?(message), do: message |> message_text() |> String.starts_with?(@marker)

  defp previous_summary_text(nil), do: nil
  defp previous_summary_text(summary), do: message_text(summary)

  defp recorded(summary, field) do
    lines = summary |> message_text() |> String.split("\n")

    case Enum.find_value(lines, fn line ->
           case line do
             ^field <> ": " <> value -> value
             _other -> nil
           end
         end) do
      nil -> raise ArgumentError, "the summary message carries no #{field} line"
      value -> parse_recorded(field, value)
    end
  end

  defp parse_recorded("covered", value), do: String.to_integer(value)
  defp parse_recorded("watermark_tokens", value), do: String.to_integer(value)
  defp parse_recorded(_other, value), do: value

  # -- digest over the span ---------------------------------------------------

  # JSON-safe rendering of a message for `AshAgent.Digest` (RFC 8785 over
  # plain maps only). Tool calls render as id/name/inspect(args), so a digest
  # binds the call identity, not a struct's internal spelling.
  defp span_json(span) do
    Enum.map(span, fn message ->
      %{
        "role" => to_string(Map.get(message, :role)),
        "content" => message_text(message),
        "name" => blank_nil(Map.get(message, :name)),
        "tool_call_id" => blank_nil(Map.get(message, :tool_call_id)),
        "tool_calls" =>
          message
          |> Map.get(:tool_calls)
          |> List.wrap()
          |> Enum.map(fn call ->
            {id, name, args} = call_parts(call)
            %{"id" => id, "name" => name, "arguments" => inspect(args)}
          end)
      }
    end)
  end

  defp blank_nil(nil), do: nil
  defp blank_nil(value), do: to_string(value)

  # Two call shapes reach this: the flat one the tests build
  # (`id`/`name`/`arguments`) and the OpenAI shape the vendors record
  # (`id` + `function: %{name, arguments}`), where `arguments` is a JSON
  # string. Both render as id/name/inspect(args): the digest binds the call's
  # identity, never a struct's internal spelling.
  defp call_parts(call) do
    {name, args} =
      case Map.get(call, :function) do
        %{} = function ->
          {Map.get(function, :name), Map.get(function, :arguments)}

        _other ->
          {Map.get(call, :name), Map.get(call, :arguments) || Map.get(call, :args)}
      end

    id = Map.get(call, :id) || Map.get(call, :tool_call_id) || ""
    {to_string(id), to_string(name || ""), args || %{}}
  end

  # -- rendering --------------------------------------------------------------

  defp render(message, max) do
    role = Map.get(message, :role)
    calls = List.wrap(Map.get(message, :tool_calls))

    cond do
      role == :user and calls == [] and summary_message?(message) ->
        "Previous summary: (already carried above)"

      role == :user ->
        "[User]: #{clip(message_text(message), max)}"

      role == :assistant and calls != [] ->
        rendered =
          Enum.map_join(calls, "; ", fn call ->
            {id, name, args} = call_parts(call)
            "[Assistant tool calls]: #{name}(#{inspect(args)})##{id}"
          end)

        text = message_text(message)
        if text == "", do: rendered, else: rendered <> "\n[Assistant]: #{clip(text, max)}"

      role == :assistant ->
        "[Assistant]: #{clip(message_text(message), max)}"

      role == :tool ->
        "[Tool result]: #{clip(message_text(message), max)}"

      role == :system ->
        "[System]: #{clip(message_text(message), max)}"

      true ->
        ""
    end
  end

  defp clip(text, max) when is_binary(text) do
    if String.length(text) <= max do
      text
    else
      String.slice(text, 0, max) <> "… [#{String.length(text) - max} characters left out]"
    end
  end

  defp clip(_other, _max), do: ""

  # The reading of a message's content `AshAgent.Loop.Fold` uses; kept
  # identical so the estimate and the projection agree on the same bytes.
  defp message_text(message) do
    case Map.get(message, :content) do
      content when is_binary(content) ->
        content

      parts when is_list(parts) ->
        Enum.map_join(parts, fn
          %{text: t} when is_binary(t) -> t
          t when is_binary(t) -> t
          _ -> ""
        end)

      _other ->
        ""
    end
  end
end
