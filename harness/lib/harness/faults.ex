defmodule Harness.Faults do
  @moduledoc """
  Named, deterministic kill points for the chaos suite (`test/chaos`, layer (d) of
  `docs/design/test-suite/chaos.md`).

  A kill point is a *code location*, never a timer: arming one attaches a telemetry handler to
  the event the location emits, and the handler stops the BEAM the first time the location is
  reached (`:erlang.halt/2` without flushing, which is what a `kill -9`, an OOM kill and the
  bench's one-shot scripts' `System.halt/1` look like to the database: connections drop, no
  `terminate/2` runs, no transaction is committed that was not already). Nothing is armed unless
  a test arms it, in a child BEAM; an unarmed point costs one `:telemetry` ETS lookup.

  The points, in the order a 3-call tool turn meets them:

    * `:after_model_chunk` - the model has streamed a chunk and the stepper has consumed it.
      Run `running`, lease held, nothing of the turn journaled. (Emitted by whatever stands in
      for the model transport: `point/2` below.)
    * `:after_record_step_before_enqueue` - the model's answer is journaled (the assistant step
      is committed, the run is still `running` on its lease) and the transaction that records
      the turn's invocations is open, about to insert the first invocation's `:execute` job.
      That transaction never commits: the journal holds a turn nobody requested the tools of.
    * `:mid_execute` - an invocation is claimed (`executing`, lease held) and its tool has not
      run. The tool call's effect is neither done nor recorded.
    * `:after_invocation_commit_before_wake` - an invocation's final state is committed and
      `Harness.Execution.WakeAfterCommit` has not enqueued the run's wake-up (its notify hook
      emits this point itself).
    * `:inside_scheduler_job` - a trigger's scheduler job (`Harness.Execution.Run.AshOban.
      Scheduler.Step` and its siblings) has been fetched and is `executing`: the exact state
      a bench draw's BEAM was stopped in (docs/design/parked-runs.md).
    * `:after_tool_result_before_settlement` - a tool call whose invocation was already
      declared `outcome_unknown` has come back from the daemon with its result in hand, and
      the late settlement (`Harness.ToolCall.Actions.complete_invocation` through the vendor's
      `complete_external`) has not committed. Stopped here, the effect ran and the row says
      unknown: the successor must settle it the way the sweep and a person do (the vendor's
      `complete_external` is a callback on a final row, so the double arrival is harmless).
    * `:after_mission_verdict` - a mission run's final step has evaluated its done-condition
      (`Harness.Mission.DoneCondition.check/4`) and the verdict is in hand; the run's terminal
      write with that verdict has not committed. Stopped here, the mission's work and its
      evidence row exist and the run is still `running` on its lease: the successor must
      re-evaluate and land the same verdict once.

  `arm/2` is called inside the child BEAM (`:peer.call/4`); `action:` is `:halt` (the default)
  or `{:send, pid}` for the module's own tests, which prove each point fires at its location
  without killing the test VM. `:inside_scheduler_job` also takes `workers:` (`oban_jobs.worker`
  names; default every trigger scheduler of `Harness.Domain`) to stop only inside a given sweep.
  """

  @points [
    :after_model_chunk,
    :after_record_step_before_enqueue,
    :mid_execute,
    :after_invocation_commit_before_wake,
    :inside_scheduler_job,
    :after_tool_result_before_settlement,
    :after_mission_verdict
  ]

  @doc "Every named kill point."
  @spec points() :: [atom()]
  def points, do: @points

  @doc """
  Marks that execution has reached the code location `name`. Emits `[:harness, :fault, name]`;
  does nothing when no handler is armed.
  """
  @spec point(atom(), map()) :: :ok
  def point(name, meta \\ %{}) when name in @points do
    :telemetry.execute([:harness, :fault, name], %{}, meta)
  end

  @doc """
  Arms kill point `name`: the `nth` time (default 1) execution reaches it the action runs, once.
  Returns `:ok`; arming a point that is already armed replaces its handler.
  """
  @spec arm(atom(), keyword()) :: :ok
  def arm(name, opts \\ []) when name in @points do
    disarm(name)
    action = Keyword.get(opts, :action, :halt)

    for {event, id_suffix} <- events(name) do
      :ok =
        :telemetry.attach(
          handler_id(name, id_suffix),
          event,
          &__MODULE__.handle/4,
          %{
            point: name,
            action: action,
            workers: opts[:workers],
            nth: Keyword.get(opts, :nth, 1),
            count: :atomics.new(1, [])
          }
        )
    end

    :ok
  end

  @doc "Detaches every handler of kill point `name`."
  @spec disarm(atom()) :: :ok
  def disarm(name) when name in @points do
    for {_event, id_suffix} <- events(name), do: :telemetry.detach(handler_id(name, id_suffix))
    :ok
  end

  # The events each point listens on. The first four points are reached by events the engine
  # already emits; only `:after_model_chunk` and `:after_invocation_commit_before_wake` are
  # emitted by `point/2` from the location itself.
  defp events(:after_model_chunk), do: [{[:harness, :fault, :after_model_chunk], :point}]

  defp events(:after_invocation_commit_before_wake),
    do: [{[:harness, :fault, :after_invocation_commit_before_wake], :point}]

  defp events(:after_tool_result_before_settlement),
    do: [{[:harness, :fault, :after_tool_result_before_settlement], :point}]

  defp events(:after_mission_verdict), do: [{[:harness, :fault, :after_mission_verdict], :point}]

  defp events(:mid_execute), do: [{[:ash_agent, :invocation, :execute, :start], :span}]

  defp events(:inside_scheduler_job), do: [{[:oban, :job, :start], :job}]

  defp events(:after_record_step_before_enqueue) do
    [
      # Within a step (the stepper's span runs in the process that writes the step), the
      # first insert of an `:execute` job is made by the transaction that records the turn's
      # invocations (`EnqueueExecute`, inside the `record_step` write).
      {[:ash_agent, :run, :step, :start], :step_start},
      {[:ash_agent, :run, :step, :stop], :step_stop},
      {[:oban, :engine, :insert_job, :start], :insert}
    ]
  end

  defp handler_id(name, suffix), do: {__MODULE__, name, suffix}

  @in_step :harness_faults_in_step

  @doc false
  def handle([:ash_agent, :run, :step, :start], _m, _meta, %{
        point: :after_record_step_before_enqueue
      }) do
    Process.put(@in_step, true)
    :ok
  end

  def handle([:ash_agent, :run, :step, :stop], _m, _meta, %{
        point: :after_record_step_before_enqueue
      }) do
    Process.delete(@in_step)
    :ok
  end

  def handle(
        [:oban, :engine, :insert_job, :start],
        _m,
        meta,
        %{point: :after_record_step_before_enqueue} = config
      ) do
    if Process.get(@in_step) && worker(meta.changeset) == execute_worker(), do: fire(config, meta)
    :ok
  end

  def handle([:oban, :job, :start], _m, %{job: job}, %{point: :inside_scheduler_job} = config) do
    if job.worker in (config.workers || scheduler_workers()),
      do: fire(config, %{worker: job.worker, job_id: job.id})

    :ok
  end

  def handle(_event, _m, meta, config), do: fire(config, meta)

  # On the `nth` arrival only, so once per arming; `:halt` never returns.
  defp fire(%{count: count, nth: nth, action: action, point: point}, meta) do
    if :atomics.add_get(count, 1, 1) == nth do
      case action do
        :halt -> :erlang.halt(137, flush: false)
        {:send, pid} -> send(pid, {:fault, point, meta})
      end
    end

    :ok
  end

  defp worker(changeset), do: Ecto.Changeset.get_field(changeset, :worker)

  defp execute_worker,
    do: Oban.Worker.to_string(Harness.Execution.Invocation.AshOban.Worker.Execute)

  # `oban_jobs.worker` of every trigger scheduler the harness domain defines (read from the
  # AshOban triggers, the same list `Harness.Oban.SchedulerRescue` watches).
  defp scheduler_workers do
    :persistent_term.get({__MODULE__, :scheduler_workers}, nil) ||
      (
        workers = Harness.Oban.SchedulerRescue.scheduler_workers([Harness.Domain])
        :persistent_term.put({__MODULE__, :scheduler_workers}, workers)
        workers
      )
  end
end
