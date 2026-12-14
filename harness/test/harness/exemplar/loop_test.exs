defmodule Harness.Exemplar.LoopTest.ScriptedModel do
  @moduledoc "A step's `req_llm:` stand-in: each `stream_text/3` answers the next text of the script. Synthetic."
  use Agent

  def script!(replies) do
    case Process.whereis(__MODULE__) do
      nil -> {:ok, _} = Agent.start(fn -> replies end, name: __MODULE__)
      _pid -> Agent.update(__MODULE__, fn _ -> replies end)
    end
  end

  def stream_text(model, messages, _opts) do
    text =
      Agent.get_and_update(__MODULE__, fn
        [reply | rest] -> {reply, rest}
        [] -> {"SYNTHETIC: the script ran out", []}
      end)

    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 40, output_tokens: 8}, finish_reason: :stop}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: [ReqLLM.StreamChunk.text(text)],
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new(messages)
     }}
  end
end

defmodule Harness.Exemplar.LoopTest do
  @moduledoc """
  The reconciliation mission through the real step loop with a scripted model: a final answer
  over unfinished work is `not_met` and gets a repair turn that names the failed criterion and
  what the probe found; once the work is done the run completes `met` and its proposal is
  submitted `passing`. The whole route of the done-condition, for a non-coding task, with no
  network.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Run.Stepper
  alias Harness.Exemplar.{Agent, Criteria, Missions, Proposal, Rules, Seed}
  alias Harness.Exemplar.LoopTest.ScriptedModel
  alias Harness.Execution.{Identity, Run}
  alias Harness.Mission.Judge
  alias Harness.Repo

  require Ash.Query

  @owner Identity.owner_actor()

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  setup do
    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])
    judge = Application.get_env(:harness, Judge)
    Application.delete_env(:harness, Judge)

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    version = Agent.publish!()
    recs = Seed.insert!(Seed.build(700_000 + System.unique_integer([:positive])))

    on_exit(fn ->
      Application.put_env(:harness, Harness.AgentRuntime, runtime)
      if judge, do: Application.put_env(:harness, Judge, judge)
      cleanup(version, recs)
    end)

    %{version: version, recs: recs, invoice: recs.target}
  end

  defp do_the_work!(ctx, run) do
    context = %{ash_agent: %{run_id: run.id}}

    for line <- ctx.invoice.line_items do
      case Rules.expected(ctx.recs.contract.clauses, line) do
        :approve ->
          line
          |> Ash.Changeset.for_update(:propose_approve, %{}, actor: @owner, context: context)
          |> Ash.update!()

        {:reject, ref} ->
          line
          |> Ash.Changeset.for_update(
            :propose_reject,
            %{
              cited_clause: ref,
              explanation: "Clause #{ref} is breached by the figures billed on this line."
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

  defp last_user_text(run) do
    run_id = run.id

    Harness.Execution.Step
    |> Ash.Query.filter(run_id == ^run_id and role == :user)
    |> Ash.Query.sort(seq: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(actor: @owner)
    |> Map.get(:parts)
    |> Enum.map_join(&(&1["text"] || &1[:text] || ""))
  end

  test "unfinished work: self-check, then a repair turn that says what is missing; finished work: met",
       ctx do
    # The judged criterion has no judge here: with the judge off it waits on a person (insufficient),
    # which is the route the run takes after the repair.
    ScriptedModel.script!([
      "SYNTHETIC: all done.",
      "SYNTHETIC: all done, really.",
      "SYNTHETIC: now it is done."
    ])

    {:ok, mission} = Missions.define_and_approve(ctx.invoice, ctx.version)
    {:ok, run} = Missions.start(mission, ctx.invoice)

    # 1: the first final answer gets the self-check turn, which lists every criterion's wording
    assert {:ok, :queued} = Stepper.step(Run, run.id, actor: @owner)
    assert last_user_text(run) =~ Criteria.item_key() <> "/AC-coverage"
    assert last_user_text(run) =~ "AC-explanations"

    # 2: the answer is final, the work is not done: not_met, and a repair turn names what the probe found
    assert {:ok, :queued} = Stepper.step(Run, run.id, actor: @owner)
    repaired = Ash.get!(Run, run.id, actor: @owner)
    assert %{repair_count: 1, verdict: %{"verdict" => "not_met"}} = repaired
    repair = last_user_text(run)
    assert repair =~ "AC-coverage"
    assert repair =~ "no proposed decision for line(s)"
    assert repair =~ "AC-proposal"

    # the agent does the work (its tool calls, as the run), and answers again
    do_the_work!(ctx, run)
    assert {:ok, :waiting} = Stepper.step(Run, run.id, actor: @owner)

    final = Ash.get!(Run, run.id, actor: @owner)

    assert %{status: :waiting, blocked_on: :review, verdict: %{"verdict" => "insufficient"}} =
             final

    by_id =
      Map.new(
        final.verdict["criteria"],
        &{String.replace_prefix(&1["id"], Criteria.item_key() <> "/", ""), &1}
      )

    for id <-
          ~w(AC-coverage AC-decisions AC-citations AC-proposal AC-untouched AC-scope AC-envelope),
        do: assert(by_id[id]["verdict"] == "met", id)

    assert by_id["AC-explanations"]["verdict"] == "insufficient"

    # The result is a proposal awaiting a person, never applied by the loop
    assert {:ok, %{state: :proposed, check_status: :needs_review}} =
             Missions.finalize(final, ctx.invoice.id)

    assert Enum.all?(Harness.Exemplar.Fence.lines(ctx.invoice.id), &(&1.status == :pending))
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
