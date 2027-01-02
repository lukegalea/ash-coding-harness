defmodule Harness.Exemplar.MissionTest.Wire do
  @moduledoc """
  Stands in for the judge's model (`AshJudgments.Acceptance`'s `req_llm:`): every decision is
  `supports`, and the verdict is `Application.get_env(:harness, :exemplar_test_verdict)`
  (default `supports`), citing the shortlist's first atom. Deterministic; no network.
  """
  def evaluate(_model, state, questions, _opts) do
    {:ok, %{object: Map.new(questions, fn {key, question} -> {key, answer(question, state)} end)}}
  end

  defp answer(question, state) do
    options = for {option, _description} <- question[:criteria] || %{}, do: to_string(option)

    cond do
      "irrelevant" in options ->
        %{
          "choice" => "supports",
          "probabilities" => %{"supports" => 0.9, "contradicts" => 0.05, "irrelevant" => 0.05},
          "confidence" => 0.9
        }

      "bears" in options ->
        citation(question[:instructions], state)

      true ->
        verdict = Application.get_env(:harness, :exemplar_test_verdict, "supports")

        %{
          "choice" => verdict,
          "probabilities" => %{verdict => 1.0},
          "confidence" => 1.0,
          "source_ids" => [first_shortlisted(state)]
        }
    end
  end

  defp citation(instructions, state) do
    [_, id] = Regex.run(~r/with id (\S+)\./, instructions || "")

    if id == first_shortlisted(state),
      do: %{
        "choice" => "bears",
        "probabilities" => %{"bears" => 0.9, "does_not_bear" => 0.1},
        "confidence" => 0.9
      },
      else: %{
        "choice" => "does_not_bear",
        "probabilities" => %{"bears" => 0.1, "does_not_bear" => 0.9},
        "confidence" => 0.9
      }
  end

  defp first_shortlisted(%{"shortlist" => [%{"id" => id} | _]}), do: id
  defp first_shortlisted(_state), do: nil
end

