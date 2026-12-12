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

  @profile "default"
  @context_window 262_144

  # This host's tool names, for the package's loop guards (`AshAgent.Loop.Guards`
  # names the defaults: edit, write, test, run_tests, read, grep, glob, list_files).
  # `failed?` is `Harness.Loop.ResultShape`'s: the journal wraps results as
  # `{"value": "<json string>"}`, which the package's default does not read.
  @loop_tools [
    edit: ~w(ash_edit),
    read:
      ~w(repo_file_read_file repo_file_list_files ash_describe ash_search ash_context ash_validate
         ash_can ash_forbidden ash_rules ash_transitions ash_processes ash_process_instance
         ash_decisions memory_search handle_peek handle_grep trace_query trace_summary)
  ]

  @impl true
  def loop_options(version, _run, caller) do
    case config() do
      {:ok, model, req_llm_opts} ->
        if version.model_profile != @profile do
          {:error, {:unknown_model_profile, version.model_profile}}
        else
          {:ok,
           [
             model: model,
             req_llm: req_llm(),
             req_llm_opts: Keyword.put(req_llm_opts, :caller, caller)
           ]}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def around_step(run, fun), do: Harness.Memory.CompletionHook.around_step(run, fun)

  # Loop discipline is the package's (`AshAgent.Loop`): it folds a long conversation,
  # steers away from loops and stalls, and fails a run that cannot make progress, all
  # before the model call. This host names its tools and the model's window.
  # Compaction's log-only observation runs here too — the one point that sees
  # the exact conversation the model is about to get — flag-gated and
  # best-effort: a failure in the observer never changes the messages.
  @impl true
  def prepare_messages(run, messages) do
    # Compaction's writer (rollout stage three, `compaction: [writer: true]`):
    # summarise once, read the accepted summary back, and hand the model the
    # projected view. Flag off means the conversation is returned untouched.
    messages = Harness.Loop.CompactionWriter.write(run, messages)
    observe_compaction(messages)

    AshAgent.Loop.prepare_messages(messages,
      context_window:
        Application.get_env(:harness, :loop, [])[:context_window] || @context_window,
      guards: [tools: @loop_tools, failed?: &Harness.Loop.ResultShape.failed?/2]
    )
  end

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
