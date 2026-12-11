defmodule Harness.AI.GuardedReqLLM do
  @moduledoc """
  A ReqLLM that journals every call it is asked to make.

  Every `stream_text/3` opens a `Harness.ModelCall` row (the caller and the
  messages), then finalizes it when the stream is consumed: the accumulated
  output text. The stream's per-call usage is not read here (the row's
  usage, timings and finish reason come from req_llm's request stop event,
  via `Harness.Telemetry.Writer`): the vendor's
  ToolLoop fetches usage in its `:finalizing` state for the run's budget
  accounting, and it awaits the same metadata handle this stream owns — so
  the wrapper must keep that handle alive past the stream's natural
  terminal (see observe/2). A call that never gets a stream, or a failing
  `completion`, closes the row `:failed`. The stream passes through to the
  caller unchanged; the ToolLoop never sees the journal.
  """
  require Logger

  alias Harness.ModelCall

  @owner Harness.Execution.Identity.owner_actor()

  # A whole model call — retries included — dies at fifteen minutes; a stream
  # that stops making semantic progress dies at two. The idle watchdog counts
  # real tokens only (req_llm classifies provider keep-alive comments as
  # non-semantic), so a healthy stream that is actually generating resets it
  # continuously and never trips it — two minutes of silence means the model
  # has stopped, not that it is thinking slowly. The totals are generous by
  # design: the watchdog exists so a hung call cannot park a run forever, not
  # to race a slow but working generation.
  @default_total_timeout 15 * 60 * 1_000
  @default_stream_idle_timeout 2 * 60 * 1_000

  defp timeout(key, default) do
    Application.get_env(:harness, __MODULE__, []) |> Keyword.get(key, default)
  end

  def stream_text(model, messages, opts) do
    caller = Keyword.get(opts, :caller)
    label = label(model)
    # The pre-model seam (slice 3.2): project rules, fold, guard steering.
    # The journal row records what the model actually saw.
    messages = Harness.Loop.Context.prepare(messages, model, caller)

    # `:caller` is the harness' journaling metadata (stepper -> ToolLoop opts);
    # req_llm validates every key it receives and rejects unknowns, so it must
    # not be forwarded to the real ReqLLM.
    case ReqLLM.stream_text(model, messages, req_opts(opts, caller)) do
      {:ok, %ReqLLM.StreamResponse{} = response} ->
        record = open_record(caller, label, messages)
        {:ok, %{response | stream: observe(response, record)}}

      {:error, reason} ->
        fail_record(caller, label, messages, reason)
        {:error, reason}
    end
  end

  # Wraps the raw lazy stream with a plain `Stream.resource` that passes the
  # reduce protocol through verbatim. `Stream.transform` cannot be used: the
  # vendor's ToolLoop drives the stream with `Enumerable.reduce` and
  # suspends the reducer with the chunk itself (a struct), and the transform
  # layer mishandles resuming past the final chunk in that shape.
  #
  # Observation only: accumulated `:content` text and, on the terminal
  # signal, a `:finalize` of the journal row (usage left to the writer). The
  # terminal must not call `ReqLLM.StreamResponse.usage/1` either: the
  # vendor ToolLoop fetches usage in its `:finalizing` state (the run's
  # budget accounting) and awaits the same metadata handle, so the handle
  # must still be alive when the ToolLoop gets there. That constrains the
  # after-callback: it may only drive the raw stream to a terminal when the
  # raw stream did not reach one itself (see observe/2).
  #
  # Failed streams raise from the raw stream instead of terminating, so the
  # record is left `:streaming` on failure; the run itself records the
  # failure, and P8 recovery reconciles such rows to `:failed`.
  defp observe(%ReqLLM.StreamResponse{stream: raw} = _response, record) do
    cont = fn command ->
      Enumerable.reduce(raw, command, fn chunk, _acc -> {:suspend, chunk} end)
    end

    Stream.resource(
      fn -> %{cont: cont, content: "", record: record, terminal?: false} end,
      fn state ->
        step(state, state.cont.({:cont, nil}))
      end,
      fn state ->
        # Drive the raw reduce to a terminal only when it did not terminate
        # on its own (consumer halt or an error in flight). If it did
        # terminate, the captured continuation holds pre-terminal state:
        # re-driving it re-runs the raw after-callback with
        # exhausted? == false and the failure ref already consumed, so the
        # callback re-fires cancel.() and stops the metadata handle that
        # the vendor ToolLoop's :finalizing is about to await, crashing the
        # step with (EXIT) no process. On a natural terminal the
        # StreamServer is already done; the ToolLoop's own cleanup closes
        # the stream response when its enumeration ends.
        if not state.terminal? do
          state.cont.({:halt, nil})
        end

        :ok
      end
    )
  end

  defp step(state, {:suspended, chunk, cont}) do
    content =
      if chunk.type == :content,
        do: state.content <> (chunk.text || ""),
        else: state.content

    {[chunk], %{state | cont: cont, content: content}}
  end

  # Mirror the raw stream's terminal kinds so the consumer sees the same
  # tuple shapes it would without the journal. Every terminal marks
  # terminal? so the after-callback leaves the raw session alone (see
  # observe/2).
  defp step(state, {:halted, _acc}) do
    state = %{state | terminal?: true}
    finalize_stream(state)
    {:halt, state}
  end

  defp step(state, {:done, _acc}) do
    state = %{state | terminal?: true}
    finalize_stream(state)
    :done
  end

  defp step(state, {:halt, _acc}) do
    state = %{state | terminal?: true}
    finalize_stream(state)
    {:halt, state}
  end

  defp step(state, other) do
    Logger.error("Harness.AI.GuardedReqLLM: unexpected reduce result #{inspect(other)}")
    # Treat as terminal: skipping the halt-drive keeps the metadata handle
    # alive so the ToolLoop's :finalizing await cannot exit on a dead
    # process.
    state = %{state | terminal?: true}
    finalize_stream(state)
    {:halt, state}
  end

  defp finalize_stream(%{record: nil}) do
    :ok
  end

  defp finalize_stream(state) do
    Ash.update(
      state.record,
      %{
        status: :completed,
        output: %{:output_text => state.content, :parts => :sealed}
      },
      action: :finalize,
      actor: @owner
    )
  end

  def completion(model, messages, opts) do
    caller = Keyword.get(opts, :caller)
    label = label(model)

    case ReqLLM.generate_text(model, messages, req_opts(opts, caller)) do
      {:ok, response} ->
        record = open_record(caller, label, messages)

        if record do
          Ash.update(
            record,
            %{
              status: :completed,
              output: %{:output_text => ReqLLM.Response.text(response) || ""},
              usage: ReqLLM.Response.usage(response) || %{}
            },
            action: :finalize,
            actor: @owner
          )
        end

        {:ok, response}

      {:error, reason} ->
        fail_record(caller, label, messages, reason)
        {:error, reason}
    end
  end

  # `:caller` is the harness' journaling metadata: req_llm rejects unknown
  # keys, so it travels as `telemetry: [extra_metadata: %{caller: ...}]`,
  # which req_llm puts on every request lifecycle event. That is how
  # `Harness.Telemetry` ties a model call to its run's trace and its
  # journal row, without guessing from process state.
  #
  # A cloud model  also asks req_llm for raw payload capture, only so
  # the stop event carries the response's served model and provider
  # (`Harness.Model.Served`). The telemetry handler keeps those two strings and
  # drops the payload; nothing here stores or exports it.
  defp req_opts(opts, caller) do
    opts = Keyword.delete(opts, :caller)
    cloud? = Harness.Model.Registry.active_cloud?()

    # A model call that never finishes must die on its own: total_timeout is
    # the whole-call deadline (retries included) and stream_idle_timeout fails
    # a stream that stopped making semantic progress. Without them a hung
    # provider stream parks the step — and the bench arm running it —
    # forever (seen 2026-12-11: an OpenRouter stream `streaming` for an hour).
    # The caller may override either; the config may lower them.
    opts =
      opts
      |> Keyword.put_new(:total_timeout, timeout(:total_timeout, @default_total_timeout))
      |> Keyword.put_new(
        :stream_idle_timeout,
        timeout(:stream_idle_timeout, @default_stream_idle_timeout)
      )

    if is_binary(caller) or cloud? do
      telemetry = Keyword.get(opts, :telemetry, [])
      telemetry = if is_map(telemetry), do: Map.to_list(telemetry), else: telemetry

      telemetry =
        if is_binary(caller) do
          extra = Map.put(Map.new(Keyword.get(telemetry, :extra_metadata, %{})), :caller, caller)
          Keyword.put(telemetry, :extra_metadata, extra)
        else
          telemetry
        end

      telemetry = if cloud?, do: Keyword.put(telemetry, :payloads, :raw), else: telemetry
      Keyword.put(opts, :telemetry, telemetry)
    else
      opts
    end
  end

  defp open_record(caller, label, messages) do
    case Ash.create(ModelCall, %{caller: caller, model: label, input: messages},
           action: :open,
           actor: @owner
         ) do
      {:ok, record} ->
        record

      _error ->
        nil
    end
  end

  defp fail_record(caller, label, messages, reason) do
    open_record(caller, label, messages)
    |> Kernel.then(fn
      nil ->
        :ok

      record ->
        Ash.update(
          record,
          %{status: :failed, error: inspect(reason)},
          action: :finalize,
          actor: @owner
        )
    end)
  end

  defp label(model) when is_atom(model), do: Atom.to_string(model)

  defp label(model) when is_binary(model), do: model

  defp label(%LLMDB.Model{name: name, provider: provider, provider_model_id: pmid, id: id}) do
    base = name || pmid || to_string(provider)

    "#{base} (#{id})"
  end

  defp label(%{id: id} = spec) when is_binary(id) do
    provider = spec |> Map.get(:provider) |> Kernel.to_string()
    "#{id} (#{provider})"
  end

  defp label({provider, _opts} = spec) when is_atom(provider), do: inspect(spec)

  defp label(spec), do: inspect(spec)
end
