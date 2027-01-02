defmodule Harness.Mission.DoneCondition do
  @moduledoc """
  The harness's done-condition (`AshAgent.Mission.DoneCondition`): the package's
  staged check (observed criteria, then journeys, then judged), with the coding
  evidence the run's rows do not hold.

  `evidence_opts/3` finds the run's workspace (its subject, a
  `Harness.Mission.Workspace`) and adds, for `AshAcceptance.AgentRun`:

    * `checks`: the catalogue checks the mission's criteria read
      (`Harness.Mission.Catalogue.checks_for/2`), run by `Harness.Mission.Checks`
      in the worktree, outside the agent's tools;
    * `changes`: the files the run changed, since the workspace's base;
    * `tree`: the worktree's HEAD.

  Each check is stamped with its environment, and with HEAD when the worktree
  had no uncommitted change, and the stamped checks are recorded on the run's
  trace (`Harness.Mission.Evidence`), so the run can later be read as evidence.
  A harness check is never attested to a release: it ran in the worktree, not in
  a CI run.

  A mission whose goal is the business exemplar's (`Harness.Exemplar.Criteria`) is
  served by `Harness.Exemplar.DoneCondition` for its evidence, its lease and its
  failed-probe reasons; every other stage, and the judge, are this module's.

  A run with no workspace adds nothing, so a criterion that reads checks or
  changes is `unknown` and the run waits on a person: unknown never passes.

  The self-check turn lists the criteria's wording
  (`Harness.Mission.Catalogue.self_check_prompt/1`).

  Journeys (stage 2, `Harness.Mission.Journeys`): the criteria that name a journey
  are taken out of the staged check's criteria and decided in its journeys stage,
  with the journeys the run's change touches; neither reaches the judge. An
  application that declares no journeys pays nothing for the stage.

  A judged criterion (one with no deterministic observation) goes to
  `Harness.Mission.Judge`, over the evidence the observed stage already gathered
  (the package passes it in `opts`, so the checks are not re-run). With no judge
  configured it waits on a person, as it always did.
  """

  use AshAgent.Mission.DoneCondition

  alias AshAgent.Mission.DoneCondition, as: Staged
  alias Harness.Exemplar.DoneCondition, as: Exemplar
  alias Harness.Mission.{Catalogue, Checks, Journeys, Evidence, SelfCheck}

  # Journey criteria are the journeys stage's: the staged check sees the others (a
  # criterion with no `"observe"` would otherwise reach the judged stage).
  @impl true
  def check(run, mission, output, opts) do
    criteria = Enum.map(mission.criteria || [], &stringify/1)
    {journeys, others} = Enum.split_with(criteria, &AshJourneys.Criterion.journey?/1)

    {:ok, verdict} =
      Staged.staged(
        __MODULE__,
        run,
        %{mission | criteria: others},
        output,
        Keyword.put(opts, :journey_criteria, journeys)
      )

    answer_observations =
      for c <- criteria, Catalogue.locator_criterion?(c), into: %{} do
        {c["id"], Catalogue.sensitive_observations(c)}
      end

    verdict =
      verdict
      |> neutral_answer_reasons(answer_observations)
      |> then(fn verdict ->
        if Exemplar.exemplar?(mission),
          do: Exemplar.enrich(verdict, run, mission),
          else: verdict
      end)

    verdict = submodule_guard(verdict, run)
    verdict = no_files_guard(verdict, run, mission)
    # The verdict is decided and the stepper has not written the run's terminal state: a
    # kill point here is the mission mid-flight (Harness.Faults).
    Harness.Faults.point(:after_mission_verdict, %{verdict: verdict["verdict"]})
    {:ok, verdict}
  end

  # An answer criterion's observation carries the expected texts for grading;
  # its verdict reason must not show them to the agent in a repair turn. Other
  # observations in the same criterion keep their reasons.
  @doc false
  def neutral_answer_reasons(%{"criteria" => entries} = verdict, answer_specs)
      when is_list(entries) do
    specs =
      if is_map(answer_specs) do
        answer_specs
      else
        Map.new(List.wrap(answer_specs), &{&1, nil})
      end

    entries =
      Enum.map(entries, fn
        %{"id" => id} = entry when is_binary(id) ->
          case Map.fetch(specs, id) do
            {:ok, observations} ->
              original = List.wrap(entry["reasons"])
              reasons = neutral_reasons(original, Map.get(entry, "verdict"), observations)

              entry
              |> Map.put("detail", original)
              |> Map.put("reasons", reasons)

            :error ->
              entry
          end

        entry ->
          entry
      end)

    Map.put(verdict, "criteria", entries)
  end

  def neutral_answer_reasons(verdict, _answer_specs), do: verdict

  defp neutral_reasons(reasons, verdict, observations) when is_list(observations) do
    prefixes =
      for %{"type" => type, "index" => index} <- observations,
          is_binary(type),
          is_integer(index),
          do: "#{type} (#{index}) "

    expected =
      for o <- observations,
          text <- List.wrap(o["expected"]),
          is_binary(text),
          do: text

    patterns =
      for o <- observations,
          pattern <- [o["matches"]],
          is_binary(pattern),
          do: pattern

    sensitive? = fn reason ->
      is_binary(reason) and
        (Enum.any?(prefixes, &String.starts_with?(reason, &1)) or
           Enum.any?(expected, &String.contains?(reason, &1)) or
           Enum.any?(patterns, &String.contains?(reason, &1)))
    end

    {sensitive, other} = Enum.split_with(reasons, sensitive?)

    cond do
      sensitive != [] -> [answer_reason(verdict) | other]
      other != [] -> other
      true -> [answer_reason(verdict)]
    end
  end

  defp neutral_reasons(_reasons, verdict, _observations), do: [answer_reason(verdict)]

  defp answer_reason("met"), do: "the answer responds completely to the ticket's question."

  defp answer_reason("not_met"),
    do: "the answer does not yet respond completely to the ticket's question."

  defp answer_reason(_), do: "the answer could not be checked."

  defp submodule_guard(verdict, run) do
    case workspace(run) do
      %{path: path, base: base} when is_binary(path) ->
        case Harness.Mission.SubmoduleChanges.changed(path, base) do
          {:ok, []} ->
            verdict

          {:ok, changes} ->
            reason = Harness.Mission.SubmoduleChanges.message(changes)

            entry = %{
              "id" => "submodule",
              "version" => 1,
              "stage" => "observed",
              "verdict" => "not_met",
              "reasons" => [reason]
            }

            verdict
            |> Map.put("verdict", "not_met")
            |> Map.update("criteria", [entry], fn criteria -> List.wrap(criteria) ++ [entry] end)

          {:error, reason} ->
            entry = %{
              "id" => "submodule",
              "version" => 1,
              "stage" => "observed",
              "verdict" => "not_met",
              "reasons" => ["could not check submodule changes: #{inspect(reason)}"]
            }

            verdict
            |> Map.put("verdict", "not_met")
            |> Map.update("criteria", [entry], fn criteria -> List.wrap(criteria) ++ [entry] end)
        end

      _ ->
        verdict
    end
  end

  # A file-changing run whose candidate tree equals its base tree cannot complete as met:
  # its checks do not show work for an empty tree (a documentation/refactoring override's
  # check already passed on the base). While repair turns remain a not_met verdict keeps
  # its repair turn; otherwise the run waits for review. An unreadable diff is not empty
  # and is refused at acceptance instead; a read-only question is expected to change
  # nothing.
  defp no_files_guard(verdict, run, mission) do
    if Catalogue.read_only_mission?(mission) do
      verdict
    else
      case empty_diff?(run) do
        {:ok, true} ->
          if verdict["verdict"] == "not_met" and repairs_remaining?(run) do
            entry = %{
              "id" => "no-files",
              "version" => 1,
              "stage" => "observed",
              "verdict" => "not_met",
              "reasons" => ["no files changed"]
            }

            Map.update(verdict, "criteria", [entry], fn criteria ->
              List.wrap(criteria) ++ [entry]
            end)
          else
            entry = %{
              "id" => "no-files",
              "version" => 1,
              "stage" => "observed",
              "verdict" => "review",
              "reasons" => ["no files changed"]
            }

            verdict
            |> Map.put("verdict", "review")
            |> Map.put("reasons", ["no files changed"])
            |> Map.update("criteria", [entry], fn criteria -> List.wrap(criteria) ++ [entry] end)
          end

        _changed_or_unreadable ->
          verdict
      end
    end
  end

  defp empty_diff?(run) do
    case workspace(run) do
      %{path: path, base: base} = workspace when is_binary(path) and is_binary(base) ->
        try do
          case Harness.Drive.Diff.read(path, base,
                 warm_exclude: Map.get(workspace, :warm_exclude) || []
               ) do
            {:ok, %{tree: tree, base_tree: base_tree}}
            when is_binary(tree) and is_binary(base_tree) ->
              {:ok, String.trim(tree) == String.trim(base_tree)}

            _unreadable ->
              :unreadable
          end
        rescue
          _ -> :unreadable
        catch
          _, _ -> :unreadable
        end

      _other ->
        :unreadable
    end
  end

  defp repairs_remaining?(run) do
    max =
      with id when is_binary(id) <- Map.get(run, :agent_version_id),
           {:ok, version} <-
             Ash.get(Harness.Execution.AgentVersion, id, authorize?: false) do
        limits = Map.new(version.limits || %{}, fn {key, value} -> {to_string(key), value} end)
        limits["max_repairs"] || 0
      else
        _ -> 0
      end

    (Map.get(run, :repair_count) || 0) < max
  end

  @impl true
  def journeys(run, _mission, _observed, opts) do
    worktree =
      case workspace(run) do
        %{path: path} -> path
        nil -> nil
      end

    {:ok,
     Journeys.entries(
       opts[:journey_criteria] || [],
       worktree,
       closed_view: Harness.Execution.ClosedChildView.view(run) == "closed",
       view_worktree: worktree
     )}
  end

  @impl true
  def self_check_prompt(run, mission) do
    prompt = Catalogue.self_check_prompt(mission.criteria || [], SelfCheck.clauses())

    # The intent record at the clause-application point — the
    # deterministic renderer decides which instruction sentences the run
    # checks its work against. Same line shape as the router's rows, so
    # the join (`decision_point, run_id, seq`) holds. The run may be
    # a struct, a bare map, or nil; only a real run id records.
    run_id = run && (Map.get(run, :id) || Map.get(run, "id"))

    if prompt && is_binary(run_id) do
      Harness.Intent.Record.build(%{
        run_id: run_id,
        decision_point: "self_check.clause",
        mechanism: "self_check_prompt",
        kind: "observation",
        subject: Enum.map_join(mission.criteria || [], ",", & &1["id"]),
        outcome: "ok"
      })
      |> Harness.Intent.Record.emit()
    end

    prompt
  end

  @impl true
  def judge(criterion, run, _mission, opts),
    do: Harness.Promotion.Judged.verdict(criterion, run, opts)

  # Slack for the git reads and the verdict around the checks.
  @lease_margin_ms 60_000

  @doc """
  A lease covering every check the run's criteria read, each at its cap
  (`Harness.Mission.Checks.cap_ms/0`), plus a margin; the package default when
  there are none.
  """
  @impl true
  def lease_for(run, mission) do
    if Exemplar.exemplar?(mission), do: Exemplar.lease_for(), else: coding_lease_for(run, mission)
  end

  defp coding_lease_for(run, mission) do
    case workspace(run) && specs(mission) do
      specs when is_list(specs) and specs != [] ->
        length(specs) * Checks.cap_ms() + @lease_margin_ms

      _none ->
        AshAgent.Mission.DoneCondition.default_lease_for()
    end
  end

  @impl true
  def evidence_opts(run, mission, opts) do
    if Exemplar.exemplar?(mission),
      do: Exemplar.evidence_opts(run, mission, opts),
      else: coding_evidence_opts(run, mission)
  end

  defp coding_evidence_opts(run, mission) do
    case workspace(run) do
      nil ->
        []

      workspace ->
        closed? = Harness.Execution.ClosedChildView.view(run) == "closed"
        view_opts = if closed?, do: [closed_view: true], else: []

        # Read before the checks run: the code they run on is HEAD plus whatever
        # is uncommitted at this moment.
        clean? = Checks.clean?(workspace.path, view_opts)
        tree = Evidence.tree(Checks.tree(workspace.path, view_opts), clean?)

        specs =
          mission
          |> check_specs(workspace.base)
          |> Enum.map(fn spec ->
            if closed?, do: Map.put(spec, "__closed_view", "closed"), else: spec
          end)

        hidden_ids = for %{"hidden" => true, "id" => id} <- specs, into: MapSet.new(), do: id

        checks =
          runner().(workspace.path, specs)
          |> Enum.map(fn check ->
            if MapSet.member?(hidden_ids, check["id"]),
              do: Map.put(check, "hidden", true),
              else: check
          end)
          |> Evidence.stamp()

        # Recorded before the verdict uses it, so the run's trace holds what it
        # was decided on (`Harness.Mission.Evidence`). A failed write loses only
        # that record, never the verdict.
        _ = Evidence.record(run, checks, tree)

        [
          # The row records the checks as they ran (a sandbox check keeps its
          # kind); the acceptance run reading them gets the package's kinds.
          checks: Evidence.agent_run_checks(checks),
          changes:
            Checks.changes(
              workspace.path,
              workspace.base,
              [warm_exclude: workspace.warm_exclude || []] ++
                if(closed?, do: [closed_view: true], else: [])
            ),
          tree: tree
        ]
        |> Enum.reject(fn {_key, value} -> is_nil(value) end)
    end
  end

  # The sandbox check builds its candidate tree the way the reviewed diff does
  # (Harness.Drive.Diff), so it needs the workspace's base commit: without it a
  # cache the agent committed would count as tracked and the tested tree would
  # differ from the one that lands.
  defp with_base(specs, base) do
    Enum.map(specs, fn
      %{"kind" => kind} = spec when kind in ["sandbox", "exunit"] and is_binary(base) ->
        Map.put_new(spec, "base", base)

      spec ->
        spec
    end)
  end

  @doc """
  The check specs the mission's criteria read, with the workspace's base
  attached for checks that read the committed base tree (sandbox, exunit).
  The done-condition and the agent's `test` tool both use this.
  """
  def check_specs(mission, base) do
    mission |> specs() |> with_base(base)
  end

  defp specs(mission) do
    case Catalogue.item(mission.goal_item) do
      {:ok, item} -> Catalogue.checks_for(item.checks, mission.criteria || [])
      {:error, _} -> Catalogue.checks_from_criteria(mission.criteria || [])
    end
  end

  # Swappable in tests; the checks run real commands otherwise.
  defp runner do
    Application.get_env(:harness, __MODULE__, [])
    |> Keyword.get(:checks, &Checks.run/2)
  end

  @doc false
  def workspace(%{subject_type: type, subject_id: id})
      when type in ["Harness.Mission.Workspace", "Elixir.Harness.Mission.Workspace"] and
             is_binary(id) do
    case Ash.get(Harness.Mission.Workspace, id, authorize?: false, not_found_error?: false) do
      {:ok, %{path: path} = workspace} when is_binary(path) -> workspace
      _ -> nil
    end
  rescue
    _ -> nil
  end

  @doc false
  def workspace(_run), do: nil

  defp stringify(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