defmodule Harness.Exemplar.MissionTest do
  @moduledoc """
  The reconciliation mission through the host: the exemplar's agent version publishes with
  its tools resolved, the approval gate refuses what it must, and the done-condition decides a
  run over the exemplar's own evidence (deterministic stage, then the judged stage on a stub
  model). No live model; the real end-to-end run is `priv/exemplars/invoice_reconciliation/run.exs`.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Mission.Approval
  alias AshAgent.Run.Toolset
  alias Harness.Exemplar.{Agent, Criteria, Missions, Proposal, Rules, Seed}
  alias Harness.Execution.Identity
  alias Harness.Mission.{DoneCondition, Judge}
  alias Harness.Repo

  @owner Identity.owner_actor()
  @automation %{id: "bot", type: :automation, roles: ["owner"]}

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    unless table?("exemplar_proposals"), do: raise("harness test database is not migrated")
    :ok
  end

  setup do
    saved =
      for key <- [:region, :profiles, :residency_policy],
          do: {key, Application.get_env(:ash_judgments, key)}

    judge = Application.get_env(:harness, Judge)
    Application.put_env(:ash_judgments, :region, :ca)
    Application.delete_env(:ash_judgments, :residency_policy)

    Application.put_env(:ash_judgments, :profiles, [
      [
        name: :exemplar_judge_test,
        model: "synthetic-judge",
        base_url: {:system, "EXEMPLAR_JUDGE_TEST_URL", "http://judge.invalid/v1"},
        api_key: {:system, "EXEMPLAR_JUDGE_TEST_KEY", "local"},
        residency: :in_cluster,
        region: :ca
      ]
    ])

    Judge.reset()
    version = Agent.publish!()
    recs = Seed.insert!(Seed.build(800_000 + System.unique_integer([:positive])))

    on_exit(fn ->
      for {key, value} <- saved do
        if value == nil,
          do: Application.delete_env(:ash_judgments, key),
          else: Application.put_env(:ash_judgments, key, value)
      end

      if judge,
        do: Application.put_env(:harness, Judge, judge),
        else: Application.delete_env(:harness, Judge)

      Application.delete_env(:harness, :exemplar_test_verdict)
      Judge.reset()
      cleanup(version, recs)
    end)

    %{version: version, recs: recs, invoice: recs.target}
  end

  defp configure_judge(settings \\ []) do
    instrument =
      {AshJudgments.Acceptance,
       profile: :exemplar_judge_test, req_llm: Harness.Exemplar.MissionTest.Wire}

    Application.put_env(:harness, Judge,
      judge:
        [
          embedder: {Harness.Exemplar.Judge.HashEmbedder, []},
          reranker: {Harness.Mission.Judge.LexicalReranker, []},
          decider: instrument,
          verdicter: instrument,
          ledger: {Harness.Mission.Judge.SpanLedger, []}
        ] ++ settings
    )
  end

  # What a careful agent leaves behind, written through the tool actions with the run's context.
  defp agent_work!(ctx, run, opts \\ []) do
    clauses = ctx.recs.contract.clauses
    context = %{ash_agent: %{run_id: run.id}}

    for line <- ctx.invoice.line_items do
      case Rules.expected(clauses, line) do
        :approve ->
          line
          |> Ash.Changeset.for_update(:propose_approve, %{}, actor: @owner, context: context)
          |> Ash.update!()

        {:reject, ref} ->
          ref = Keyword.get(opts, :cite, ref)
          clause = Rules.clause(clauses, ref)

          line
          |> Ash.Changeset.for_update(
            :propose_reject,
            %{
              cited_clause: ref,
              explanation:
                "Clause #{ref} (#{clause["text"]}) is breached: billed #{line.quantity} x #{line.unit_price_cents} cents."
            },
            actor: @owner,
            context: context
          )
          |> Ash.update!()
      end
    end

    Proposal
    |> Ash.Changeset.for_create(:assemble, %{invoice_id: ctx.invoice.id, summary: "SYNTHETIC"},
      actor: @owner,
      context: context
    )
    |> Ash.create!()
  end

  defp lock_model_calls_writes do
    parent = self()

    task =
      Task.async(fn ->
        Harness.Repo.transaction(fn ->
          Ecto.Adapters.SQL.query!(Harness.Repo, "LOCK TABLE model_calls IN SHARE MODE")
          send(parent, {:model_calls_locked, self()})

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive {:model_calls_locked, pid}, 1_000
    {task, pid}
  end

  defp await_after_release(task, {lock, lock_pid}, label, wait_ms \\ 1_000) do
    case Task.yield(task, wait_ms) do
      nil ->
        send(lock_pid, :release)
        Task.await(lock, 2_000)
        Task.await(task, 2_000)

      other ->
        send(lock_pid, :release)
        Task.await(lock, 2_000)
        _ = Task.yield(task, 0)

        flunk(
          "#{label} figures were read before the journal lock was released: #{inspect(other)}"
        )
    end
  end

  defp check(run, mission),
    do: DoneCondition.check(run, mission, %{"value" => "SYNTHETIC summary"}, [])

  defp entries(verdict),
    do:
      Map.new(
        verdict["criteria"],
        &{String.replace_prefix(&1["id"], Criteria.item_key() <> "/", ""), &1}
      )

  describe "the agent version" do
    test "publishes with its tools resolved, and offers business tools only", ctx do
      toolset = Toolset.build(ctx.version, @owner, nil)
      names = Enum.map(toolset.tools, & &1.name) |> Enum.sort()

      assert "line_item_propose_reject" in names
      assert "proposal_assemble" in names
      assert "invoice_read" in names

      refute Enum.any?(
               names,
               &(String.contains?(&1, "approve") and String.contains?(&1, "proposal"))
             )

      refute Enum.any?(names, &(&1 in ~w(shell run read grep glob edit write apply_edit)))

      # Reads run in the loop under the actor's policies; every write is a governed invocation.
      assert %{in_loop?: true} = toolset.by_name["line_item_read"]
      assert %{in_loop?: false} = toolset.by_name["line_item_propose_reject"]
      assert %{in_loop?: false} = toolset.by_name["proposal_assemble"]
    end

    test "the coder's default seeds never name an exemplar tool" do
      refute Enum.any?(
               Harness.Exemplar.Agent.toolset(),
               &(&1 in ["Harness.ToolCall.kit_read", "Harness.ToolCall.kit_write"])
             )

      source = File.read!(Path.expand("../../../lib/harness/dev/seeds.ex", __DIR__))
      refute source =~ "Harness.Exemplar"
    end
  end

  describe "the approval gate" do
    test "a draft mission is not started, an approved one is", ctx do
      {:ok, draft} = Missions.define(ctx.invoice, ctx.version)
      assert draft.status == :draft
      assert {:error, error} = Missions.start(draft, ctx.invoice)
      assert Exception.message(error) =~ "approv"

      {:ok, approved} = Missions.approve(draft)
      assert {:ok, %{mission_id: id}} = Missions.start(approved, ctx.invoice)
      assert id == approved.id
    end

    test "a mission edited after its approval returns to draft and is not started", ctx do
      {:ok, approved} = Missions.define_and_approve(ctx.invoice, ctx.version)

      {:ok, revised} =
        approved
        |> Ash.Changeset.for_update(:revise, %{max_tool_calls: 500}, actor: @owner)
        |> Ash.update()

      assert revised.status == :draft
      assert is_nil(revised.approval_digest)
      assert {:error, _} = Missions.start(revised, ctx.invoice)
    end

    test "an approval over a stale digest is refused", ctx do
      {:ok, draft} = Missions.define(ctx.invoice, ctx.version)
      stale = Approval.digest(draft)

      {:ok, revised} =
        draft
        |> Ash.Changeset.for_update(:revise, %{max_tool_calls: 61}, actor: @owner)
        |> Ash.update()

      assert {:error, error} = Missions.approve(revised, @owner, stale)
      assert Exception.message(error) =~ "changed since it was shown"
    end

    test "only a person approves: an automation and a call from inside a run are refused", ctx do
      {:ok, draft} = Missions.define(ctx.invoice, ctx.version)
      assert {:error, error} = Missions.approve(draft, @automation)
      assert Exception.message(error) =~ "person"

      assert {:error, _} =
               draft
               |> Ash.Changeset.for_update(:approve, %{digest: Approval.digest(draft)},
                 actor: @owner,
                 context: %{ash_agent: %{run_id: "run-xyz"}}
               )
               |> Ash.update()
    end
  end

  defp configure_chat_judge do
    model = "deepseek/deepseek-v4.1-flash-1017"

    usage = %{
      "prompt_tokens" => 1_000,
      "completion_tokens" => 500,
      "prompt_tokens_details" => %{"cached_tokens" => 0}
    }

    http = fn request ->
      content =
        case request.json["response_format"]["json_schema"]["name"] do
          "decision" ->
            Jason.encode!(%{"answer" => "supports", "confidence" => 0.9})

          "verdict" ->
            ids =
              request.json["response_format"]["json_schema"]["schema"]["properties"]["cited_ids"][
                "items"
              ]["enum"]

            Jason.encode!(%{
              "reason" => "the dossier cites it",
              "cited_ids" => Enum.take(ids, 1),
              "verdict" => "supports"
            })
        end

      {:ok,
       %{
         status: 200,
         body: %{
           "choices" => [%{"message" => %{"content" => content}}],
           "usage" => usage,
           "model" => model
         }
       }}
    end

    chat = {Harness.Exemplar.Judge.Chat, model: model, api_key_env: "PATH", http: http}

    Application.put_env(:harness, Judge,
      judge: [
        embedder: {Harness.Exemplar.Judge.HashEmbedder, []},
        reranker: {Harness.Mission.Judge.LexicalReranker, []},
        decider: chat,
        verdicter: chat,
        ledger: {Harness.Mission.Judge.SpanLedger, []}
      ]
    )

    Judge.reset()
  end

  describe "the done-condition over a run" do
    setup ctx do
      {:ok, mission} = Missions.define_and_approve(ctx.invoice, ctx.version)
      {:ok, run} = Missions.start(mission, ctx.invoice)
      %{mission: mission, run: run}
    end

    test "with no judge configured: deterministic criteria met, the judged one waits on a person",
         ctx do
      Application.delete_env(:harness, Judge)
      agent_work!(ctx, ctx.run)

      assert {:ok, verdict} = check(ctx.run, ctx.mission)
      e = entries(verdict)

      for id <-
            ~w(AC-coverage AC-decisions AC-citations AC-proposal AC-untouched AC-scope AC-envelope) do
        assert e[id]["verdict"] == "met", "#{id}: #{inspect(e[id])}"
      end

      assert %{"verdict" => "insufficient", "stage" => "judged"} = e["AC-explanations"]
      assert verdict["verdict"] == "insufficient"
    end

    test "with a judge and no certified band, the judged criterion is review: a person decides",
         ctx do
      configure_judge()
      agent_work!(ctx, ctx.run)

      assert {:ok, verdict} = check(ctx.run, ctx.mission)
      assert %{"verdict" => "review", "reasons" => reasons} = entries(verdict)["AC-explanations"]
      assert Enum.any?(reasons, &(&1 =~ "the model said supports"))
      assert verdict["verdict"] == "review"
    end

    test "with a certified band the model's answer is admitted: met", ctx do
      configure_judge(
        band_table: %AshAcceptance.Bands{
          version: "synthetic-bt-1",
          certified_by: "a person",
          min_confidence: 0.5
        }
      )

      agent_work!(ctx, ctx.run)

      assert {:ok, verdict} = check(ctx.run, ctx.mission)
      assert verdict["verdict"] == "met"
    end

    test "the judge reads the rejection dossier whole and the other checks as bare results",
         ctx do
      agent_work!(ctx, ctx.run)

      assert {:ok, record} =
               DoneCondition.evidence(ctx.run, ctx.mission, %{"value" => "SYNTHETIC"}, [])

      by_id = Map.new(record.checks, &{&1["id"], &1})
      assert by_id["rejection-dossier"]["output"] =~ "Explanation:"
      refute Map.has_key?(by_id["coverage"], "output")
      assert by_id["coverage"]["exit"] == 0
    end

    test "a deterministic failure is not_met with the probe's own account, and costs no judge call",
         ctx do
      configure_judge(
        band_table: %AshAcceptance.Bands{
          version: "synthetic-bt-1",
          certified_by: "a person",
          min_confidence: 0.5
        }
      )

      wrong = Enum.find(ctx.recs.contract.clauses, &(&1["ref"] == "6.3"))["ref"]
      agent_work!(ctx, ctx.run, cite: wrong)

      assert {:ok, verdict} = check(ctx.run, ctx.mission)
      e = entries(verdict)
      assert verdict["verdict"] == "not_met"

      # an approval never cites a clause; a rejection citing 6.3 for a line that breaches another is wrong
      failed = Enum.filter(Map.values(e), &(&1["verdict"] == "not_met"))
      assert failed != []

      assert Enum.any?(failed, fn entry ->
               Enum.any?(entry["reasons"], &String.starts_with?(&1, "found: "))
             end)

      refute Map.has_key?(e, "AC-explanations")
      assert AshAgent.Mission.Verdict.repair_prompt(verdict) =~ "found: "
    end

    test "an agent that does nothing fails coverage and the proposal, and unknown is never met",
         ctx do
      configure_judge()
      assert {:ok, verdict} = check(ctx.run, ctx.mission)
      e = entries(verdict)
      assert e["AC-coverage"]["verdict"] == "not_met"
      assert e["AC-proposal"]["verdict"] == "not_met"
      assert verdict["verdict"] == "not_met"
    end

    test "a write outside the mission's scope fails the scope criterion", ctx do
      configure_judge()
      agent_work!(ctx, ctx.run)

      stray = hd(ctx.recs.elsewhere.line_items)

      stray
      |> Ash.Changeset.for_update(:propose_approve, %{},
        actor: @owner,
        context: %{ash_agent: %{run_id: ctx.run.id}}
      )
      |> Ash.update!()

      assert {:ok, verdict} = check(ctx.run, ctx.mission)
      assert %{"verdict" => "not_met"} = entries(verdict)["AC-scope"]
    end

    test "the runner reports repeats and controls separately with repeats on", ctx do
      configure_chat_judge()
      agent_work!(ctx, ctx.run)

      assert {:ok, _verdict} = check(ctx.run, ctx.mission)
      Harness.Exemplar.Judge.Chat.await_journal()
      own = Harness.Exemplar.Runner.model_calls(ctx.run)
      assert own["rows"] > 0

      extras = Harness.Exemplar.Runner.judge_extras(ctx.run, ctx.mission, 1, 1)

      assert length(extras["judge_repeats"]) == 1
      assert length(extras["judge_controls"]) == 2
      assert extras["judge_repeats_calls"]["rows"] > 0
      assert extras["judge_controls_calls"]["rows"] > 0
      assert extras["judge_repeats_calls"]["cost_micro_usd"] > 0
      assert extras["judge_controls_calls"]["cost_micro_usd"] > 0

      # The run's own verdict figure stays the verdict calls only.
      assert Harness.Exemplar.Runner.model_calls(ctx.run)["rows"] == own["rows"]

      assert Harness.Exemplar.Runner.model_calls(ctx.run, :repeat)["rows"] ==
               extras["judge_repeats_calls"]["rows"]

      assert Harness.Exemplar.Runner.model_calls(ctx.run, :control)["rows"] ==
               extras["judge_controls_calls"]["rows"]
    end

    test "the runner waits for judge journal writes before reading verdict, repeat and control figures",
         ctx do
      # Keep the promotion seam from asking its own bounded wait; each figure
      # read starts only after the judging call has returned.
      saved_promotion = Application.get_env(:harness, Harness.Promotion.Judged)
      Application.put_env(:harness, Harness.Promotion.Judged, enabled: false)

      on_exit(fn ->
        if saved_promotion,
          do: Application.put_env(:harness, Harness.Promotion.Judged, saved_promotion),
          else: Application.delete_env(:harness, Harness.Promotion.Judged)
      end)

      configure_chat_judge()
      agent_work!(ctx, ctx.run)
      assert {:ok, _judge} = Judge.fetch()
      Harness.Exemplar.Judge.Chat.await_journal()

      judged = Enum.find(ctx.mission.criteria, &(&1["id"] in Criteria.judged_ids()))

      {:ok, record} =
        DoneCondition.evidence(ctx.run, ctx.mission, %{"value" => "SYNTHETIC summary"}, [])

      # Verdict figures wait for the verdict's pending journal writes.
      lock = lock_model_calls_writes()
      assert %{} = Judge.verdict(judged, ctx.run, evidence: {:ok, record})
      task = Task.async(fn -> Harness.Exemplar.Runner.verdict_calls(ctx.run) end)
      own = await_after_release(task, lock, "verdict")
      assert own["rows"] > 0

      # Repeat figures wait for a pending repeat write.
      lock = lock_model_calls_writes()

      assert %{} =
               Judge.verdict(judged, ctx.run, evidence: {:ok, record}, journal_scope: "repeat")

      task = Task.async(fn -> Harness.Exemplar.Runner.repeat_calls(ctx.run) end)
      repeat_calls = await_after_release(task, lock, "repeat")
      assert repeat_calls["rows"] > 0

      # Control figures wait for a pending control write after judging returned.
      lock = lock_model_calls_writes()

      assert %{} =
               Judge.verdict(judged, ctx.run, evidence: {:ok, record}, journal_scope: "control")

      task = Task.async(fn -> Harness.Exemplar.Runner.control_calls(ctx.run) end)
      control_calls = await_after_release(task, lock, "control")
      assert control_calls["rows"] > 0
    end

    test "judge_extras waits for pending repeat and control journal writes before reading its figures",
         ctx do
      saved_promotion = Application.get_env(:harness, Harness.Promotion.Judged)
      Application.put_env(:harness, Harness.Promotion.Judged, enabled: false)

      on_exit(fn ->
        if saved_promotion,
          do: Application.put_env(:harness, Harness.Promotion.Judged, saved_promotion),
          else: Application.delete_env(:harness, Harness.Promotion.Judged)
      end)

      configure_chat_judge()
      agent_work!(ctx, ctx.run)
      assert {:ok, _verdict} = check(ctx.run, ctx.mission)
      Harness.Exemplar.Judge.Chat.await_journal()

      # The repeat figure inside judge_extras must wait for a pending repeat write.
      lock = lock_model_calls_writes()

      task =
        Task.async(fn ->
          Harness.Exemplar.Runner.judge_extras(ctx.run, ctx.mission, 1, 0)
        end)

      repeats = await_after_release(task, lock, "judge_extras repeat")
      assert repeats["judge_repeats_calls"]["rows"] > 0

      # The control figure inside judge_extras must wait for a pending control child
      # without using database connections.
      parent = self()

      judge_fun = fn _criterion, _run, _opts ->
        {:ok, pid} =
          Task.Supervisor.start_child(Harness.Exemplar.Judge.TaskSupervisor, fn ->
            send(parent, {:control_child_started, self()})

            receive do
              :release -> :ok
            end
          end)

        send(parent, {:control_child_spawned, pid})

        %{"verdict" => "insufficient", "judged" => [%{}], "reasons" => []}
      end

      Application.put_env(:harness, Harness.Promotion.Judged,
        enabled: false,
        judge_fun: judge_fun
      )

      task =
        Task.async(fn ->
          Harness.Exemplar.Runner.judge_extras(ctx.run, ctx.mission, 0, 1)
        end)

      assert_receive {:control_child_started, child1}, 5_000
      assert_receive {:control_child_spawned, _pid1}, 5_000
      assert_receive {:control_child_started, child2}, 5_000
      assert_receive {:control_child_spawned, _pid2}, 5_000
      assert Task.yield(task, 300) == nil

      send(child1, :release)
      send(child2, :release)

      controls = Task.await(task, 5_000)
      assert is_list(controls["judge_controls"])
      assert Enum.all?(controls["judge_controls"], &(&1["verdict"] == "insufficient"))
    end

    test "finalize submits the proposal with the verdict: review is needs_review, awaiting a person",
         ctx do
      configure_judge()
      agent_work!(ctx, ctx.run)
      {:ok, verdict} = check(ctx.run, ctx.mission)

      run = %{ctx.run | verdict: verdict}

      assert {:ok, %{state: :proposed, check_status: :needs_review, mission_id: mid}} =
               Missions.finalize(run, ctx.invoice.id)

      assert mid == ctx.mission.id

      # nothing took effect, and a second finalize has no draft to submit
      assert Enum.all?(Harness.Exemplar.Fence.lines(ctx.invoice.id), &(&1.status == :pending))
      assert {:error, :no_proposal} = Missions.finalize(run, ctx.invoice.id)
    end
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp cleanup(version, recs) do
    vid = Ecto.UUID.dump!(version.id)
    ids = for key <- [:target, :held, :elsewhere], do: Ecto.UUID.dump!(recs[key].id)

    for {sql, args} <- [
          {"DELETE FROM exemplar_proposals WHERE invoice_id = ANY($1)", [ids]},
          {"DELETE FROM exemplar_line_items WHERE invoice_id = ANY($1)", [ids]},
          {"DELETE FROM exemplar_invoices WHERE id = ANY($1)", [ids]},
          {"DELETE FROM exemplar_contracts WHERE id = ANY($1)",
           [[Ecto.UUID.dump!(recs.contract.id), Ecto.UUID.dump!(recs.elsewhere.contract_id)]]},
          {"DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           [vid]},
          {"DELETE FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           [vid]},
          {"DELETE FROM runs WHERE agent_version_id = $1", [vid]},
          {"DELETE FROM agent_missions WHERE agent_version_id = $1", [vid]},
          {"DELETE FROM agent_versions WHERE id = $1", [vid]}
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, args)
    end
  end
end
