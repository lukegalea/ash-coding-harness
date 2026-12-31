defmodule Harness.Mission.Explainer do
  @moduledoc """
  The harness's provenance explainer (`AshProvenance.AgentRun.explain/3`):
  where a value came from, as plain data — the run that produced it, the
  mission it worked under, the verdict its done-condition reached and the
  evidence that verdict rests on.

  `run_map/1` builds the package's plain run map from the harness's own rows
  (the run, its goal-bound mission, its evidence rows); `explain/4` addresses the subject and walks it.

  ## Where each field comes from

    * `at` — the run's decision time: the newest evidence row's `recorded_at`,
      which is when the evidence it was decided on was gathered. A run
      with no evidence row has no recorded run time, so `at` is nil: the run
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
      identifier: the owner is named by `Harness.Execution.Identity.owner_label/0`
      and a principal with another id by its id.
    * `evidence` — every evidence row of the run, as an
      `AshProvenance.EntityRef` with resource `"mission_evidence"` and the row's
      id. A run with no rows has `evidence: []`: the verdict rests on nothing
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
  alias Harness.Execution.{Identity, Invocation, Mission, Run}

  @default_base "http://harness.local"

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
         evidence: evidence,
         open_world: run.tainted?,
         unsettled: unsettled(run)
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

  # The run's invocations that started and have no settled outcome.
  defp unsettled(run) do
    Invocation
    |> Ash.Query.filter(run_id == ^run.id and status == :outcome_unknown)
    |> Ash.read!(authorize?: false)
    |> length()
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

  # The approver's display label: the owner by their label, a principal with
  # another id by that id (the `"id"` of the mission's `approved_by`, the
  # approval's canonical principal map).
  defp approver(mission)
  defp approver(nil), do: nil

  defp approver(mission) do
    case Map.get(mission.approved_by || %{}, "id") do
      id when is_binary(id) -> label(id)
      _ -> nil
    end
  end

  defp label(id) do
    if id == Identity.owner_id(), do: Identity.owner_label(), else: id
  end

  # The run's decision time: when the evidence it was decided on was gathered
  # (the newest evidence row's `recorded_at`), nil when none was recorded.
  defp decided_at(run) do
    case Harness.Mission.Evidence.latest(run.id) do
      %{recorded_at: at} -> at
      nil -> nil
    end
  end

  # Every evidence row of the run, oldest first, as package entity refs.
  # An empty list is an answer (the verdict rests on nothing recorded); a
  # row that fails to become a ref is an error, never a silent drop.
  defp evidence(run) do
    with {:ok, rows} <-
           Harness.Execution.Evidence
           |> Ash.Query.filter(run_id == ^run.id)
           |> Ash.Query.sort(recorded_at: :asc)
           |> Ash.read(authorize?: false) do
      refs =
        Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, acc} ->
          case EntityRef.new(resource: "mission_evidence", id: row.id) do
            {:ok, ref} -> {:cont, {:ok, [ref | acc]}}
            {:error, reason} -> {:halt, {:error, {:invalid_evidence, row.id, reason}}}
          end
        end)

      case refs do
        {:ok, list} -> {:ok, Enum.reverse(list)}
        error -> error
      end
    end
  end
end
