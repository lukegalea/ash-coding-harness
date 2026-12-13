defmodule Harness.AI.GuardedReqLLM do
  @moduledoc """
  A ReqLLM that journals every call it is asked to make, and does not wait
  out a provider that stopped answering.

  Every `stream_text/3` attempt opens a `Harness.ModelCall` row (the caller,
  the messages and the attempt number), drains the provider's stream, and
  finalizes the row with the accumulated output text. The per-call usage,
  timings and finish reason are not read here: they come from req_llm's
  request stop event, via `Harness.Telemetry.Writer`, matched on the caller
  and the attempt. The drained chunks go back to the caller as the response's
  stream, so the vendor ToolLoop sees one finished stream and the response's
  metadata handle (its `:finalizing` state awaits the run's usage there) is
  the successful attempt's and still alive. A call that never gets a stream,
  or a failing `completion`, closes the row `:failed`.

  ## Stalls, and the step lease

  Draining inside `stream_text/3` is what makes a stalled call retryable: the
  caller has seen nothing of an attempt that fails, and a model call has no
  effect outside itself (the tool calls it asks for run in a later step, from
  the message the loop emits once a stream finished). A bench draw (draw 11)
  lost ~4800 s of a 6653 s wall to 16 streams that stopped answering; the run
  only moved on when the vendor's 300 s step lease expired (`claim_step`'s
  `lease_for`, not a client timeout: `stream_idle_timeout` is 900 s, and no
  completed call in the journal ran longer than 163 s).

  With `config :harness, #{inspect(__MODULE__)}, stall_ms: ms` every attempt but
  the last carries a limit, and an attempt that hits a timeout closes its row
  `:failed` with `stalled: true` and the request is made again, up to
  `attempts` times (default 3). What the limit measures is `stall:`:

    * `:total` (default; the cloud): req_llm's `total_timeout`, a limit on the
      WHOLE attempt. It cuts a stream that is still emitting tokens, so it is
      only right where a healthy call is short (cloud p99.9 41 s) and a stalled
      stream is not silent: the 12-12 stalls outlived the idle timer, because
      the provider kept the stream busy without finishing the call;
    * `:idle` (the local 27B): req_llm's `stream_idle_timeout`, a limit on
      INACTIVITY. Any content, thinking or tool-call chunk resets it, so a
      stream that is still reasoning is never cut however long the turn takes
      (one draw had a 955 s turn), and a call that has gone silent (a dead
      connection, a server that lost the request) is asked again.

  The last attempt carries no stall limit, so a legitimately slow call still
  finishes.

  **No attempt may outlive the step's lease** (`Harness.Execution.StepLease`). The vendor claims a step again when its lease expires, whether
  or not the call is still alive: two live model calls for one step, and the
  first one's answer is discarded. So the whole call, retries included, is
  held to `lease - 30 s` from the moment `stream_text/3` starts: every attempt
  carries `total_timeout: min(call limit, what is left)`, and no retry starts
  when too little is left to be worth it. A call that does not fit raises and
  leaves the lease to recover the step, as before.

  A reply that stopped at the output cap (`finish_reason: :length`) is a
  runaway generation, not an answer: in the journal all 5 of them (32,768
  tokens, 6 to 15 minutes) were superseded by the lease's re-ask, which
  answered in 3 to 6 s every time. The step lease no longer re-asks, so that
  re-ask is made here: the attempt is closed `:failed` (`stalled: false`, error
  `truncated`) and asked again while attempts and lease are left; the last
  attempt's truncated reply goes to the caller as it always did.

  `transport:` names the module whose `stream_text/3` makes the request
  (default `ReqLLM`); it is the test seam.
  """
  require Logger

  alias Harness.ModelCall

  @owner Harness.Execution.Identity.owner_actor()
  @default_attempts 3

  # No call, retries included, runs past its step's lease less this margin
  # (claiming the step, rebuilding the conversation and holding the budget
  # happen between the claim and the first request). A retry needs at least
  # `@min_attempt_ms` left to start.
  @lease_margin_ms Harness.Model.Stall.lease_margin_ms()
  @min_attempt_ms 5_000

  # A stream that stops making semantic progress dies at two minutes (when the
  # caller names no limit; the local and cloud runtime configs name 15). The
  # idle watchdog counts real tokens only (req_llm classifies provider
  # keep-alive comments as non-semantic, and thinking chunks as progress), so a
  # healthy stream that is actually generating resets it continuously and never
  # trips it. The whole-call limit defaults to the step lease (see the
  # moduledoc), `config :harness, GuardedReqLLM, total_timeout:` lowers it: the
  # watchdog exists so a hung call cannot park a run forever, not to race a
  # slow but working generation.
  @default_stream_idle_timeout 2 * 60 * 1_000

  defp timeout(key, default) do
    Application.get_env(:harness, __MODULE__, []) |> Keyword.get(key, default)
  end

  defp call_limit_ms, do: timeout(:total_timeout, max(lease_budget_ms(), 1_000))

  defp lease_budget_ms, do: Harness.Execution.StepLease.ms() - @lease_margin_ms

  defp now_ms, do: System.monotonic_time(:millisecond)

  def stream_text(model, messages, opts) do
    caller = Keyword.get(opts, :caller)
    label = label(model)
    # The pre-model seam (slice 3.2): project rules, fold, guard steering.
    # The journal row records what the model actually saw.
    messages = Harness.Loop.Context.prepare(messages, model, caller)

    # `:caller` is the harness' journaling metadata (stepper -> ToolLoop opts);
    # req_llm validates every key it receives and rejects unknowns, so it must
    # not be forwarded to the real ReqLLM.
    deadline = now_ms() + lease_budget_ms()
    attempt(model, label, messages, req_opts(opts, caller), caller, 1, policy(), deadline)
  end

  defp attempt(model, label, messages, opts, caller, n, policy, deadline) do
    last? = n >= policy.attempts

    case policy.transport.stream_text(
           model,
           messages,
           attempt_opts(opts, n, policy, last?, deadline)
         ) do
      {:ok, %ReqLLM.StreamResponse{} = response} ->
        record = open_record(caller, label, messages, n)

        case drain(response) do
          {:ok, chunks, content} ->
            if not last? and retry_budget?(deadline) and truncated?(response) do
              ReqLLM.StreamResponse.close(response)
              fail_attempt(record, "truncated: finish_reason length", false)

              Logger.warning(
                "Harness.AI.GuardedReqLLM: model reply hit the output cap (#{caller}, attempt #{n} " <>
                  "of #{policy.attempts}); asking again"
              )

              attempt(model, label, messages, opts, caller, n + 1, policy, deadline)
            else
              finalize_stream(record, content)
              {:ok, %{response | stream: chunks}}
            end

          {:raised, error, stacktrace} ->
            # The raw stream already unwound; closing stops its metadata handle.
            ReqLLM.StreamResponse.close(response)
            stalled? = stall?(error)
            fail_attempt(record, error, stalled?)

            if stalled? and not last? and retry_budget?(deadline) do
              Logger.warning(
                "Harness.AI.GuardedReqLLM: model stream stalled (#{caller}, attempt #{n} of " <>
                  "#{policy.attempts}, #{policy.stall} limit #{policy.stall_ms} ms); asking again"
              )

              attempt(model, label, messages, opts, caller, n + 1, policy, deadline)
            else
              :erlang.raise(:error, error, stacktrace)
            end
        end

      {:error, reason} ->
        fail_record(caller, label, messages, reason, n)
        {:error, reason}
    end
  end

  # A retry that has less than a few seconds of the step's lease left could not
  # finish before the vendor claims the step again.
  defp retry_budget?(deadline), do: deadline - now_ms() >= @min_attempt_ms

  # The reply stopped at the output cap (`max_tokens`): a runaway, not an answer.
  # A finished stream's metadata is ready; a handle that cannot say is not a reason to retry
  # (the ToolLoop's own await reports it).
  defp truncated?(response) do
    ReqLLM.StreamResponse.finish_reason(response) == :length
  rescue
    _error -> false
  end

  # The raw stream's own terminal runs inside the reduce, so a stream that
  # reached its natural end is left to the ToolLoop's cleanup (the metadata
  # handle must outlive it, see the moduledoc). Chunks are accumulated in
  # reverse and the output text as iodata.
  defp drain(%ReqLLM.StreamResponse{stream: raw}) do
    {chunks, text} =
      Enum.reduce(raw, {[], []}, fn chunk, {chunks, text} ->
        text = if chunk.type == :content, do: [text, chunk.text || ""], else: text
        {[chunk | chunks], text}
      end)

    {:ok, Enum.reverse(chunks), IO.iodata_to_binary(text)}
  rescue
    error -> {:raised, error, __STACKTRACE__}
  end

  # A provider that stopped answering: req_llm's own timeout errors, as the
  # error itself or as the cause of a failed stream.
  defp stall?(%ReqLLM.Error.API.Stream{cause: cause}), do: stall?(cause)
  defp stall?(%ReqLLM.Error.API.Timeout{}), do: true
  defp stall?(:timeout), do: true
  defp stall?(_error), do: false

  defp policy do
    cfg = Application.get_env(:harness, __MODULE__, [])
    stall_ms = Keyword.get(cfg, :stall_ms)

    %{
      stall_ms: stall_ms,
      stall: Keyword.get(cfg, :stall, :total),
      attempts: if(stall_ms, do: Keyword.get(cfg, :attempts, @default_attempts), else: 1),
      transport: Keyword.get(cfg, :transport, ReqLLM)
    }
  end

  defp attempt_opts(opts, n, policy, last?, deadline) do
    opts =
      case Keyword.fetch(opts, :telemetry) do
        {:ok, telemetry} when is_list(telemetry) ->
          case Keyword.fetch(telemetry, :extra_metadata) do
            {:ok, extra} ->
              Keyword.put(
                opts,
                :telemetry,
                Keyword.put(telemetry, :extra_metadata, Map.put(extra, :attempt, n))
              )

            :error ->
              opts
          end

        _ ->
          opts
      end

    # The whole attempt ends inside the step's lease; a non-last attempt also
    # ends at the stall limit when that limit is a total one.
    left = max(deadline - now_ms(), 1_000)
    total = min(Keyword.get(opts, :total_timeout, left), left)

    cond do
      policy.stall_ms && not last? && policy.stall == :idle ->
        opts
        |> Keyword.put(:total_timeout, total)
        |> Keyword.put(:stream_idle_timeout, policy.stall_ms)

      policy.stall_ms && not last? ->
        Keyword.put(opts, :total_timeout, min(policy.stall_ms, total))

      true ->
        Keyword.put(opts, :total_timeout, total)
    end
  end

  defp finalize_stream(nil, _content), do: :ok

  defp finalize_stream(record, content) do
    Ash.update(
      record,
      %{status: :completed, output: %{:output_text => content, :parts => :sealed}},
      action: :finalize,
      actor: @owner
    )
  end

  defp fail_attempt(nil, _error, _stalled?), do: :ok

  defp fail_attempt(record, error, stalled?) do
    Ash.update(
      record,
      %{status: :failed, error: inspect(error), stalled: stalled?},
      action: :finalize,
      actor: @owner
    )
  end

  def completion(model, messages, opts) do
    caller = Keyword.get(opts, :caller)
    label = label(model)

    case ReqLLM.generate_text(model, messages, req_opts(opts, caller)) do
      {:ok, response} ->
        record = open_record(caller, label, messages, 1)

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
        fail_record(caller, label, messages, reason, 1)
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
      |> Keyword.put_new(:total_timeout, call_limit_ms())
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

  defp open_record(caller, label, messages, attempt) do
    case Ash.create(
           ModelCall,
           %{caller: caller, model: label, input: messages, attempt: attempt},
           action: :open,
           actor: @owner
         ) do
      {:ok, record} ->
        record

      _error ->
        nil
    end
  end

  defp fail_record(caller, label, messages, reason, attempt) do
    open_record(caller, label, messages, attempt)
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
