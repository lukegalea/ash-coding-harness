defmodule Harness.Application do
  @moduledoc """
  The self-hosted Ash coding harness.

  Ash (Repo) for the data plane, Oban for the job plane the `AshAgent.Run`
  and `AshAgent.Invocation` fragments ride on, and Finch for the model
  client (`ReqLLM`). The model serves may live off-machine
  ); only the harness process runs here.
  """
  use Application

  require Logger

  @impl true
  def start(_type, _args) do
    # The host callback modules are referenced from resource config as bare
    # atoms, so nothing ever loads them; the vendor checks them with a raw
    # function_exported?/3 (no ensure_loaded) and a module that has not been
    # loaded reads as "not implemented". Load them before the workers start.
    # UTC is the same trap one level down: DateTime.compare/convert applies
    # functions on the time-zone module and it is not loaded until something
    # happens to reference it statically.
    for mod <- [Harness.Execution.Identity, UTC] do
      Code.ensure_loaded(mod)
    end

    # Probe the host's child process-view isolation once at start: the result is
    # cached and reported on every run's status (`Harness.Execution.ChildEnv.isolation/0`).
    Harness.Execution.ChildEnv.probe()

    # Harness.Repo must start first: Oban's peer/notifier/stager resolve and
    # query the repo during their own startup (`{:continue, :start}`); with
    # Oban ahead they race the Repo supervisor and crash on an unregistered
    # repo handle.
    children = [
      Harness.Repo,
      # Owns the landing lock table: a landing must never run inside a rescue
      # built for a table its own process owned (landing re-test, fault 3).
      Harness.ToolCall.LandingLock,
      # Runs the post-limit ExUnit evidence pass after a claim parks a run.
      {Task.Supervisor, name: Harness.Mission.PostLimit.TaskSupervisor},
      # Runs the bounded promotion judge seam recording off the caller's link.
      {Task.Supervisor, name: Harness.Promotion.Judged.TaskSupervisor},
      # Owns the judge-run table: which run a judge call belongs to.
      Harness.Mission.Judge.Runs,
      # Writes the judge's model-call journal rows off the judge's timeout.
      {Task.Supervisor, name: Harness.Exemplar.Judge.TaskSupervisor},
      # The bus run events are published on (`Harness.Events`).
      {Phoenix.PubSub, name: Harness.PubSub},
      # The telemetry spine: the batching span writer
      # starts right after the Repo, before anything that emits; the
      # handlers are attached below once the tree is up.
      Harness.Telemetry.Writer,
      # The behavioural fingerprint of the configured models; off in
      # tests and when the provider is not the local serve.
      Harness.Model.Fingerprint,
      # Per-run loop state for the pre-model seam (slice 3.2): guard verdicts
      # and project rules, read at the step boundary.
      Harness.Loop.Verdicts,
      # Per-path edit serialization and the run's applied-edit records
      # : sibling edits of one file run one at a time.
      Harness.Edit.PathLedger,
      {Finch, name: Harness.Finch},
      # One domain holds all the harness resources (Harness.Domain); the
      # queues are configured directly above.
      # AshOban's require?: true contract holds: every trigger has its queue
      # registered, while the production lint test proves the ShadowRun replay
      # queue is unused and Harness.Oban.Config drops the reading and purge
      # sweep crons.
      {Oban, Harness.Oban.Config.build([Harness.Domain], Application.get_env(:harness, :oban))},
      # Fails parked runs past their deadline (the vendor enforces the
      # deadline only at claim; a `waiting` run is never claimed).
      Harness.Execution.DeadlineReaper,
      # The Routine engine (#180 stage 2): starts due cycles through the
      # normal define-and-approve path; holds itself when a cycle parks.
      Harness.Mission.Routines,
      # The per-workspace daemon pool (P3): one ash_agent.serve daemon per
      # workspace worktree on a registry port; the durable mirror is
      # Harness.Mission.DaemonRegistry.
      Harness.Daemons.Pool,
      # The A2A peer surface: an agent card and an RPC endpoint on
      # HARNESS_MESH_PORT; without the port it starts as a no-op worker, so a
      # harness that is not part of a mesh exposes nothing.
      Harness.Mesh.Surface
    ]

    with {:ok, pid} <- Supervisor.start_link(children, strategy: :one_for_one) do
      Harness.Telemetry.attach()

      # The promotion slot's boot seed (idempotent, cheap, never raising):
      # the slot `mission.judge.admission` and — when the judge is
      # configured — the judge as its initial resident. Off the supervision
      # tree on purpose: a seed problem logs and waits for the next boot.
      Task.start(fn ->
        case Harness.Promotion.Seed.ensure() do
          :ok -> :ok
          {:error, reason} -> Logger.warning("promotion seed: #{inspect(reason)}")
        end
      end)

      {:ok, pid}
    end
  end
end
