defmodule Harness.Telemetry do
  @moduledoc """
  The capture side of the telemetry spine (summary level).

  One handler is attached to what the stack already emits:

    * `[:req_llm, :request, :start | :stop | :exception]`: model calls
      (tokens incl. cached, time to first chunk, finish reason);
    * `[:ash_agent, :run, :step, ...]` and `[:ash_agent, :invocation,
      :execute, ...]`: loop steps and governed tool executions, named by
      `AshAgent.OpenTelemetry`;
    * `[:ash, <short_name>, <kind>, :start | :stop]` for every configured
      domain except the span store's own: each Ash action;
    * `Reactor.Middleware.Telemetry`'s run and step events.

  Handlers never block and never write: a finished span is a plain map cast
  to `Harness.Telemetry.Writer`. Pairing uses a per-process stack in the
  process dictionary (the `:start` pushes a span id, its `:stop` pops it),
  so a span's parent is whatever span was open in the same process. The
  trace is one per run: the step handler binds the run's trace id for the
  duration of the step; model calls also carry it in req_llm's
  `extra_metadata.caller` (`"run:<id>:<seq>"`), set by
  `Harness.AI.GuardedReqLLM`. Spans with no trace are dropped: work outside
  any run (cron sweeps, boot) is not part of a run's record.

  # GAP: the capture has one user; it moves to ash_agent when a second host needs it
  """

  alias Harness.Telemetry.Writer

  @handler_id "harness-telemetry"
  @trace_key :harness_telemetry_trace
  @stack_key :harness_telemetry_stack

  @ash_kinds [
    :create,
    :read,
    :update,
    :destroy,
    :action,
    :bulk_create,
    :bulk_update,
    :bulk_destroy
  ]

  @reactor_events [
    [:reactor, :run, :start],
    [:reactor, :run, :stop],
    [:reactor, :step, :run, :start],
    [:reactor, :step, :run, :stop]
  ]

  # Slice 3.2: the loop guards' verdicts (AshAgent.Loop) become
  # zero-duration spans in the run's trace, so the scorecard and a reader of
  # the trace see when and why the run was steered or stopped.
  @loop_events [
    [:ash_agent, :loop, :guard],
    [:ash_agent, :run, :fail_fast],
    [:harness, :loop, :compaction]
  ]

  @doc "Attach the capture handler (idempotent)."
  @spec attach() :: :ok
  def attach do
    :telemetry.detach(@handler_id)
    :ok = :telemetry.attach_many(@handler_id, events(), &__MODULE__.handle_event/4, nil)
  end

  @doc "Detach the capture handler."
  @spec detach() :: :ok | {:error, :not_found}
  def detach, do: :telemetry.detach(@handler_id)

  @doc "Every event the handler is attached to."
  @spec events() :: [[atom()]]
  def events do
    req_llm =
      for suffix <- [:start, :stop, :exception], do: [:req_llm, :request, suffix]

    agent =
      for prefix <- AshAgent.OpenTelemetry.events(),
          suffix <- [:start, :stop, :exception],
          do: prefix ++ [suffix]

    ash =
      for short <- ash_short_names(),
          kind <- @ash_kinds,
          suffix <- [:start, :stop],
          do: [:ash, short, kind, suffix]

    req_llm ++ agent ++ ash ++ @reactor_events ++ @loop_events
  end

  defp ash_short_names do
    :harness
    |> Application.get_env(:ash_domains, [])
    |> Enum.reject(&(&1 == Harness.Telemetry.SpanStore))
    |> Enum.map(&Ash.Domain.Info.short_name/1)
    |> Enum.uniq()
  end

  # --- trace ids -------------------------------------------------------------

  @doc """
  The trace id of a run: the trace part of its `traceparent` when it has
  one, otherwise its uuid as 32 hex characters (a valid W3C trace id).
  """
  @spec trace_id(map() | String.t() | nil) :: String.t() | nil
  def trace_id(%{traceparent: "00-" <> rest} = _run) when byte_size(rest) >= 32,
    do: binary_part(rest, 0, 32)

  def trace_id(%{id: id}), do: trace_id(id)
  def trace_id(id) when is_binary(id) and byte_size(id) == 36, do: String.replace(id, "-", "")
  def trace_id(_), do: nil

  @doc "The run id in a model-call caller string (`\"run:<id>:<seq>\"`), or nil."
  @spec run_id_of_caller(term()) :: String.t() | nil
  def run_id_of_caller("run:" <> rest) do
    case String.split(rest, ":") do
      [id | _] when byte_size(id) == 36 -> id
      _ -> nil
    end
  end

  def run_id_of_caller(_), do: nil

  @doc "Bind `trace_id` to the calling process for `fun`'s duration."
  @spec with_trace(String.t() | nil, (-> result)) :: result when result: var
  def with_trace(trace_id, fun) do
    previous = Process.get(@trace_key)
    Process.put(@trace_key, trace_id)

    try do
      fun.()
    after
      if previous, do: Process.put(@trace_key, previous), else: Process.delete(@trace_key)
    end
  end

  @doc "The trace bound to the calling process, if any."
  @spec current_trace() :: String.t() | nil
  def current_trace, do: Process.get(@trace_key)

  # --- the handler -----------------------------------------------------------

  @doc false
  def handle_event(event, measurements, metadata, _config) do
    do_handle(event, measurements, metadata)
  rescue
    # A capture bug must never fail the work it observes.
    _ -> :ok
  end

  # ash_agent steps bind the run's trace for the step's duration.
  defp do_handle([:ash_agent, :run, :step, :start], _m, %{run: run}) do
    trace = trace_id(run)
    Process.put({@trace_key, :step_previous}, Process.get(@trace_key))
    if trace, do: Process.put(@trace_key, trace)
    push([:ash_agent, :run, :step], trace)
  end

  defp do_handle([:ash_agent, :run, :step, suffix], m, meta) when suffix in [:stop, :exception] do
    span = AshAgent.OpenTelemetry.step(meta.run, meta[:agent_version])
    status = agent_status(:step, suffix, meta)

    attrs =
      Map.merge(span.attributes, %{
        "harness.run_id" => meta.run.id,
        "harness.step_seq" => Map.get(meta.run, :step_seq)
      })

    finish([:ash_agent, :run, :step], span.name, :internal, m, status, attrs)

    case Process.delete({@trace_key, :step_previous}) do
      nil -> Process.delete(@trace_key)
      previous -> Process.put(@trace_key, previous)
    end
  end

  defp do_handle([:ash_agent, :invocation, :execute, :start], _m, %{invocation: inv}) do
    trace = trace_id(%{traceparent: inv.traceparent, id: inv.run_id}) || current_trace()
    push([:ash_agent, :invocation, :execute], trace)
  end

  defp do_handle([:ash_agent, :invocation, :execute, suffix], m, meta)
       when suffix in [:stop, :exception] do
    span = AshAgent.OpenTelemetry.tool(meta.invocation)
    status = agent_status(:tool, suffix, meta)
    finish([:ash_agent, :invocation, :execute], span.name, :internal, m, status, span.attributes)
  end

  defp do_handle([:req_llm, :request, :start], _m, meta) do
    push([:req_llm, :request], trace_of_model_call(meta))
  end

  defp do_handle([:req_llm, :request, suffix], m, meta) when suffix in [:stop, :exception] do
    attrs = model_call_attributes(meta)
    status = if suffix == :exception or meta[:error], do: :error, else: :ok
    model = Map.get(attrs, "gen_ai.request.model", "model")
    name = "chat " <> to_string(model)

    case finish([:req_llm, :request], name, :client, m, status, attrs, trace_of_model_call(meta)) do
      nil ->
        :ok

      span ->
        caller = get_in(meta, [:extra_metadata, :caller])
        if caller, do: Writer.model_call_usage(caller, span)
    end
  end

  defp do_handle([:ash, short, kind, :start], _m, meta) when kind in @ash_kinds do
    if meta[:domain] != Harness.Telemetry.SpanStore do
      push([:ash, short, kind], current_trace())
    end
  end

  defp do_handle([:ash, short, kind, :stop], m, meta) when kind in @ash_kinds do
    if meta[:domain] != Harness.Telemetry.SpanStore do
      resource = meta[:resource_short_name] || short_resource(meta[:resource])
      name = "ash.#{kind} #{resource}.#{meta[:action]}"

      attrs = %{
        "ash.domain" => inspect(meta[:domain]),
        "ash.resource" => inspect(meta[:resource]),
        "ash.action" => to_string(meta[:action]),
        "ash.kind" => Atom.to_string(kind)
      }

      finish([:ash, short, kind], name, :internal, m, :ok, attrs)
    end
  end

  defp do_handle([:reactor, :run, :start], _m, _meta), do: push([:reactor, :run], current_trace())

  defp do_handle([:reactor, :run, :stop], m, meta) do
    name = "reactor.run #{inspect(meta[:id] || meta[:reactor])}"
    finish([:reactor, :run], name, :internal, m, :ok, %{})
  end

  defp do_handle([:reactor, :step, :run, :start], _m, _meta),
    do: push([:reactor, :step], current_trace())

  defp do_handle([:reactor, :step, :run, :stop], m, meta) do
    step = meta[:step]
    step_name = if is_map(step), do: inspect(Map.get(step, :name)), else: "step"
    status = if match?({:error, _}, meta[:result]), do: :error, else: :ok
    finish([:reactor, :step], "reactor.step " <> step_name, :internal, m, status, %{})
  end

  defp do_handle([:ash_agent, :loop, :guard], m, meta) do
    if (m[:notes] || 0) > 0 or meta[:fail] do
      point_span("harness.loop.guard", (meta[:fail] && :error) || :ok, %{
        "harness.loop.notes" => m[:notes],
        "harness.loop.context_used" => m[:context_used],
        "harness.loop.fail" => fail_text(meta[:fail]),
        "harness.loop.stats" => meta[:stats] || %{}
      })
    end

    :ok
  end

  # Compaction's log-only observation: what the writer would do, recorded so
  # a later decision to turn it on cites measured trigger rates.
  defp do_handle([:harness, :loop, :compaction], m, meta) do
    point_span("harness.loop.compaction", :ok, %{
      "harness.loop.compaction_boundary" => meta[:boundary],
      "harness.loop.compaction_span_messages" => meta[:span_messages],
      "harness.loop.compaction_span_tokens" => m[:span_tokens],
      "harness.loop.compaction_watermark" => meta[:watermark],
      "harness.loop.compaction_merge" => meta[:merge?]
    })

    :ok
  end

  defp do_handle([:ash_agent, :run, :fail_fast], _m, meta) do
    point_span("harness.loop.fail_fast", :error, %{
      "harness.loop.class" => meta[:code],
      "harness.loop.reason" => meta[:reason],
      "harness.run.id" => meta[:run_id]
    })
  end

  defp do_handle(_event, _m, _meta), do: :ok

  defp fail_text({class, reason}), do: "#{class}: #{reason}"
  defp fail_text(_), do: nil

  defp point_span(name, status, attrs) do
    trace = current_trace()

    if is_binary(trace) do
      now = System.system_time(:microsecond)
      stack = Process.get(@stack_key, [])

      Writer.record(%{
        trace_id: trace,
        span_id: new_span_id(),
        parent_span_id: parent_of(stack, trace),
        name: name,
        kind: :internal,
        start_us: now,
        end_us: now,
        status: status,
        attributes: attrs
      })
    end

    :ok
  end

  # --- span pairing ------------------------------------------------------------

  defp push(prefix, trace) do
    stack = Process.get(@stack_key, [])
    parent = parent_of(stack, trace)
    span_id = new_span_id()
    Process.put(@stack_key, [{prefix, span_id, parent, trace} | stack])
    :ok
  end

  defp parent_of([{_prefix, span_id, _parent, trace} | _], trace) when not is_nil(trace),
    do: span_id

  defp parent_of(_stack, _trace), do: nil

  # Pops the innermost open span of `prefix` and casts the finished span.
  # Returns the span map, or nil when it has no trace.
  defp finish(prefix, name, kind, measurements, status, attrs, trace \\ nil) do
    stack = Process.get(@stack_key, [])

    {entry, rest} =
      case Enum.split_while(stack, fn {p, _, _, _} -> p != prefix end) do
        {before, [found | after_]} -> {found, before ++ after_}
        {_all, []} -> {nil, stack}
      end

    Process.put(@stack_key, rest)

    {span_id, parent, entry_trace} =
      case entry do
        {_p, id, parent, t} -> {id, parent, t}
        nil -> {new_span_id(), nil, nil}
      end

    trace = trace || entry_trace || current_trace()

    if is_binary(trace) do
      end_us = System.system_time(:microsecond)
      duration_us = duration_us(measurements)

      span = %{
        trace_id: trace,
        span_id: span_id,
        parent_span_id: parent,
        name: String.slice(name, 0, 255),
        kind: kind,
        start_us: end_us - duration_us,
        end_us: end_us,
        status: status,
        attributes: attrs
      }

      Writer.record(span)
      span
    end
  end

  defp duration_us(%{duration: d}) when is_integer(d),
    do: System.convert_time_unit(d, :native, :microsecond)

  defp duration_us(_), do: 0

  defp new_span_id, do: Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)

  defp agent_status(_kind, :exception, _meta), do: :error

  defp agent_status(kind, :stop, meta) do
    case AshAgent.OpenTelemetry.status(kind, meta[:result]) do
      :ok -> :ok
      {:error, _} -> :error
    end
  end

  defp short_resource(nil), do: "?"
  defp short_resource(mod), do: mod |> Module.split() |> List.last()

  # --- model calls -------------------------------------------------------------

  defp trace_of_model_call(meta) do
    case run_id_of_caller(get_in(meta, [:extra_metadata, :caller])) do
      nil -> current_trace()
      id -> trace_id(id)
    end
  end

  @doc false
  # The GenAI attributes of a req_llm request lifecycle event's metadata.
  def model_call_attributes(meta) do
    usage = meta[:usage] || %{}
    model = meta[:model]

    model_id =
      case model do
        %{provider_model_id: pmid} when is_binary(pmid) -> pmid
        %{id: id} -> id
        other -> other && inspect(other)
      end

    ttft =
      case meta[:streaming] do
        %{time_to_first_chunk: t} when is_integer(t) ->
          System.convert_time_unit(t, :native, :microsecond)

        _ ->
          nil
      end

    %{
      "gen_ai.operation.name" => "chat",
      "gen_ai.provider.name" => meta[:provider] && to_string(meta[:provider]),
      "gen_ai.request.model" => model_id,
      "gen_ai.response.finish_reasons" =>
        meta[:finish_reason] && [to_string(meta[:finish_reason])],
      "gen_ai.usage.input_tokens" => token(usage, [:input_tokens, :input]),
      "gen_ai.usage.output_tokens" => token(usage, [:output_tokens, :output]),
      "gen_ai.usage.cache_read.input_tokens" =>
        token(usage, [:cached_tokens, :cached_input, :cache_read_tokens]),
      "gen_ai.usage.reasoning.output_tokens" => token(usage, [:reasoning_tokens, :reasoning]),
      "harness.ttft_us" => ttft,
      "harness.request_id" => meta[:request_id],
      "harness.caller" => get_in(meta, [:extra_metadata, :caller]),
      "harness.attempt" => get_in(meta, [:extra_metadata, :attempt]),
      "harness.stalled" => if(stalled?(meta[:error]), do: true),
      "harness.model.fingerprint" => Harness.Model.Fingerprint.current(model_id)
    }
    |> Map.merge(registry_attributes(meta, usage))
    |> Enum.reject(fn {_k, v} -> is_nil(v) end)
    |> Map.new()
  end

  # The attempt was cut off by a req_llm timeout (`Harness.AI.GuardedReqLLM`
  # asks again): a provider that stopped answering, not a failed request.
  defp stalled?(%ReqLLM.Error.API.Timeout{}), do: true
  defp stalled?(_error), do: false

  # What the model registry adds, only for a run started under a
  # registry key (HARNESS_MODEL_KEY): the key, the call's list-price cost in
  # micro-dollars, and for a cloud model who actually served it and the cloud
  # fingerprint (which replaces the local behavioural one, which is off for
  # cloud). A run without a key gets none of it.
  defp registry_attributes(meta, usage) do
    key = Harness.Model.Registry.active()
    entry = Harness.Model.Registry.get(key)

    if entry do
      cost =
        Harness.Model.Cost.micro_usd(Harness.Model.Registry.price(entry), %{
          input: token(usage, [:input_tokens, :input]),
          cached: token(usage, [:cached_tokens, :cached_input, :cache_read_tokens]),
          output: token(usage, [:output_tokens, :output])
        })

      base = %{"harness.model.key" => key, "harness.cost.micro_usd" => cost}

      if entry.cloud? do
        served = Harness.Model.Served.extract(meta)

        Map.merge(base, %{
          "harness.model.served_model" => served.model,
          "harness.model.served_provider" => served.provider,
          "harness.model.fingerprint" => Harness.Model.Served.fingerprint(key, served)
        })
      else
        base
      end
    else
      %{}
    end
  rescue
    _ -> %{}
  end

  defp token(usage, keys) when is_map(usage) do
    Enum.find_value(keys, fn k -> Map.get(usage, k) || Map.get(usage, Atom.to_string(k)) end)
  end

  defp token(_usage, _keys), do: nil
end
