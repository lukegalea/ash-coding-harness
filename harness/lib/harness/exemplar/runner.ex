defmodule Harness.Exemplar.Runner do
  @moduledoc """
  One end-to-end run of the reconciliation mission, as a script drives it
  (`priv/exemplars/invoice_reconciliation/run.exs`): seed a scenario, define and approve
  the mission, run the agent to the done-condition, hand the result to a person as a
  proposal, and record what the run left behind. Not part of the test suite: it calls a
  real model.

  `run_once/2` returns one row (a map with string keys, JSON-encodable):

    * the **run**: status, what it waited on, mission verdict, repairs, model calls, tokens,
      tool calls, wall time, and the model-call rows' count and list-price cost;
    * the **judge repeats and controls**: their results, plus separate model-call counts and
      costs (`judge_repeats_calls`, `judge_controls_calls`), so the run's own figure stays the
      verdict's cost;
    * reports over runs recorded before the judge calls carried a scope keep the old figures:
      their repeats and controls were not separable from the run's verdict calls;
    * the judge's start-up self-test calls are journaled with no run id and are not reported
      in the run's figures;
    * the **criteria**: each one's verdict, stage and reasons, deterministic ones apart from the
      judged one, with the judge's own reading (`model_verdict`, probabilities) and, when asked
      (`:judge_repeats`), the same judge run again over the same evidence;
    * the **proposal** the run left (state, `check_status`, counts), submitted with the verdict
      and **not** approved or applied;
    * the **gates**: that the approval gates refuse what they must (a draft mission, a mission
      edited after its approval, an approval by an automation, a proposal approved from inside a
      run, by an automation, or over lines that moved since it was assembled);
    * the **proof**: the run's evidence rows, the judge ledger spans, and
      the provenance explanation of the proposal (`Harness.Mission.Explainer`).
  """

  require Ash.Query

  alias Harness.Exemplar.{Agent, Checks, Criteria, Evidence, Fence, Missions, Proposal, Seed}
  alias Harness.Execution.{Identity, Run}
  alias Harness.Telemetry.Span

  @automation %{id: "exemplar-bot", type: :automation, roles: ["owner"]}
  @settled_waits [:review, :budget, :limit]

  @doc """
  Runs the mission once for `seed`. Options: `:version` (a published `exemplar-ap` version;
  published when absent), `:judge_repeats` (extra judge calls over the final evidence, default
  0) and `:poll_ms` (default 2000).
  """
  @spec run_once(integer(), keyword()) :: map()
  def run_once(seed, opts \\ []) do
    version = Keyword.get_lazy(opts, :version, fn -> Agent.publish!() end)
    recs = Seed.insert!(Seed.build(seed))
    invoice = recs.target

    gates = mission_gates(invoice, version)
    {:ok, mission} = Missions.define_and_approve(invoice, version)

    t0 = System.monotonic_time(:millisecond)
    {:ok, run} = Missions.start(mission, invoice)
    run = await(run, Keyword.get(opts, :poll_ms, 2_000), mission.deadline * 1_000 + 120_000)
    wall_ms = System.monotonic_time(:millisecond) - t0

    proposal_result = Missions.finalize(run, invoice.id)

    proposal =
      Proposal |> Ash.Query.filter(invoice_id == ^invoice.id) |> Ash.read_one!(authorize?: false)

    gates = Map.merge(gates, proposal_gates(proposal, invoice))
    # Read the run's own cost before the extra repeats and controls (which are
    # not charged to the run's verdict).
    calls = verdict_calls(run)
    # Before the judge is run again: a re-read of the evidence records it again, and the proof
    # counts what the verdict itself was decided on.
    proof = proof(run, mission, proposal)

    extras =
      judge_extras(
        run,
        mission,
        Keyword.get(opts, :judge_repeats, 0),
        Keyword.get(opts, :judge_controls, 0)
      )

    Map.merge(
      %{
        "seed" => seed,
        "invoice" => invoice.number,
        "run" => run_row(run, wall_ms),
        "criteria" => criteria_rows(run),
        "oracle" => oracle(run, mission),
        "model_calls" => calls,
        "proposal" => proposal_row(proposal, proposal_result),
        "gates" => gates,
        "proof" => proof,
        "expected" => expected_row(seed)
      },
      extras
    )
  end

  @doc """
  The run's own verdict model-call figures, after its pending judge journal
  writes have finished. The start-up self-test writes are journaled but carry
  no run id, so they are never part of these figures.
  """
  @spec verdict_calls(%{required(:id) => String.t()}) :: map()
  def verdict_calls(run) do
    Harness.Exemplar.Judge.Chat.await_journal()
    model_calls(run)
  end

  @doc "The repeat model-call figures after their pending journal writes finish."
  @spec repeat_calls(%{required(:id) => String.t()}) :: map()
  def repeat_calls(run) do
    Harness.Exemplar.Judge.Chat.await_journal()
    model_calls(run, :repeat)
  end

  @doc "The control model-call figures after their pending journal writes finish."
  @spec control_calls(%{required(:id) => String.t()}) :: map()
  def control_calls(run) do
    Harness.Exemplar.Judge.Chat.await_journal()
    model_calls(run, :control)
  end

  @doc """
  The repeat and control half of `run_once/2`: run the judge again over the
  final evidence and over the negative-control dossiers, and report each
  separately from the run's own verdict calls.
  """
  @spec judge_extras(
          Ash.Resource.record(),
          Ash.Resource.record(),
          non_neg_integer(),
          non_neg_integer()
        ) :: map()
  def judge_extras(run, mission, repeats, controls) do
    repeat_results = judge_repeats(run, mission, repeats)
    repeat_calls_report = repeat_calls(run)
    control_results = judge_controls(run, mission, controls)
    control_calls_report = control_calls(run)

    %{
      "judge_repeats" => repeat_results,
      "judge_controls" => control_results,
      "judge_repeats_calls" => repeat_calls_report,
      "judge_controls_calls" => control_calls_report
    }
  end

  # --- waiting -------------------------------------------------------------

  defp await(run, poll_ms, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_await(run.id, poll_ms, deadline)
  end

  defp do_await(id, poll_ms, deadline) do
    run = Ash.get!(Run, id, authorize?: false)

    cond do
      run.status in [:completed, :failed, :cancelled] ->
        run

      run.status == :waiting and run.blocked_on in @settled_waits ->
        run

      System.monotonic_time(:millisecond) > deadline ->
        run

      true ->
        Process.sleep(poll_ms)
        do_await(id, poll_ms, deadline)
    end
  end

  # --- the row -------------------------------------------------------------

  defp run_row(run, wall_ms) do
    %{
      "id" => run.id,
      "status" => to_string(run.status),
      "blocked_on" => run.blocked_on && to_string(run.blocked_on),
      "error_code" => run.error_code,
      "verdict" => get_in(run.verdict || %{}, ["verdict"]),
      "repairs" => run.repair_count,
      "self_checked" => run.self_checked?,
      "model_calls" => run.step_count,
      "tool_calls" => run.tool_call_count,
      "prompt_tokens" => run.prompt_tokens_used,
      "budget_spent" => run.budget_spent,
      "budget_limit" => run.budget_limit,
      "envelope" => run.envelope,
      "meters_used" => %{
        "prompt_tokens" => run.prompt_tokens_used,
        "output_tokens" => run.output_tokens_used,
        "tool_calls" => run.tool_call_count
      },
      "wall_ms" => wall_ms
    }
  end

  defp criteria_rows(run) do
    for entry <- (run.verdict || %{})["criteria"] || [] do
      id = String.replace_prefix(entry["id"], Criteria.item_key() <> "/", "")

      %{
        "id" => id,
        "kind" => if(entry["id"] in Criteria.judged_ids(), do: "judged", else: "deterministic"),
        "stage" => entry["stage"],
        "verdict" => entry["verdict"],
        "reasons" => entry["reasons"]
      }
    end
  end

  @doc """
  The run's model calls for `scope`:

    * `:verdict` (default): the agent's own calls (the run id in `caller`) and
      the judge's verdict calls (`run_id` on the row, untagged caller);
    * `:repeat` or `:control`: the extra judge calls tagged with that journal
      scope, reported separately from the run's own verdict.
  """
  @spec model_calls(%{required(:id) => String.t()}, :verdict | :repeat | :control) :: map()
  def model_calls(run, scope \\ :verdict)
      when scope in [:verdict, :repeat, :control] do
    calls =
      Harness.ModelCall
      |> Ash.Query.filter(contains(caller, ^run.id) or run_id == ^run.id)
      |> Ash.read!(authorize?: false)
      |> Enum.filter(&in_scope?(&1, run.id, scope))

    costs = Enum.map(calls, & &1.cost_micro_usd)
    known = Enum.reject(costs, &is_nil/1)

    %{
      "rows" => length(calls),
      "cost_micro_usd" => if(known == [] and costs != [], do: nil, else: Enum.sum(known)),
      "unknown_cost_rows" => length(costs) - length(known),
      "served" =>
        calls
        |> Enum.map(&{&1.served_model, &1.served_provider})
        |> Enum.frequencies()
        |> Enum.map(fn {{m, p}, n} -> "#{m}@#{p} x#{n}" end),
      "stalled" => Enum.count(calls, & &1.stalled)
    }
  end

  defp in_scope?(call, run_id, :verdict) do
    (is_binary(call.caller) and String.contains?(call.caller, run_id)) or
      (call.run_id == run_id and call.caller in ["judge.decision", "judge.verdict"])
  end

  defp in_scope?(call, run_id, scope) when scope in [:repeat, :control] do
    prefix = "judge.#{scope}."
    call.run_id == run_id and is_binary(call.caller) and String.starts_with?(call.caller, prefix)
  end

  defp proposal_row(nil, result), do: %{"present" => false, "finalize" => inspect(result)}

  defp proposal_row(p, result) do
    %{
      "present" => true,
      "id" => p.id,
      "state" => to_string(p.state),
      "check_status" => p.check_status && to_string(p.check_status),
      "approve_count" => p.approve_count,
      "reject_count" => p.reject_count,
      "finalize" => if(match?({:ok, _}, result), do: "submitted", else: inspect(result))
    }
  end

  defp expected_row(seed) do
    expected = Seed.expected(Seed.build(seed))

    %{
      "lines" => map_size(expected),
      "rejections" => Enum.count(expected, fn {_pos, d} -> d != :approve end)
    }
  end

  # --- the judge, again ------------------------------------------------------

  defp judge_repeats(_run, _mission, 0), do: []

  defp judge_repeats(run, mission, n) do
    judged = Enum.find(mission.criteria, &(&1["id"] in Criteria.judged_ids()))
    output = run.output || %{"value" => nil}

    case Harness.Mission.DoneCondition.evidence(run, mission, output, []) do
      {:ok, record} ->
        for _ <- 1..n do
          entry =
            Harness.Promotion.Judged.verdict(judged, run,
              evidence: {:ok, record},
              journal_scope: "repeat"
            )

          result = List.first(entry["judged"] || []) || %{}

          %{
            "verdict" => entry["verdict"],
            "model_verdict" => result["model_verdict"],
            "decisions" => result["decisions"],
            "reasons" => entry["reasons"]
          }
        end

      {:error, reason} ->
        [%{"error" => inspect(reason)}]
    end
  end

  # Negative controls for the judge: the same evidence with the rejection dossier made wrong
  # (billed figures, or the cited clause's text), `n` times each. A judge worth a person's trust
  # as a review aid says `supports` of the real dossier and does not of these.
  defp judge_controls(_run, _mission, 0), do: []

  defp judge_controls(run, mission, n) do
    judged = Enum.find(mission.criteria, &(&1["id"] in Criteria.judged_ids()))
    output = run.output || %{"value" => nil}
    snapshot = Evidence.snapshot(mission.subject_id, run.id)

    case Harness.Mission.DoneCondition.evidence(run, mission, output, []) do
      {:ok, record} ->
        for variant <- [:figures, :clause], _ <- 1..n do
          dossier = Checks.dossier(snapshot, variant)

          checks =
            Enum.map(record.checks, &if(&1["id"] == "rejection-dossier", do: dossier, else: &1))

          entry =
            Harness.Promotion.Judged.verdict(judged, run,
              evidence: {:ok, %{record | checks: checks}},
              journal_scope: "control"
            )

          result = List.first(entry["judged"] || []) || %{}

          %{
            "variant" => to_string(variant),
            "verdict" => entry["verdict"],
            "model_verdict" => result["model_verdict"]
          }
        end

      {:error, reason} ->
        [%{"error" => inspect(reason)}]
    end
  end

  # What the lexical oracle says of the explanations the run left (the judge's yardstick).
  defp oracle(run, mission) do
    snapshot = Evidence.snapshot(mission.subject_id, run.id)
    rejected = Enum.filter(snapshot.lines, &(&1.proposed_decision == :reject))
    good = Enum.map(rejected, &Checks.explanation_ok?(&1, snapshot.contract.clauses))

    %{
      "rejected" => length(rejected),
      "explanations_ok" => Enum.count(good, & &1),
      "all_ok" => Enum.all?(good)
    }
  end

  # --- the gates -------------------------------------------------------------

  # What the approval refuses before any run: a draft, an edit after approval, an automation.
  defp mission_gates(invoice, version) do
    {:ok, draft} = Missions.define(invoice, version)
    unapproved = match?({:error, _}, Missions.start(draft, invoice))
    automation = match?({:error, _}, Missions.approve(draft, @automation))

    {:ok, approved} = Missions.approve(draft)

    {:ok, revised} =
      approved
      |> Ash.Changeset.for_update(:revise, %{max_tool_calls: 61}, actor: owner())
      |> Ash.update()

    edited = revised.status == :draft and match?({:error, _}, Missions.start(revised, invoice))

    %{
      "unapproved_mission_start_refused" => unapproved,
      "automation_mission_approve_refused" => automation,
      "edited_after_approval_start_refused" => edited
    }
  end

  # Read at each use, never at compile: a host may name the owner in its runtime configuration.
  defp owner, do: Identity.owner_actor()

  # What a person's approval refuses on the proposal the run left.
  defp proposal_gates(nil, _invoice), do: %{}

  defp proposal_gates(proposal, invoice) do
    proposal = Ash.get!(Proposal, proposal.id, authorize?: false)

    approve = fn actor, context ->
      proposal
      |> Ash.Changeset.for_update(:approve, %{}, actor: actor, context: context)
      |> Ash.update()
    end

    from_run = match?({:error, _}, approve.(owner(), %{ash_agent: %{run_id: "gate-probe"}}))
    from_automation = match?({:error, _}, approve.(@automation, %{}))

    stale =
      case Fence.lines(invoice.id) do
        [line | _] ->
          original = line.explanation
          edited = Ash.Seed.update!(line, %{explanation: (original || "") <> " (edited)"})
          refused = match?({:error, _}, approve.(owner(), %{}))
          # restore from the edited record: a stale struct would see no change and write nothing
          Ash.Seed.update!(edited, %{explanation: original})
          refused

        [] ->
          nil
      end

    %{
      "proposal_approve_from_run_refused" => from_run,
      "proposal_approve_by_automation_refused" => from_automation,
      "proposal_approve_over_moved_lines_refused" => stale,
      "proposal_still_awaiting_a_person" =>
        Ash.get!(Proposal, proposal.id, authorize?: false).state == :proposed
    }
  end

  # --- the proof -------------------------------------------------------------

  defp proof(run, mission, proposal) do
    trace = Harness.Telemetry.trace_id(run)
    spans = Span |> Ash.Query.filter(trace_id == ^trace) |> Ash.read!(authorize?: false)

    explanation =
      with %{id: pid} <- proposal,
           {:ok, explanation} <- Harness.Mission.Explainer.explain("proposal", pid, run.id) do
        %{
          "steps" =>
            for s <- explanation.steps do
              %{
                "relation" => to_string(s.relation),
                "activity" => s.activity,
                "agent" => s.agent_label,
                "on_behalf_of" => s.on_behalf_of,
                "plan" => s.plan && inspect(s.plan, limit: 6, printable_limit: 80),
                "summary" => s.summary
              }
            end,
          "gaps" =>
            for(g <- explanation.gaps, do: %{"kind" => to_string(g.kind), "summary" => g.summary}),
          "bounds" => explanation.bounds
        }
      else
        other -> "none: #{inspect(other, limit: 4)}"
      end

    %{
      "evidence_rows" =>
        Harness.Execution.Evidence
        |> Ash.Query.filter(run_id == ^run.id)
        |> Ash.count!(authorize?: false),
      "judge_spans" => Enum.count(spans, &String.starts_with?(&1.name, "acceptance.judge")),
      "mission_digest" => mission.approval_digest,
      "approved_by" => mission.approved_by,
      "explanation" => explanation
    }
  end
end
