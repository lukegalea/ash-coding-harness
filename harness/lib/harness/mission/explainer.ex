defmodule Harness.Mission.Explainer do
  @moduledoc """
  The harness's provenance explainer (`AshProvenance.AgentRun.explain/3`):
  where a value came from, as plain data — the run that produced it, the
  mission it worked under, the verdict its done-condition reached and the
  evidence that verdict rests on.

  `run_map/1` builds the package's plain run map from the harness's own rows
  (the run, its goal-bound mission, the `mission.evidence` spans on its
  trace); `explain/4` addresses the subject and walks it.

  ## Where each field comes from

    * `at` — the run's decision time: the latest `mission.evidence` span's
      end, which is when the evidence it was decided on was gathered. A run
      with no evidence span has no recorded run time, so `at` is nil: the run
      fragment itself records no timestamp to fall back on.
    * `execution_context` — the harness's environment class
      (`Harness.Mission.Evidence.environment_class/0`), the same stamp the
      done-condition puts on every check.
    * `mission.goal_version` — the mission fragment's `goal_version` column,
      written when the mission is defined from the catalogue item; nothing
      else persists a version, so this is the one answer.
    * `mission.approval_digest` — the mission fragment's `approval_digest`
      column, bound by the `approve` action
      (`AshAgent.Mission.Approval.digest/1`).
    * `approved_by` — the person label from the fragment's `approved_by`
      principal map (its `"id"`). The package wants a display label, never an
      identifier; here the label *is* the principal id, the one-person shop's
      only person.
    * `evidence` — every `mission.evidence` span on the run's trace, as an
      `AshProvenance.EntityRef` with resource `"mission_evidence"`. A run
      with no spans has `evidence: []`: the verdict rests on nothing
      recorded, which is an answer, not a gap.

  ## The subject address

  The base is `config :harness, :provenance_base` (`HARNESS_PROVENANCE_BASE`
  in `config/runtime.exs`). The default is `http://harness.local`: the
  package accepts only an absolute http(s) URI as a base (no trailing slash,
  query or fragment), so the `urn:harness` scheme a URN suggests is refused
  by `AshProvenance.Address` and cannot be the default.

  The subject's `type` must be the package's address type token
  (`^[a-z][a-z0-9_]*$`): a lowercase resource token such as `"answer"`, not
  a module name.
  """

  require Ash.Query

  alias AshProvenance.{Address, EntityRef}
  alias Harness.Execution.{Mission, Run}
  alias Harness.Telemetry.Span

  @default_base "http://harness.local"
  @span "mission.evidence"

  @doc """
  The plain run map the package's `AshProvenance.AgentRun.explain/3` reads
  (see the moduledoc). `mission` is nil for a run with no mission — the
  package then gives no plan and no gap: nothing was promised, so nothing is
  missing.
  """
  @spec run_map(String.t()) :: {:ok, map()} | {:error, term()}
  def run_map(run_id) when is_binary(run_id) do
    with {:ok, run} <- Ash.get(Run, run_id, authorize?: false, not_found_error?: false),
         mission when is_map(mission) or is_nil(mission) <- mission(run.mission_id),
         {:ok, evidence} <- evidence(run) do
      {:ok,
       %{
         id: run.id,
         agent: run.agent_key,
         at: decided_at(run),
         execution_context: execution_context(),
         mission: mission_map(mission),
         approved_by: approver(mission),
         verdict: run.verdict,
         evidence: evidence
       }}
    else
      {:error, reason} -> {:error, reason}
      nil -> {:error, :run_not_found}
      other -> {:error, {:invalid, other}}
    end
  end

  @doc """
  Explains `subject_type`/`subject_id` as a value the run `run_id` produced
  (see the moduledoc for the address contract). Options pass through to
  `AshProvenance.AgentRun.explain/3`; its errors pass through too.
  """
  @spec explain(String.t(), String.t(), String.t(), keyword()) ::
          {:ok, AshProvenance.Explanation.t()} | {:error, term()}
  def explain(subject_type, subject_id, run_id, opts \\ []) do
    base = Application.get_env(:harness, :provenance_base, @default_base)

    with {:ok, subject} <- Address.new(base: base, type: subject_type, id: subject_id),
         {:ok, run} <- run_map(run_id) do
      AshProvenance.AgentRun.explain(subject, run, opts)
    end
  end

  # The harness's environment class as an atom, the vocabulary the journeys
  # manifest defines and `Evidence.class!/1` validates. `class!/1` refuses a
  # class outside the vocabulary by raising, and an unresolvable atom would
  # too, so both land in the same nil: an environment that cannot be named is
  # not recorded, not an answer.
  @spec execution_context() :: atom() | nil
  defp execution_context do
    String.to_existing_atom(Harness.Mission.Evidence.environment_class())
  rescue
    ArgumentError -> nil
  end

  defp mission(nil), do: nil

  defp mission(mission_id) do
    case Ash.get(Mission, mission_id, authorize?: false, not_found_error?: false) do
      {:ok, mission} -> mission
      _ -> nil
    end
  end

  defp mission_map(nil), do: nil

  defp mission_map(mission) do
    %{
      goal_item: mission.goal_item,
      goal_version: mission.goal_version,
      approval_digest: mission.approval_digest
    }
  end

  # The approver's display label: the principal id of the person recorded on
  # the mission (`approved_by`, the approval's canonical principal map).
  defp approver(mission)
  defp approver(nil), do: nil

  defp approver(mission) do
    case Map.get(mission.approved_by || %{}, "id") do
      id when is_binary(id) -> id
      _ -> nil
    end
  end

  # The run's decision time: when the evidence it was decided on was gathered
  # (the latest `mission.evidence` span's end), nil when none was recorded.
  defp decided_at(run) do
    trace = Harness.Telemetry.trace_id(run)

    Span
    |> Ash.Query.filter(trace_id == ^trace and name == ^@span)
    |> Ash.Query.sort(end_us: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one(authorize?: false)
    |> case do
      {:ok, %{end_us: end_us}} when is_integer(end_us) ->
        DateTime.from_unix!(end_us, :microsecond)

      _ ->
        nil
    end
  end

  # Every evidence span of the run, oldest first, as package entity refs.
  # An empty list is an answer (the verdict rests on nothing recorded); a
  # span that fails to become a ref is an error, never a silent drop.
  defp evidence(run) do
    trace = Harness.Telemetry.trace_id(run)

    with {:ok, spans} <-
           Span
           |> Ash.Query.filter(trace_id == ^trace and name == ^@span)
           |> Ash.Query.sort(end_us: :asc)
           |> Ash.read(authorize?: false) do
      refs =
        Enum.reduce_while(spans, {:ok, []}, fn span, {:ok, acc} ->
          case EntityRef.new(resource: "mission_evidence", id: span.id) do
            {:ok, ref} -> {:cont, {:ok, [ref | acc]}}
            {:error, reason} -> {:halt, {:error, {:invalid_evidence, span.id, reason}}}
          end
        end)

      case refs do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        error -> error
      end
    end
  end
end
