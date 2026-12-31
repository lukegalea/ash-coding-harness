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

  ## The first-chunk deadline

  Neither stall limit bounds a call that never delivers a first chunk: a hung
  connect or a sick server that answers nothing sits past the drain forever,
  and the step lease (30 minutes local) is the only clock. That was 45-minute
  0-step casualties with the run-invariants census reading
  `lease_reclaims_per_100_calls` 1.91 against a 0.5 threshold. Every attempt
  is therefore held to `ttfb_ms` — `config :harness, #{inspect(__MODULE__)},
  ttfb_ms:` or `HARNESS_TTFB_MS`, default 600 000 (ten minutes: an order above
  the worst healthy cold prefill measured, ~265 s for a 100 000-token prompt,
  and far below the casualties). An attempt that delivers no chunk — any chunk,
  thinking included — within the deadline is closed `:failed` (error `ttfb`)
  and asked again on the same terms as a truncated reply; the last attempt's
  timeout raises a provider timeout, which the step's lease recovery treats
  like any other dead call.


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

  The same is made for a reply the provider finished as a tool call
  (`finish_reason: :tool_calls`) and did not carry: no `:tool_call` chunk in
  the stream, so only reasoning or text or nothing. Handed on, the vendor
  reads a turn with no tool call, spends its own empty-turn budget re-asking
  it and fails the run at the cap. A bench draw lost a run that way with the
  fix already in the tree: three such turns in a row, each finishing
  `tool_calls`, the last reasoning "run the narrow test once more" and
  emitting nothing else (the evaluator resolved the ticket from the tree).
  The attempt is closed `:failed` with error `tool_calls_missing` and asked
  again on the same terms as a truncated one; the last attempt's reply goes
  to the caller as it always did.

  `transport:` names the module whose `stream_text/3` makes the request
  (default `ReqLLM`); it is the test seam.

  ## Reasoning cap

  A `:reasoning_cap` option (`Harness.AgentRuntime` passes the agent version's
  `Harness.AI.ReasoningCap`; absent by default, and then nothing here changes) bounds how long a
  model may reason before it acts. While draining an attempt the call counts the stream's
  thinking chunks and bytes; when the estimate (`ReasoningCap.estimate/2`) reaches the cap the
  stream is closed and the SAME call is made again with thinking switched off
  (`ReasoningCap.thinking_off_hook/1`): a journaled `failed` row (`cap_hit: true`, error
  "reasoning_cap") and the retry's row, same caller. The retry carries no cap, and does not
  spend a stall attempt. Every row of a capped run records the cap it ran under and the
  harness's reasoning estimate (`reasoning_cap`, `reasoning_est`).

  A `thinking: :off` option (`HARNESS_REASONING=off`) is the same switch from the first attempt on:
  every attempt carries the provider's thinking-off field (`ReasoningCap.thinking_off_hook/1`) and no
  cap applies.
  """
  require Logger

  alias Harness.AI.RequestShape
  alias Harness.Execution.Identity
  alias Harness.ModelCall

  @default_attempts 3
  @default_ttfb_ms 600_000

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
    {limit, opts} = Keyword.pop(opts, :reasoning_cap)
    {thinking, opts} = Keyword.pop(opts, :thinking)
    # The pre-model seam (slice 3.2): project rules, fold, guard steering.
    # The journal row records what the model actually saw.
    messages = Harness.Loop.Context.prepare(messages, model, caller)

    # `:caller` is the harness' journaling metadata (stepper -> ToolLoop opts);
    # req_llm validates every key it receives and rejects unknowns, so it must
    # not be forwarded to the real ReqLLM.
    deadline = now_ms() + lease_budget_ms()

    attempt(
      model,
      label,
      messages,
      req_opts(opts, caller),
      caller,
      1,
      policy(),
      deadline,
      cap_state(model, limit, thinking)
    )
  end

  # nil: no cap. Otherwise the cap, whether this call already ran the thinking-off retry,
  # how many such retries (they do not spend stall attempts), and the switch to send.
  # `thinking: :off` (HARNESS_REASONING=off) is the same state entered at the first attempt: every attempt
  # carries the thinking-off switch and no cap applies.
  defp cap_state(_model, nil, nil), do: nil

  defp cap_state(model, limit, thinking)
       when (is_nil(limit) or (is_integer(limit) and limit > 0)) and thinking in [nil, :off] do
    case Harness.AI.ReasoningCap.thinking_off_hook(model) do
      {:ok, hook} -> %{limit: limit, hook: hook, off?: thinking == :off, retries: 0}
      {:error, reason} -> raise ArgumentError, "reasoning cap cannot run here: #{inspect(reason)}"
    end
  end

  defp cap_retries(nil), do: 0
  defp cap_retries(%{retries: retries}), do: retries

  # The cap an attempt runs under: none once thinking is off.
  defp active_limit(%{limit: limit, off?: false}), do: limit
  defp active_limit(_), do: nil

  defp with_thinking_off(opts, %{off?: true, hook: hook}),
    do: Keyword.put(opts, :on_finch_request, hook)

  defp with_thinking_off(opts, _cap), do: opts

  defp attempt(model, label, messages, opts, caller, n, policy, deadline, cap) do
    last? = n - cap_retries(cap) >= policy.attempts
    limit = active_limit(cap)
    request_opts = opts |> attempt_opts(n, policy, last?, deadline) |> with_thinking_off(cap)

    case policy.transport.stream_text(model, messages, request_opts) do
      {:ok, %ReqLLM.StreamResponse{} = response} ->
        record = open_record(caller, label, messages, n, limit)
        ttfb = ttfb_ms()

        # The drain blocks on the stream; a call that never delivers a first chunk would
        # sit past the lease. It runs in a task that tells this process when its first
        # chunk lands; no first chunk within the deadline kills the task (the hung connect
        # dies with it), closes the attempt `:failed` (error `ttfb`) and asks the same call
        # again, on the same terms as a truncated reply. Once a chunk has landed the
        # deadline is spent: the stream is held by the stall limits alone.
        drained = drain_within(response, limit, ttfb)

        case drained do
          {:drained, {:ok, chunks, content, estimate}} ->
            cond do
              not last? and retry_budget?(deadline) and truncated?(response) ->
                ReqLLM.StreamResponse.close(response)
                fail_attempt(record, "truncated: finish_reason length", false)

                Logger.warning(
                  "Harness.AI.GuardedReqLLM: model reply hit the output cap (#{caller}, attempt #{n} " <>
                    "of #{policy.attempts}); asking again"
                )

                attempt(model, label, messages, opts, caller, n + 1, policy, deadline, cap)

              not last? and retry_budget?(deadline) and tool_call_missing?(response, chunks) ->
                ReqLLM.StreamResponse.close(response)

                fail_attempt(
                  record,
                  "tool_calls_missing: finish_reason tool_calls, no tool call in the stream",
                  false
                )

                Logger.warning(
                  "Harness.AI.GuardedReqLLM: provider finished with finish_reason tool_calls and " <>
                    "no tool call (#{caller}, attempt #{n} of #{policy.attempts}); asking again"
                )

                attempt(model, label, messages, opts, caller, n + 1, policy, deadline, cap)

              true ->
                finalize_stream(record, content, limit && estimate)
                {:ok, %{response | stream: chunks}}
            end

          {:drained, {:capped, estimate}} ->
            # The model has used its reasoning budget: stop the stream and ask the same call again
            # with thinking off. Closing also stops the metadata handle.
            ReqLLM.StreamResponse.close(response)
            cap_attempt(record, estimate)

            Logger.info(
              "Harness.AI.GuardedReqLLM: reasoning reached the cap (#{caller}, attempt #{n}, ~#{estimate} of " <>
                "#{limit} tokens); asking again with thinking off"
            )

            attempt(model, label, messages, opts, caller, n + 1, policy, deadline, %{
              cap
              | off?: true,
                retries: cap.retries + 1
            })

          {:drained, {:raised, error, stacktrace}} ->
            # The raw stream already unwound; closing stops its metadata handle.
            ReqLLM.StreamResponse.close(response)
            stalled? = stall?(error)
            fail_attempt(record, error, stalled?)

            if stalled? and not last? and retry_budget?(deadline) do
              Logger.warning(
                "Harness.AI.GuardedReqLLM: model stream stalled (#{caller}, attempt #{n} of " <>
                  "#{policy.attempts}, #{policy.stall} limit #{policy.stall_ms} ms); asking again"
              )

              attempt(model, label, messages, opts, caller, n + 1, policy, deadline, cap)
            else
              Logger.warning(
                "Harness.AI.GuardedReqLLM: model call gave up (#{caller}, attempt #{n} of " <>
                  "#{policy.attempts}); " <>
                  RequestShape.format(RequestShape.summary(messages, request_opts))
              )

              :erlang.raise(:error, error, stacktrace)
            end

          :ttfb_timeout ->
            # No first chunk within the deadline: the connect or the server is dead, and
            # the drain task was killed with it. Ask the same call again; on the last
            # attempt raise a provider timeout, which the step's lease recovery treats
            # like any other dead call.
            ReqLLM.StreamResponse.close(response)
            fail_attempt(record, "ttfb: no first chunk within #{ttfb} ms", false)

            if not last? and retry_budget?(deadline) do
              Logger.warning(
                "Harness.AI.GuardedReqLLM: no first chunk within #{ttfb} ms (#{caller}, attempt #{n} " <>
                  "of #{policy.attempts}); asking again"
              )

              attempt(model, label, messages, opts, caller, n + 1, policy, deadline, cap)
            else
              Logger.warning(
                "Harness.AI.GuardedReqLLM: model call gave up (#{caller}, attempt #{n} of " <>
                  "#{policy.attempts}); " <>
                  RequestShape.format(RequestShape.summary(messages, request_opts))
              )

              raise %ReqLLM.Error.API.Timeout{kind: :connect, timeout: ttfb}
            end
        end

      {:error, reason} ->
        Logger.warning(
          "Harness.AI.GuardedReqLLM: model call gave up (#{caller}, attempt #{n} of " <>
            "#{policy.attempts}); " <>
            RequestShape.format(RequestShape.summary(messages, request_opts))
        )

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

  # The provider finished the reply as a tool call and delivered none. A fault in the stream, not the
  # model's turn: handed on, the vendor reads an empty turn and pays for it from the run's repair budget.
  defp tool_call_missing?(response, chunks) do
    ReqLLM.StreamResponse.finish_reason(response) == :tool_calls and
      not Enum.any?(chunks, &(&1.type == :tool_call))
  rescue
    _error -> false
  end

  # The raw stream's own terminal runs inside the reduce, so a stream that
  # reached its natural end is left to the ToolLoop's cleanup (the metadata
  # handle must outlive it, see the moduledoc). Chunks are accumulated in
  # reverse and the output text as iodata. Under a cap the thinking chunks
  # and bytes are counted, and the reduce stops the moment the estimate
  # reaches it: `{:capped, estimate}`.
  # `{:drained, result}` of `drain/3`, or `:ttfb_timeout` when no first chunk landed within
  # `ttfb` ms. A task that finishes in the window between the timeout and its shutdown
  # keeps its result.
  defp drain_within(response, limit, ttfb) do
    tag = make_ref()
    parent = self()

    task =
      Task.async(fn -> drain(response, limit, fn -> send(parent, {tag, :first_chunk}) end) end)

    receive do
      {^tag, :first_chunk} ->
        {:drained, Task.await(task, :infinity)}

      {ref, result} when ref == task.ref ->
        Process.demonitor(ref, [:flush])
        {:drained, result}
    after
      ttfb ->
        case Task.shutdown(task, :brutal_kill) do
          {:ok, result} -> {:drained, result}
          _ -> :ttfb_timeout
        end
    end
    |> tap(fn _ ->
      receive do
        {^tag, :first_chunk} -> :ok
      after
        0 -> :ok
      end
    end)
  end

  defp drain(%ReqLLM.StreamResponse{stream: raw}, limit, on_first) do
    drained =
      Enum.reduce_while(raw, {[], [], 0, 0}, fn chunk,
                                                {chunks, text, think_chunks, think_bytes} ->
        if chunks == [], do: on_first.()
        text = if chunk.type == :content, do: [text, chunk.text || ""], else: text

        {think_chunks, think_bytes} =
          if chunk.type == :thinking,
            do: {think_chunks + 1, think_bytes + byte_size(chunk.text || "")},
            else: {think_chunks, think_bytes}

        estimate = Harness.AI.ReasoningCap.estimate(think_chunks, think_bytes)

        if limit && chunk.type == :thinking && estimate >= limit,
          do: {:halt, {:capped, estimate}},
          else: {:cont, {[chunk | chunks], text, think_chunks, think_bytes}}
      end)

    case drained do
      {:capped, estimate} ->
        {:capped, estimate}

      {chunks, text, think_chunks, think_bytes} ->
        {:ok, Enum.reverse(chunks), IO.iodata_to_binary(text),
         Harness.AI.ReasoningCap.estimate(think_chunks, think_bytes)}
    end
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

  # The first-chunk deadline (see the moduledoc). Config first, environment second,
  # ten minutes otherwise.
  defp ttfb_ms do
    cfg = Application.get_env(:harness, __MODULE__, [])

    case Keyword.get(cfg, :ttfb_ms) do
      nil ->
        case System.get_env("HARNESS_TTFB_MS") do
          nil ->
            @default_ttfb_ms

          value ->
            case Integer.parse(value) do
              {ms, ""} when ms > 0 -> ms
              _ -> @default_ttfb_ms
            end
        end

      ms when is_integer(ms) and ms > 0 ->
        ms

      _ ->
        @default_ttfb_ms
    end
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

  defp finalize_stream(nil, _content, _estimate), do: :ok

  # `estimate` is nil for a call without a cap: its row is exactly what it was before the cap existed.
  defp finalize_stream(record, content, estimate) do
    params = %{status: :completed, output: %{:output_text => content, :parts => :sealed}}
    params = if estimate, do: Map.put(params, :reasoning_est, estimate), else: params
    Ash.update(record, params, action: :finalize, actor: owner())
  end

  defp cap_attempt(nil, _estimate), do: :ok

  defp cap_attempt(record, estimate) do
    Ash.update(
      record,
      %{status: :failed, error: "reasoning_cap", cap_hit: true, reasoning_est: estimate},
      action: :finalize,
      actor: owner()
    )
  end

  defp fail_attempt(nil, _error, _stalled?), do: :ok

  defp fail_attempt(record, error, stalled?) do
    Ash.update(
      record,
      %{status: :failed, error: inspect(error), stalled: stalled?},
      action: :finalize,
      actor: owner()
    )
  end

  # A non-streamed completion is never capped: the option is dropped, as `req_llm` rejects unknown keys.
  def completion(model, messages, opts) do
    caller = Keyword.get(opts, :caller)
    label = label(model)
    opts = Keyword.drop(opts, [:reasoning_cap, :thinking])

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
            actor: owner()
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
  # A cloud model also asks req_llm for raw payload capture, only so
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

  defp open_record(caller, label, messages, attempt, limit \\ nil) do
    params = %{caller: caller, model: label, input: messages, attempt: attempt}
    params = if limit, do: Map.put(params, :reasoning_cap, limit), else: params

    case Ash.create(ModelCall, params, action: :open, actor: owner()) do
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
          actor: owner()
        )
    end)
  end

  # Read at each use, never at compile: a host may name the owner in its runtime configuration.
  defp owner, do: Identity.owner_actor()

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
