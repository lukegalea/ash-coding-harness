defmodule Harness.Mission.Evidence do
  @moduledoc """
  A mission run's code checks as evidence beyond the run: what the
  done-condition read, stamped with what the harness knows about where the
  checks ran, recorded on the run's trace, and read back for an evidence
  producer (`AshAcceptance.MissionEvidence`).

  ## The stamp (`stamp/3`)

  Each check gets the attestation fields the harness can state truthfully
  (`AshAcceptance.AgentRun.Attestation`):

    * `environment`: the harness's environment class, one of the journey
      classes `test`, `staging`, `operated` (`AshJourneys.Manifest.environments/0`),
      from `config :harness, :environment_class` (`HARNESS_ENVIRONMENT_CLASS`),
      default `"test"`. A mission run's checks run in a worktree, not in a
      deployment, so `test` is the class for the bench and for local runs alike.

  It never sets `ci`. The done-condition runs its checks in the run's own
  worktree, not in a CI job, so a harness check is never attested to a release,
  and an evidence producer never counts it. That is the rule, not a gap:
  compliance evidence comes from the CI job that builds the release.

  The tree the checks ran on (`tree/2`) is the worktree's HEAD tree **only when
  the worktree had no uncommitted change**. A check over uncommitted edits ran
  on code no tree SHA names, so the run records no tree, and nothing could ever
  attest it.

  ## The record (`record/3`)

  A `mission.evidence` span on the run's trace (`Harness.Telemetry.Span`),
  written synchronously each time the done-condition gathers evidence: the run,
  its tree and the stamped checks. The latest one is what the run was decided
  on.

  ## The read (`decided_runs/2`)

  The runs function an evidence producer calls
  (`use AshAcceptance.MissionEvidence, runs: {Harness.Mission.Evidence, :decided_runs, []}`):
  every finished run of a mission with goal item `mission` that has a recorded
  verdict and an evidence span, as `%{run: AgentRun.t(), verdict: ..., decided_at: ...}`.
  `decided_at` is when the evidence it was decided on was gathered.
  """

  require Ash.Query

  alias AshAcceptance.AgentRun
  alias Harness.Execution.{Mission, Run}
  alias Harness.Telemetry.Span

  @span "mission.evidence"
  @finished [:completed, :failed, :cancelled]

  @environments Enum.map(AshJourneys.Manifest.environments(), &Atom.to_string/1)

  @doc "The harness's environment class (see the moduledoc). Refuses a class outside the vocabulary."
  @spec environment_class() :: String.t()
  def environment_class,
    do: class!(Application.get_env(:harness, :environment_class, "test"))

  @doc "`class` as text when it is one of the journey environment classes; raises otherwise."
  @spec class!(String.t() | atom()) :: String.t()
  def class!(class) do
    class = to_string(class)

    if class in @environments,
      do: class,
      else:
        raise(
          ArgumentError,
          "environment class #{inspect(class)} is not one of #{Enum.join(@environments, ", ")}"
        )
  end

  @doc "`checks` stamped with the environment class (see the moduledoc)."
  @spec stamp([map()]) :: [map()]
  def stamp(checks), do: Enum.map(checks, &Map.put(&1, "environment", environment_class()))

  @doc """
  The tree the checks ran on: `tree` (the worktree's HEAD) when `clean?`, else
  `nil`: uncommitted edits are code no tree SHA names.
  """
  @spec tree(map() | nil, boolean()) :: map() | nil
  def tree(tree, true), do: tree
  def tree(_tree, false), do: nil

  @doc "Record the evidence of `run` (see the moduledoc). `:ok` or `{:error, message}`."
  @spec record(Ash.Resource.record(), [map()], map() | nil) :: :ok | {:error, String.t()}
  def record(run, checks, tree) do
    now = System.os_time(:microsecond)

    attrs = %{
      trace_id: Harness.Telemetry.trace_id(run),
      span_id: :crypto.strong_rand_bytes(8) |> Base.encode16(case: :lower),
      name: @span,
      kind: :internal,
      start_us: now,
      end_us: now,
      status: :ok,
      attributes: %{"run_id" => run.id, "tree" => tree, "checks" => checks}
    }

    case Ash.create(Span, attrs, action: :record, authorize?: false) do
      {:ok, _span} -> :ok
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  @doc "The decided runs of the mission with goal item `mission` (see the moduledoc)."
  @spec decided_runs(String.t(), keyword()) :: {:ok, [map()]} | {:error, term()}
  def decided_runs(mission, _config) do
    with {:ok, missions} <-
           Mission |> Ash.Query.filter(goal_item == ^mission) |> Ash.read(authorize?: false),
         ids = Enum.map(missions, & &1.id),
         {:ok, runs} <-
           Run
           |> Ash.Query.filter(
             mission_id in ^ids and status in ^@finished and not is_nil(verdict)
           )
           |> Ash.read(authorize?: false) do
      {:ok, for(run <- runs, entry = entry(run), do: entry)}
    end
  end

  defp entry(run) do
    with %{attributes: attrs, end_us: at} <- latest_span(run),
         {:ok, agent_run} <-
           AgentRun.new(%{
             "id" => run.id,
             "agent" => run.agent_key,
             "version" => run.agent_version_id,
             "status" => to_string(run.status),
             "tree" => attrs["tree"],
             "checks" => attrs["checks"] || []
           }),
         verdict when is_binary(verdict) <- run.verdict["verdict"] do
      %{run: agent_run, verdict: verdict, decided_at: DateTime.from_unix!(at, :microsecond)}
    else
      _ -> nil
    end
  end

  defp latest_span(run) do
    trace = Harness.Telemetry.trace_id(run)

    Span
    |> Ash.Query.filter(trace_id == ^trace and name == ^@span)
    |> Ash.Query.sort(end_us: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, span} -> span
      _ -> nil
    end
  end
end
