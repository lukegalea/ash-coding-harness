defmodule Harness.Loop.CompactionWriter do
  @moduledoc """
  The one impure step of context compaction: summarise, then commit. Runs in
  `Harness.AgentRuntime.prepare_messages/2` only when the writer has its own
  flag (`loop -> compaction -> writer: true`; the observer's `enabled` flag
  gates the log-only stage independently, so nothing turns on by accident).

  Everything that decides stays in `Harness.Loop.Compaction` (pure): the
  plan, the prompt, the answer's validation, the projection. This module
  supplies the three impure things — the stored summary (read back, never
  re-derived), the one model call (through the same overridable transport the
  step uses, under the `:compaction` label, with its own short watchdogs) and
  the commit (`Harness.Loop.CompactionRecord`, append-only).

  Failure discipline: a refused or failed summarisation returns the
  conversation unchanged (fold still holds the window); a database problem is
  logged and treated as no record; but a covered block that no longer matches
  its summary raises — `project/1`'s own loud failure, and a person looks at
  that. A raise in `prepare_messages` fails the run permanently in the
  vendor, so no compaction problem except drift may reach it.
  """

  require Logger

  alias Harness.Loop.{Compaction, CompactionRecord}

  # Short by design: a compaction must never spend the run's watchdogs.
  @total_timeout 120_000
  @idle_timeout 60_000

  @doc "Whether the writer is on. False until a person turns it on."
  @spec writer?() :: boolean()
  def writer? do
    :harness
    |> Application.get_env(:loop, [])
    |> Keyword.get(:compaction, [])
    |> Keyword.get(:writer, false)
  end

  @doc """
  The conversation the model sees: the recorded summary (when one fits) plus
  the kept tail, after at most one summarisation call. Returns `messages`
  untouched when the flag is off, nothing fires, or the call is refused.
  """
  @spec write(term(), [map()]) :: [map()]
  def write(run, messages) do
    if writer?(), do: do_write(run, messages), else: messages
  end

  defp do_write(run, messages) do
    run_id = run_id(run)
    row = run_id && latest_row(run_id, length(messages))
    conversation = if row, do: materialise(messages, row), else: messages

    case plan_or_none(conversation) do
      :none -> if row, do: Compaction.project(conversation), else: messages
      {:ok, plan} -> commit(run_id, messages, conversation, plan, row)
    end
  end

  defp run_id(run) when is_map(run), do: Map.get(run, :id)
  defp run_id(_run), do: nil

  # A record read that fails is treated as no record: the summarisation is
  # still safe (the covered text stays in the journal), and a database fault
  # is not something a compaction may turn into a run failure.
  defp latest_row(run_id, length) do
    CompactionRecord.latest(run_id, length)
  rescue
    error ->
      Logger.warning("compaction record read failed: #{Exception.message(error)}")
      nil
  end

  defp plan_or_none(conversation) do
    Compaction.plan(conversation, opts())
  rescue
    error ->
      Logger.warning("compaction plan failed: #{Exception.message(error)}")
      :none
  end

  defp commit(nil, messages, _conversation, _plan, _row), do: messages

  defp commit(run_id, messages, conversation, plan, row) do
    case summarise(plan) do
      {:ok, text} ->
        commit_summary(run_id, messages, conversation, plan, row, text)

      {:error, reason} ->
        Logger.info("compaction refused: #{inspect(reason)}")
        fallback(conversation, row, messages)
    end
  end

  defp commit_summary(run_id, messages, conversation, plan, row, text) do
    # The stored boundary indexes the journal's messages, not the projected
    # conversation: the materialised summary is not a journal row.
    boundary = plan.boundary - if(row, do: 1, else: 0)

    inserted =
      try do
        CompactionRecord.insert(
          run_id,
          boundary,
          length(plan.span),
          plan.watermark * 1.0,
          plan.span_digest,
          text
        )
      rescue
        error -> {:error, error}
      end

    case inserted do
      {:ok, _row} ->
        Compaction.project(Compaction.append_summary(conversation, plan, text))

      {:error, error} ->
        Logger.warning("compaction record write failed: #{inspect(error)}")
        fallback(conversation, row, messages)
    end
  end

  defp fallback(_conversation, nil, messages), do: messages
  defp fallback(conversation, _row, _messages), do: Compaction.project(conversation)

  # -- the stored summary, materialised ---------------------------------------
  # The journal never carries the summary; the projection inserts the stored
  # one at its boundary, so `plan/2` reads the watermark and `project/1`
  # verifies the covered block against the digest.
  defp materialise(messages, row) do
    covered = Enum.slice(messages, row.boundary - row.covered, row.covered)

    summary =
      Compaction.summary_message(row.summary, %{
        span: covered,
        watermark: row.watermark,
        span_digest: row.span_digest
      })

    Enum.slice(messages, 0, row.boundary) ++
      [summary] ++ Enum.slice(messages, row.boundary, length(messages) - row.boundary)
  end

  # -- the one summarisation call ---------------------------------------------
  defp summarise(plan) do
    config = Application.get_env(:harness, Harness.AgentRuntime, [])
    model = Keyword.get(config, :model)
    transport = Keyword.get(config, :req_llm, Harness.AI.GuardedReqLLM)

    if is_nil(model) do
      {:error, :model_not_configured}
    else
      input = Compaction.serialise_input(plan)

      try do
        case transport.stream_text(model, [ReqLLM.Context.user(Compaction.prompt(input))],
               caller: :compaction,
               total_timeout: @total_timeout,
               stream_idle_timeout: @idle_timeout
             ) do
          {:ok, %ReqLLM.StreamResponse{stream: stream, metadata_handle: handle}} ->
            text = Enum.reduce(stream, "", fn chunk, acc -> acc <> text_of(chunk) end)

            Compaction.validate_summary(%{finish_reason: finish_reason(handle), text: text})

          {:error, reason} ->
            {:error, reason}

          other ->
            {:error, {:unexpected, other}}
        end
      rescue
        error -> {:error, error}
      catch
        kind, reason -> {:error, {kind, reason}}
      end
    end
  end

  defp text_of(chunk) when is_map(chunk) do
    case Map.get(chunk, :text) do
      text when is_binary(text) -> text
      _other -> ""
    end
  end

  defp text_of(_chunk), do: ""

  defp finish_reason(handle) when is_pid(handle) do
    %{finish_reason: finish} = ReqLLM.StreamResponse.MetadataHandle.await(handle, 5_000)
    finish
  rescue
    _ -> :stop
  catch
    _, _ -> :stop
  end

  defp finish_reason(_handle), do: :stop

  defp opts do
    :harness
    |> Application.get_env(:loop, [])
    |> Keyword.get(:compaction, [])
    |> Keyword.drop([:enabled, :writer])
    |> Keyword.put(:window, Compaction.context_window())
  end
end
