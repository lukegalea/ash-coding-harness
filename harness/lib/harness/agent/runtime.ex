defmodule Harness.AgentRuntime do
  @moduledoc """
  The AshAgent.Runtime the harness host supplies to the `Run` fragment.

  `loop_options/3` is the host's contract with `AshAi.ToolLoop`: what model
  a step calls, under what options, and how the step records the call.
  This host runs one model: the version's `model_profile` must name it, and
  the endpoint and model id come from `config :harness, Harness.AgentRuntime`
  (see runtime.exs — a local 27B by default, env-overridable). The
  profile name is a label the mission lock checks, not a provider identity:
  the same profile can serve a different endpoint.

  `around_step/2` delegates to `Harness.Memory.CompletionHook`: the step
  runs unchanged, and a completed run triggers the best-effort memory
  extraction (never affecting the run).

  `prepare_messages/2` hands the run's conversation to `AshAgent.Loop` before
  each model call (fold, loop and stall guards, steering, fail-fast).
  """
  @behaviour AshAgent.Runtime

  require Logger

  @profile "default"
  @context_window 262_144

  # This host's tool names, for the package's loop guards (`AshAgent.Loop.Guards`
  # names the defaults: edit, write, test, run_tests, read, grep, glob, list_files).
  # `failed?` is `Harness.Loop.ResultShape`'s: the journal wraps results as
  # `{"value": "<json string>"}`, which the package's default does not read.
  #
  # The EDIT class is derived from the tool declarations (`Harness.Loop.ToolClasses`: every tool whose
  # effects declaration is a workspace mutation), never listed here: the guards reset their counts at
  # the last successful edit-class call, and a hand-kept list that missed `apply_edit` made all three
  # reset-by-edit guards count straight through the run's edits.
  @loop_read ~w(repo_file_read_file repo_file_list_files ash_describe ash_search ash_context ash_validate
                ash_can ash_forbidden ash_rules ash_transitions ash_processes ash_process_instance
                ash_decisions memory_search handle_peek handle_grep trace_query trace_summary)

  @impl true
  def loop_options(version, _run, caller) do
    case config() do
      {:ok, model, req_llm_opts} ->
        with :ok <- check_profile(version),
             {:ok, cap} <- Harness.AI.ReasoningCap.for_version(version),
             {:ok, thinking} <- Harness.AI.ReasoningCap.thinking_for_version(version),
             :ok <- check_cap(cap || thinking, model) do
          {:ok,
           [
             model: model,
             req_llm: req_llm(),
             req_llm_opts:
               req_llm_opts
               |> put_cap(cap)
               |> put_thinking(thinking)
               |> Keyword.put(:caller, caller)
           ]}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp check_profile(%{model_profile: @profile}), do: :ok
  defp check_profile(version), do: {:error, {:unknown_model_profile, version.model_profile}}

  # A reasoning cap or thinking-off needs a provider path that has a switch for it; a run
  # that asks for one the model cannot honour is refused up front, not run uncapped.
  defp check_cap(nil, _model), do: :ok

  defp check_cap(_cap, model) do
    if Harness.AI.ReasoningCap.supported?(model),
      do: :ok,
      else: {:error, {:reasoning_cap_unsupported, model}}
  end

  defp put_cap(opts, nil), do: opts
  defp put_cap(opts, cap), do: Keyword.put(opts, :reasoning_cap, cap)
  defp put_thinking(opts, nil), do: opts
  defp put_thinking(opts, thinking), do: Keyword.put(opts, :thinking, thinking)

  @impl true
  def around_step(run, fun), do: Harness.Memory.CompletionHook.around_step(run, fun)

  # Loop discipline is the package's (`AshAgent.Loop`): it folds a long conversation,
  # steers away from loops and stalls, and fails a run that cannot make progress, all
  # before the model call. This host names its tools and the model's window.
  # Compaction's log-only observation runs here too — the one point that sees
  # the exact conversation the model is about to get — flag-gated and
  # best-effort: a failure in the observer never changes the messages.
  #
  # The dynamic structured-edit steering note (default OFF: its confirmation
  # fire did not reproduce the first win; HARNESS_EDIT_POLICY=1 turns it on): when
  # `config :harness, :edit_policy` is set, a one-line structured-edit
  # steering note (`Harness.Loop.EditPolicy`) is appended after the package's
  # own steering, the same way the package appends its guard notes.
  #
  # The observation compiler's proposed answers
  # (`Harness.Intent.Observation.propose/1`), appended the same way when
  # `config :harness, :observation_intent` is on — once per run, before the
  # first model call (the note carries the declared inputs' compiled reads;
  # a proposal, never enforced, and no model call).
  @impl true
  def prepare_messages(run, messages) do
    messages = drop_replayed_reasoning(messages)

    # A typed stop (`Harness.TypedStop`): a successful `stop` tool call in the current user
    # turn parks the run for a person with the reason as data, before any further model call.
    case Harness.TypedStop.from_messages_with_request(messages) do
      {:ok, park, needed} ->
        Harness.ParkRequest.record(run, park, needed)
        {:park, :needs_person, park}

      :none ->
        prepare_loop(run, messages)
    end
  end

  defp prepare_loop(run, messages) do
    # Compaction's writer (rollout stage three, `compaction: [writer: true]`):
    # summarise once, read the accepted summary back, and hand the model the
    # projected view. Flag off means the conversation is returned untouched.
    messages = Harness.Loop.CompactionWriter.write(run, messages)
    observe_compaction(messages)

    loop_opts = [
      context_window: context_window(),
      guards: guard_options()
    ]

    AshAgent.Loop.prepare_messages(messages, loop_opts)
    |> uphold_rerun_kill(messages, loop_opts)
    |> apply_dead_end(messages)
    |> guard_window(loop_opts[:context_window])
    |> add_edit_policy_note(messages, run)
    |> add_observation_note(run)
    |> add_calls_left_note(run)
  end

  @doc """
  The window the loop works to: `config :harness, :loop, context_window` (`HARNESS_CONTEXT_WINDOW`) when
  set, else the active registry model's own window (`Harness.Model.Registry.context/1`), else 262144.
  """
  @spec context_window() :: pos_integer()
  def context_window do
    Application.get_env(:harness, :loop, [])[:context_window] ||
      Harness.Model.Registry.context(Harness.Model.Registry.active()) || @context_window
  end

  # `config :harness, :reasoning_replay` (`HARNESS_REASONING_REPLAY=drop`), default unset: the package
  # strips earlier turns' reasoning only when the instructions or tools changed. `:drop` strips it from
  # every earlier assistant turn on every call. It runs before the fold and the guards, so their window
  # arithmetic sees what the model is sent; the stripped conversation is the same prefix call to call.
  defp drop_replayed_reasoning(messages) do
    case Application.get_env(:harness, :reasoning_replay) do
      :drop -> AshAi.Transcript.strip_reasoning(messages)
      {:keep, n} -> keep_recent_reasoning(messages, n)
      _ -> messages
    end
  end

  # `{:keep, n}`: the latest n to 2n-1 assistant turns keep their reasoning, the earlier ones lose
  # it. The cut moves forward n turns at a time, so the conversation sent is the same prefix call
  # to call except once per n turns (a sliding cut would break the provider's cache every call).
  defp keep_recent_reasoning(messages, n) do
    turns = Enum.count(messages, &(&1.role == :assistant))
    cut = max(div(turns, n) - 1, 0) * n

    {out, _seen} =
      Enum.map_reduce(messages, 0, fn
        %{role: :assistant} = message, seen when seen < cut ->
          {hd(AshAi.Transcript.strip_reasoning([message])), seen + 1}

        %{role: :assistant} = message, seen ->
          {message, seen + 1}

        message, seen ->
          {message, seen}
      end)

    out
  end

  # The window guard (`config :harness, :loop, window_guard: 0.9`, `false` turns it off). The package's
  # fold shortens old tool results; what fills a long run's window is the reasoning replayed from earlier
  # turns (42-50% of the input at the peak call of the largest 27B runs), which the fold leaves alone.
  # When the prompt is estimated to reach the share of the window, the call is made without part of it:
  # first all but the latest turns' reasoning, then all of it. The journal is untouched, so a run that
  # passes the line stays on the cut conversation call to call (one cache break, at the line). If it
  # still does not fit, the run fails here as `context_window`, not on the provider's refusal after an
  # oversized call. The package's estimate (`AshAgent.Loop.Fold.tokens/1`) reads about 1.26-1.3 times
  # low against the provider's own count at 100k-260k input; `@estimate_factor` corrects for it.
  @estimate_factor 1.3
  @window_keep_turns 4

  defp guard_window({:ok, prepared}, window) do
    case Application.get_env(:harness, :loop, [])[:window_guard] do
      false -> {:ok, prepared}
      share -> window_check(prepared, window, share || 0.9)
    end
  end

  defp guard_window(other, _window), do: other

  defp window_check(prepared, window, share) do
    limit = window * share
    over? = fn msgs -> AshAgent.Loop.Fold.tokens(msgs) * @estimate_factor >= limit end
    partial = if over?.(prepared), do: keep_recent_reasoning(prepared, @window_keep_turns)
    stripped = if partial && over?.(partial), do: AshAi.Transcript.strip_reasoning(prepared)

    cond do
      is_nil(partial) ->
        {:ok, prepared}

      not over?.(partial) ->
        window_event(:partly_stripped, prepared, window)
        {:ok, partial}

      not over?.(stripped) ->
        window_event(:stripped, prepared, window)
        {:ok, stripped}

      true ->
        window_event(:failed, prepared, window)

        {:fail, :permanent, "context_window",
         "the conversation is estimated at #{round(AshAgent.Loop.Fold.tokens(stripped) * @estimate_factor)} " <>
           "of #{window} tokens with no replayed reasoning left"}
    end
  end

  defp window_event(action, prepared, window) do
    :telemetry.execute(
      [:harness, :loop, :window_guard],
      %{estimated: round(AshAgent.Loop.Fold.tokens(prepared) * @estimate_factor), window: window},
      %{action: action}
    )
  end

  # `config :harness, :rerun_guard` (`HARNESS_RERUN_GUARD=progress`), default off: the package's
  # `rerun_failing` guard as it is. On: a kill is upheld only when the last four failing reruns show one failing
  # set and one output (`Harness.Loop.RerunProgress`); a failure that moved lets the run continue (the guard is
  # asked again before every call). That reaches the chains the edit class cannot: a workspace change by a
  # tool that is not an edit (`shell`, `run`) between the reruns.
  defp progress_guard?, do: Application.get_env(:harness, :rerun_guard) == :progress

  defp guard_options do
    [
      tools: [edit: Harness.Loop.ToolClasses.edit_tools(), read: @loop_read],
      failed?: &Harness.Loop.ResultShape.failed?/2
    ]
  end

  defp uphold_rerun_kill(
         {:fail, :permanent, "rerun_failing", _reason} = fail,
         messages,
         loop_opts
       ) do
    if progress_guard?() and not Harness.Loop.RerunProgress.stalled?(messages) do
      :telemetry.execute([:harness, :loop, :rerun_progress], %{overruled: 1}, %{})

      Logger.info(
        "harness rerun_guard: rerun_failing overruled, the failing tests or their output changed"
      )

      guards = Keyword.update!(loop_opts, :guards, &Keyword.put(&1, :reruns, {2, 1_000_000}))
      AshAgent.Loop.prepare_messages(messages, guards)
    else
      fail
    end
  end

  defp uphold_rerun_kill(other, _messages, _loop_opts), do: other

  @doc """
  The run's supervision strategy (`Harness.Loop.DeadEnd`): `config :harness, :supervision`
  (`HARNESS_SUPERVISION`), default `:observe`.
  """
  @spec supervision() :: Harness.Loop.DeadEnd.strategy()
  def supervision, do: Application.get_env(:harness, :supervision, :observe)

  # A run that keeps meeting the same failing result, or the same write-scope refusal. The reading is
  # always taken (telemetry); the strategy says what is done with it: `:stop` parks the run for a person
  # before the model call, with the reading's reason as `blocked_reason`.
  defp apply_dead_end({:ok, prepared}, messages) do
    strategy = supervision()

    reading =
      Harness.Loop.DeadEnd.read(messages,
        edits: Harness.Loop.ToolClasses.edit_tools(),
        reads: @loop_read
      )

    verdict = Harness.Loop.DeadEnd.verdict(reading, strategy)

    if reading.repeat >= 3 or reading.refused >= 2 do
      :telemetry.execute(
        [:harness, :loop, :dead_end],
        %{repeat: reading.repeat, refused: reading.refused},
        %{strategy: strategy, stopped: verdict.stop != nil}
      )
    end

    case verdict do
      %{stop: {code, reason}} ->
        {:park, :needs_person, code <> ": " <> reason}

      %{notes: []} ->
        {:ok, prepared}

      %{notes: notes} ->
        {:ok,
         prepared ++
           [ReqLLM.Context.user("<steering>\n- " <> Enum.join(notes, "\n- ") <> "\n</steering>")]}
    end
  end

  # A package guard (`AshAgent.Loop.Guards`) has failed the run: the same call or the same failing
  # rerun, counted over the whole conversation. Under `:stop` supervision that is a dead end a
  # person must look at, so it parks instead: the conversation and the blocked reason survive, a
  # `resume` with a note carries on, and the package's park cap (`max_parks`) still ends a run
  # nobody repairs. Under `:observe` and `:steer` the guard's fail stands.
  @guard_codes ["loop_repeat", "rerun_failing", "no_progress_reading"]

  defp apply_dead_end({:fail, :permanent, code, reason}, _messages) when code in @guard_codes do
    case supervision() do
      :stop ->
        :telemetry.execute([:harness, :loop, :guard_park], %{parked: 1}, %{code: code})

        Logger.info("harness guard: #{code} parks the run under :stop supervision: #{reason}")

        {:park, :needs_person, code <> ": " <> reason}

      _ ->
        {:fail, :permanent, code, reason}
    end
  end

  defp apply_dead_end(fail, _messages), do: fail

  defp add_edit_policy_note({:ok, prepared}, messages, run) do
    if Application.get_env(:harness, :edit_policy, false) do
      case Harness.Loop.EditPolicy.note(messages) do
        nil ->
          {:ok, prepared}

        note ->
          # The note is ephemeral (one call, never recorded on the run), so the
          # append leaves the only trace here: the bench's note-fire count reads
          # these lines from the run log.
          Logger.info("harness edit_policy: appended steering note: " <> note)

          :telemetry.execute([:harness, :loop, :edit_policy], %{notes: 1}, %{})

          # The intent record at the note's decision point
          # (the deterministic rule decided to steer; default OFF).
          Harness.Intent.Record.build(%{
            run_id: run && run.id,
            decision_point: "edit_policy.note",
            mechanism: "edit_policy",
            kind: "effect",
            subject: "edit",
            outcome: "ok"
          })
          |> Harness.Intent.Record.emit()

          {:ok, prepared ++ [ReqLLM.Context.user("<steering>\n- " <> note <> "\n</steering>")]}
      end
    else
      {:ok, prepared}
    end
  end

  # A fail-fast from the package's guards is passed through unchanged: a run
  # that stops before the model call gets no steering note.
  defp add_edit_policy_note(fail, _messages, _run), do: fail

  defp observe_compaction(messages) do
    if Harness.Loop.Compaction.enabled?() do
      opts =
        :harness
        |> Application.get_env(:loop, [])
        |> Keyword.get(:compaction, [])
        |> Keyword.delete(:enabled)

      Harness.Loop.Compaction.observe(messages, opts)
    end

    :ok
  rescue
    _ -> :ok
  end

  # The observation compiler's proposed answers, the EditPolicy note's
  # convention: appended once per run, before the run's first model call —
  # a conversation that already carries tool results has had its early
  # observations, so proposing then would only add noise. The note rides
  # under the same <steering> tags, is logged and counted, and never
  # changes a tool, a guard or an enforcement.
  defp add_observation_note({:ok, prepared}, run) do
    if Application.get_env(:harness, :observation_intent, false) and first_call?(prepared) do
      case Harness.Intent.Observation.propose(run) do
        :none ->
          {:ok, prepared}

        {:ok, note} ->
          Logger.info("harness observation_intent: appended proposed answers")

          :telemetry.execute([:harness, :loop, :observation_intent], %{notes: 1}, %{})

          {:ok, prepared ++ [ReqLLM.Context.user("<steering>\n" <> note <> "\n</steering>")]}
      end
    else
      {:ok, prepared}
    end
  end

  defp add_observation_note(fail, _run), do: fail

  # The remaining tool-call budget notice (Harness.Loop.CallsLeft): only when
  # the run's recorded setting is on, and only to the newest tool result once
  # 20% or fewer of the calls remain. A run started without the recorded
  # setting (including a frozen bench row) is left untouched.
  defp add_calls_left_note({:ok, prepared}, run) do
    if Harness.Loop.CallsLeft.enabled?(run) do
      max = tool_call_limit(run)
      {:ok, Harness.Loop.CallsLeft.annotate(prepared, max, run_tool_calls(run))}
    else
      {:ok, prepared}
    end
  end

  defp add_calls_left_note(fail, _run), do: fail

  # The same accounting ClaimStep uses: the smaller of the run's envelope meter
  # (as granted, and extended) and the pinned agent version's `max_tool_calls`,
  # and what the run and its delegated children have used or hold.
  defp tool_call_limit(run) do
    AshAgent.Delegation.Grant.limit(run, agent_limits(run), "tool_calls")
  end

  defp run_tool_calls(run), do: AshAgent.Delegation.Child.used(run, "tool_calls")

  defp agent_limits(run) do
    limits =
      case Map.get(run, :__metadata__, %{}) do
        %{agent_version: %{limits: limits}} when is_map(limits) ->
          limits

        _ ->
          fetch_agent_limits(run)
      end

    Map.new(limits || %{}, fn {key, value} -> {to_string(key), value} end)
  end

  defp fetch_agent_limits(run) do
    case Map.get(run, :agent_version_id) do
      id when is_binary(id) ->
        case Ash.get(Harness.Execution.AgentVersion, id,
               authorize?: false,
               not_found_error?: false
             ) do
          {:ok, %{limits: limits}} when is_map(limits) -> limits
          _ -> %{}
        end

      _ ->
        %{}
    end
  end

  # The run's first model call: no tool result and no assistant turn yet —
  # any assistant message means a call already happened. Shape mirrors
  # `Harness.Loop.EditPolicy`'s message parsing (ReqLLM messages, atom- or
  # string-keyed).
  defp first_call?(messages) when is_list(messages),
    do: not Enum.any?(messages, &toolish?/1)

  defp first_call?(_), do: false

  defp toolish?(%{role: :tool}), do: true
  defp toolish?(%{role: :assistant}), do: true
  defp toolish?(%{"role" => role}) when role in ["tool", "assistant"], do: true
  defp toolish?(_), do: false

  # The guarded transport, unless config names another `stream_text/3` module
  # (the mission route tests script the model this way).
  defp req_llm do
    Application.get_env(:harness, __MODULE__, [])
    |> Keyword.get(:req_llm, Harness.AI.GuardedReqLLM)
  end

  defp config do
    app = Application.get_env(:harness, __MODULE__, [])

    case Keyword.get(app, :model) do
      nil ->
        {:error, :model_not_configured}

      model ->
        {:ok, model, Keyword.get(app, :req_llm_opts, [])}
    end
  end
end
