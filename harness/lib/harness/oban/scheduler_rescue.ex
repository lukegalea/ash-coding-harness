defmodule Harness.Oban.SchedulerRescue do
  @moduledoc """
  Cancels trigger-scheduler jobs that were orphaned `executing`, so the sweep they gate runs
  again.

  Each `AshOban` trigger with a `scheduler_cron` is swept by a scheduler job that is
  `unique: [period: :infinity, states: :incomplete]`: while one is `executing`, the cron
  tick's insert of the next is refused. Normally a sweep takes a few milliseconds. But a
  BEAM that stops hard while one is `executing` (`System.halt/1`, which the bench's one-shot
  scripts end with, a kill, a container restart) leaves its row `executing` for good: nothing
  in a plain Oban config (no `Lifeline`) ever moves it, and **that trigger is never swept
  again, by any later BEAM that shares the database**.

  That is how a bench draw lost its `:step` sweep: a one-shot script's BEAM halted 40 ms
  after a cron tick started the `:step` and `:reconcile` schedulers, both rows stayed
  `executing` from then on, and every run whose wake-up was lost
  (`Harness.Execution.WakeAfterCommit`) waited for its 45-minute deadline instead of one
  minute. The `:execute` scheduler had been orphaned the same way days earlier.

  Oban's own `Lifeline` rescues by age alone and cannot be aimed at one class of job; a short
  `rescue_after` on it would also re-offer every legitimately long step (a local 27B turn
  runs up to 30 minutes), a long one leaves a gated sweep dead for as long. This plugin aims
  at exactly the jobs whose duplicate-suppression is the hazard: those of the schedulers of
  `:domains` (read from the AshOban triggers, not guessed from a module name), which never
  legitimately run for minutes.

  Options: `:domains` (required; the Ash domains whose triggers' schedulers are watched),
  `:rescue_after` (an `Oban.Period`; default 5 minutes: a scheduler job is one query and a
  few inserts), `:interval` (default 1 minute). Only the Oban leader rescues. Each rescue is
  logged with the job ids (`oban_jobs` keeps the row, cancelled, with its original
  `attempted_at`), and reported as `[:oban, :plugin, :stop]` metadata `:cancelled_jobs`.
  """

  @behaviour Oban.Plugin

  use GenServer

  import Ecto.Query, only: [from: 2]

  alias Oban.{Job, Peer, Period, Plugin, Repo, Validation}
  alias __MODULE__, as: State

  require Logger

  @type option ::
          Plugin.option()
          | {:domains, [module()]}
          | {:interval, Period.t()}
          | {:rescue_after, Period.t()}

  defstruct [
    :conf,
    :timer,
    :workers,
    domains: [],
    interval: :timer.minutes(1),
    rescue_after: :timer.minutes(5)
  ]

  @doc false
  @spec child_spec(Keyword.t()) :: Supervisor.child_spec()
  def child_spec(opts), do: super(opts)

  @impl Plugin
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts) do
    {name, opts} = Keyword.pop(opts, :name)

    state = struct!(State, opts)

    state = %{
      state
      | interval: Period.to_milliseconds(state.interval),
        rescue_after: Period.to_milliseconds(state.rescue_after),
        workers: scheduler_workers(state.domains)
    }

    GenServer.start_link(__MODULE__, state, name: name)
  end

  @impl Plugin
  def validate(opts) do
    Validation.validate_schema(opts,
      conf: :any,
      name: :any,
      domains: {:list, :atom},
      interval: :period,
      rescue_after: :period
    )
  end

  @impl Plugin
  def format_logger_output(_conf, meta) do
    for {key, val} <- meta, key == :cancelled_jobs, into: %{}, do: {key, Enum.map(val, & &1.id)}
  end

  @doc """
  The `oban_jobs.worker` names of the schedulers the AshOban triggers of `domains` define.
  """
  @spec scheduler_workers([module()]) :: [String.t()]
  def scheduler_workers(domains) do
    for domain <- domains,
        resource <- Ash.Domain.Info.resources(domain),
        %{scheduler: scheduler} <- AshOban.Info.oban_triggers_and_scheduled_actions(resource),
        is_atom(scheduler) and not is_nil(scheduler),
        uniq: true do
      Oban.Worker.to_string(scheduler)
    end
  end

  @doc """
  Cancels the `workers` jobs that have been `executing` since before `now - rescue_after`
  (milliseconds) and returns them (`id`, `worker`, `attempted_at`).
  """
  @spec rescue_orphans(Oban.Config.t(), [String.t()], pos_integer(), DateTime.t()) :: [map()]
  def rescue_orphans(conf, workers, rescue_after, now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -rescue_after, :millisecond)

    orphans =
      Repo.all(
        conf,
        from(j in Job,
          where: j.state == "executing" and j.worker in ^workers and j.attempted_at < ^cutoff,
          select: map(j, [:id, :worker, :attempted_at])
        )
      )

    case orphans do
      [] ->
        []

      _ ->
        ids = Enum.map(orphans, & &1.id)
        {:ok, _count} = Oban.cancel_all_jobs(conf.name, from(j in Job, where: j.id in ^ids))

        Logger.warning(
          "oban: cancelled #{length(orphans)} orphaned scheduler job(s) that had been executing " <>
            "for over #{div(rescue_after, 1_000)} s: " <>
            Enum.map_join(orphans, ", ", &"#{&1.id} #{&1.worker} since #{&1.attempted_at}")
        )

        orphans
    end
  end

  @impl GenServer
  def init(state) do
    :telemetry.execute([:oban, :plugin, :init], %{}, %{conf: state.conf, plugin: __MODULE__})

    {:ok, schedule(state)}
  end

  @impl GenServer
  def terminate(_reason, %State{timer: timer}) do
    if is_reference(timer), do: Process.cancel_timer(timer)

    :ok
  end

  @impl GenServer
  def handle_info(:rescue, %State{} = state) do
    meta = %{conf: state.conf, plugin: __MODULE__}

    :telemetry.span([:oban, :plugin], meta, fn ->
      if Peer.leader?(state.conf) do
        {:ok,
         Map.put(
           meta,
           :cancelled_jobs,
           rescue_orphans(state.conf, state.workers, state.rescue_after)
         )}
      else
        {:ok, Map.put(meta, :cancelled_jobs, [])}
      end
    end)

    {:noreply, schedule(state)}
  end

  def handle_info(message, state) do
    Logger.warning(
      [
        message: "Received unexpected message: #{inspect(message)}",
        source: :oban,
        module: __MODULE__
      ],
      domain: [:oban]
    )

    {:noreply, state}
  end

  defp schedule(state), do: %{state | timer: Process.send_after(self(), :rescue, state.interval)}
end
