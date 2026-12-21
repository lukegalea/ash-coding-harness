defmodule Harness.Telemetry.Writer do
  @moduledoc """
  The batching writer behind `Harness.Telemetry`.

  Handlers cast finished spans here and return at once. The writer buffers
  them and flushes with one `Ash.bulk_create` per batch, on size or on an
  interval, so the run loop never waits on telemetry. When its mailbox is
  over `@max_queue` a span is dropped and counted (`dropped/0`) rather than
  growing memory without bound.

  It also fills each model call's journal row (`Harness.ModelCall`
  `:record_usage`) from the req_llm stop event, matched by the caller
  string. A sync `completion` emits its stop event before its journal row
  is opened, so an unmatched caller is retried on the next few flushes.

  # GAP: the capture has one user; it moves to ash_agent when a second host needs it
  """
  use GenServer
  require Ash.Query
  require Logger

  alias Harness.Telemetry.Span

  @flush_ms 500
  @batch 200
  @max_queue 10_000
  @usage_attempts 10
  @dropped_key {__MODULE__, :dropped}

  # --- client ----------------------------------------------------------------

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "Queue one finished span (never blocks; drops and counts on overload)."
  @spec record(map()) :: :ok
  def record(span), do: send_or_drop({:span, span})

  @doc "Queue the model-call usage update for `caller` from its finished span."
  @spec model_call_usage(String.t(), map()) :: :ok
  def model_call_usage(caller, span), do: send_or_drop({:usage, caller, span, 0})

  @doc "Write everything queued so far (for tests and run end)."
  @spec flush(timeout()) :: :ok
  def flush(timeout \\ 15_000) do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      _pid -> GenServer.call(__MODULE__, :flush, timeout)
    end
  end

  @doc "How many spans were dropped for overload since boot."
  @spec dropped() :: non_neg_integer()
  def dropped do
    case :persistent_term.get(@dropped_key, nil) do
      nil -> 0
      ref -> :counters.get(ref, 1)
    end
  end

  defp send_or_drop(msg) do
    case Process.whereis(__MODULE__) do
      nil ->
        :ok

      pid ->
        case Process.info(pid, :message_queue_len) do
          {:message_queue_len, n} when n > @max_queue -> count_drop()
          _ -> GenServer.cast(pid, msg)
        end
    end
  end

  defp count_drop do
    case :persistent_term.get(@dropped_key, nil) do
      nil -> :ok
      ref -> :counters.add(ref, 1, 1)
    end
  end

  # --- server ------------------------------------------------------------------

  @impl true
  def init(_opts) do
    if :persistent_term.get(@dropped_key, nil) == nil do
      :persistent_term.put(@dropped_key, :counters.new(1, [:atomics]))
    end

    schedule()
    {:ok, %{spans: [], count: 0, usage: []}}
  end

  @impl true
  def handle_cast({:span, span}, state) do
    state = %{state | spans: [span | state.spans], count: state.count + 1}
    if state.count >= @batch, do: {:noreply, write_spans(state)}, else: {:noreply, state}
  end

  def handle_cast({:usage, caller, span, attempt}, state) do
    {:noreply, %{state | usage: [{caller, span, attempt} | state.usage]}}
  end

  @impl true
  def handle_call(:flush, _from, state), do: {:reply, :ok, flush_all(state, true)}

  @impl true
  def handle_info(:flush, state) do
    schedule()
    {:noreply, flush_all(state, false)}
  end

  defp schedule, do: Process.send_after(self(), :flush, @flush_ms)

  defp flush_all(state, final?) do
    state
    |> write_spans()
    |> write_usage(final?)
  end

  defp write_spans(%{spans: []} = state), do: state

  defp write_spans(state) do
    spans = Enum.reverse(state.spans)

    try do
      result =
        Ash.bulk_create(spans, Span, :record,
          authorize?: false,
          return_errors?: true,
          stop_on_error?: false,
          return_records?: false
        )

      if result.error_count > 0 do
        Logger.warning("Harness.Telemetry.Writer: #{result.error_count} span(s) not written")
      end
    rescue
      e -> Logger.warning("Harness.Telemetry.Writer: span batch failed: #{inspect(e)}")
    end

    %{state | spans: [], count: 0}
  end

  defp write_usage(%{usage: []} = state, _final?), do: state

  defp write_usage(state, final?) do
    retry =
      state.usage
      |> Enum.reverse()
      |> Enum.flat_map(fn {caller, span, attempt} ->
        case apply_usage(caller, span) do
          :ok ->
            []

          :not_found when attempt + 1 < @usage_attempts and not final? ->
            [{caller, span, attempt + 1}]

          _ ->
            []
        end
      end)

    %{state | usage: Enum.reverse(retry)}
  end

  defp apply_usage(caller, span) do
    actor = Harness.Execution.Identity.owner_actor()

    # One row per attempt of a call (same caller): the stop event names its
    # attempt, so a stalled attempt's error event cannot land on the retry.
    attempt = span.attributes["harness.attempt"] || 1

    row =
      Harness.ModelCall
      |> Ash.Query.filter(caller == ^caller and attempt == ^attempt and is_nil(finish_reason))
      |> Ash.Query.sort(started_at: :desc)
      |> Ash.Query.limit(1)
      |> Ash.read_one(actor: actor)

    case row do
      {:ok, nil} ->
        :not_found

      {:ok, record} ->
        attrs = span.attributes

        params = %{
          usage: %{
            input_tokens: attrs["gen_ai.usage.input_tokens"],
            output_tokens: attrs["gen_ai.usage.output_tokens"],
            cached_tokens: attrs["gen_ai.usage.cache_read.input_tokens"],
            reasoning_tokens: attrs["gen_ai.usage.reasoning.output_tokens"]
          },
          ttft_us: attrs["harness.ttft_us"],
          duration_us: span.end_us - span.start_us,
          finish_reason:
            case attrs["gen_ai.response.finish_reasons"] do
              [reason | _] -> reason
              _ -> if span.status == :error, do: "error", else: "unknown"
            end,
          fingerprint: attrs["harness.model.fingerprint"],
          cost_micro_usd: attrs["harness.cost.micro_usd"],
          served_model: attrs["harness.model.served_model"],
          served_provider: attrs["harness.model.served_provider"]
        }

        case Ash.update(record, params, action: :record_usage, actor: actor) do
          {:ok, _} -> :ok
          {:error, error} -> {:error, error}
        end

      {:error, error} ->
        {:error, error}
    end
  rescue
    e -> {:error, e}
  end
end
