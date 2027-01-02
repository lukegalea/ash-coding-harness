defmodule Harness.Mission.Evidence do
  @moduledoc """
  A mission run's code checks as evidence beyond the run: what the
  done-condition read, stamped with what the harness knows about where the
  checks ran, recorded as a row (`Harness.Execution.Evidence`), and read back for an evidence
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

  A `Harness.Execution.Evidence` row, written synchronously each time the
  done-condition gathers evidence: the run and its mission, its tree and the
  stamped checks. The newest row of a run is what it was decided on, and a
  reader can point at the row by its id (`latest/1`). A post-limit row (every
  check stamped `"source" => "post_limit"`, written after a run parks on its
  tool-call limit) is not a deciding row: `latest/1` never returns one, and
  `post_limit/1` / `post_limit_rows/1` are the separate reader for them.

  ## The read (`decided_runs/2`)

  The runs function an evidence producer calls
  (`use AshAcceptance.MissionEvidence, runs: {Harness.Mission.Evidence, :decided_runs, []}`):
  every finished run of a mission with goal item `mission` that has a recorded
  verdict and an evidence row, as `%{run: AgentRun.t(), verdict: ..., decided_at: ...}`.
  `decided_at` is when the evidence it was decided on was gathered.
  """

  require Ash.Query

  alias AshAcceptance.AgentRun
  alias Harness.Execution.{Evidence, Mission, Run}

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
  `checks` as an `AshAcceptance.AgentRun` carries them: the package's check kinds
  are `compile`, `test` and `probe`, so a sandbox check record (`kind: "sandbox"`,
  `Harness.Mission.Sandbox`) is given to it as a `probe` — its criterion reads it
  by id, and its `evidence` and `sandbox` fields are kept. The recorded evidence
  row (`record/3`) keeps the true kind, so a landing still matches the sandbox
  check against what it tested.
  """
  @spec agent_run_checks([map()]) :: [map()]
  def agent_run_checks(checks) do
    Enum.map(checks, fn
      %{"kind" => "sandbox"} = check ->
        check |> Map.put("kind", "probe") |> hide_output()

      check ->
        hide_output(check)
    end)
  end

  # Hidden checks are judged by exit status only; their output and command stay in the
  # evidence row but must not reach the acceptance reasons or judge evidence shown to the
  # agent. The id fallback covers rows recorded before the "hidden" flag existed.
  defp hide_output(%{"hidden" => true} = check), do: drop_hidden_fields(check)
  defp hide_output(%{"id" => "ticket-check"} = check), do: drop_hidden_fields(check)
  defp hide_output(check), do: check

  defp drop_hidden_fields(check), do: check |> Map.delete("output") |> Map.delete("command")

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
    attrs = %{run_id: run.id, mission_id: run.mission_id, checks: checks, tree: tree}

    case Ash.create(Evidence, attrs, action: :record, authorize?: false) do
      {:ok, _row} -> :ok
      {:error, error} -> {:error, Exception.message(error)}
    end
  end

  @doc """
  The newest deciding evidence row of `run_id`, or nil when none was recorded.
  A post-limit row is never returned here; use `post_limit/1` for those.
  """
  @spec latest(String.t()) :: Evidence.t() | nil
  def latest(run_id) do
    case rows(run_id) do
      {:ok, rows} -> Enum.find(rows, &(not post_limit_row?(&1)))
      _ -> nil
    end
  end

  @doc "The newest post-limit evidence row of `run_id`, or nil when none exists."
  @spec post_limit(String.t()) :: Evidence.t() | nil
  def post_limit(run_id) do
    case post_limit_rows(run_id) do
      {:ok, [row | _]} -> row
      _ -> nil
    end
  end

  @doc "The post-limit rows of `run_id`, newest first, or the read error."
  @spec post_limit_rows(String.t()) :: {:ok, [Evidence.t()]} | {:error, term()}
  def post_limit_rows(run_id) do
    case rows(run_id) do
      {:ok, rows} -> {:ok, Enum.filter(rows, &post_limit_row?/1)}
      error -> error
    end
  end

  defp rows(run_id) do
    Evidence
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(recorded_at: :desc)
    |> Ash.read(authorize?: false)
  end

  defp post_limit_row?(%{checks: checks}) when is_list(checks) and checks != [] do
    Enum.all?(checks, &(&1["source"] == "post_limit"))
  end

  defp post_limit_row?(_row), do: false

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
    with %{checks: checks, tree: tree, recorded_at: at} <- latest(run.id),
         {:ok, agent_run} <-
           AgentRun.new(%{
             "id" => run.id,
             "agent" => run.agent_key,
             "version" => run.agent_version_id,
             "status" => to_string(run.status),
             "tree" => tree,
             "checks" => agent_run_checks(checks)
           }),
         verdict when is_binary(verdict) <- run.verdict["verdict"] do
      %{run: agent_run, verdict: verdict, decided_at: at}
    else
      _ -> nil
    end
  end
end
