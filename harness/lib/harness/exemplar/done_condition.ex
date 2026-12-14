defmodule Harness.Exemplar.DoneCondition do
  @moduledoc """
  The reconciliation mission's share of the host's done-condition. The host has one
  done-condition module per run resource (`Harness.Mission.DoneCondition`); it
  hands a mission whose goal is `Harness.Exemplar.Criteria.item_key/0` to this module for
  the three things that differ from a coding mission:

    * `evidence_opts/3`: the world the run worked in as checks, changes and records
      (`Harness.Exemplar.Evidence`), where a coding mission reads a worktree;
    * `enrich/3`: a failed probe's *reason* carries the probe's output. The package's
      reason for a failed probe is "probe X exited 1, expected 0", which tells the agent's
      repair turn nothing about which line was wrong, so the failing criterion's entry is
      extended with the check's own account of what it found;
    * `lease_for/2`: the judged stage calls a model per atom, so the done-condition gets a
      longer lease than the package's default.
  """

  alias AshAcceptance.AgentRun.Criterion
  alias Harness.Exemplar.{Checks, Criteria, Evidence}

  @lease_ms 600_000

  @doc "Whether `mission`'s goal is the reconciliation item."
  @spec exemplar?(map()) :: boolean()
  def exemplar?(%{goal_item: item}), do: item == Criteria.item_key()
  def exemplar?(_mission), do: false

  @doc "The evidence the done-condition adds for `run` under `mission`."
  @spec evidence_opts(map(), map(), keyword()) :: keyword()
  def evidence_opts(run, mission, opts), do: Evidence.opts(run, mission, opts)

  @doc "The lease (ms) the done-condition holds."
  @spec lease_for() :: pos_integer()
  def lease_for, do: @lease_ms

  @doc "`verdict` with each `not_met` probe criterion's reasons extended by the probe's output."
  @spec enrich(map(), map(), map()) :: map()
  def enrich(%{"criteria" => entries} = verdict, run, mission) do
    if Enum.any?(entries, &(&1["verdict"] == "not_met")) do
      outputs =
        mission.subject_id
        |> Evidence.snapshot(run.id)
        |> Checks.all()
        |> Map.new(&{&1["id"], &1["output"]})

      by_id =
        Map.new(mission.criteria || [], fn c ->
          c = Criterion.normalize(c)
          {c["id"], c}
        end)

      entries =
        Enum.map(entries, fn entry ->
          with "not_met" <- entry["verdict"],
               %{"observe" => observe} <- by_id[entry["id"]],
               [_ | _] = details <-
                 for(%{"type" => "probe", "check" => id} <- observe, outputs[id], do: outputs[id]) do
            Map.update!(entry, "reasons", &(&1 ++ ["found: " <> Enum.join(details, " | ")]))
          else
            _other -> entry
          end
        end)

      %{verdict | "criteria" => entries}
    else
      verdict
    end
  end

  def enrich(verdict, _run, _mission), do: verdict
end
