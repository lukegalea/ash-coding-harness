defmodule Harness.Mission.ExplainerTest.ScriptedModel do
  @moduledoc """
  Stands in for the guarded transport as a step's `req_llm:` module: each
  `stream_text/3` call answers with the next text of the script. Synthetic
  text only; nothing reaches a network.
  """
  use Agent

  def script!(replies) do
    case Process.whereis(__MODULE__) do
      nil -> {:ok, _} = Agent.start(fn -> replies end, name: __MODULE__)
      _pid -> Agent.update(__MODULE__, fn _ -> replies end)
    end

    :ok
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

defmodule Harness.Mission.ExplainerTest do
  @moduledoc """
  The provenance explainer (`Harness.Mission.Explainer`) over real run and
  mission rows, stepped with a scripted model: the plain run map the package
  reads, the explanation's plan and verdict steps, the not-recorded verdict
  gap, and the no-mission run that gets neither a plan nor a gap.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Mission.Approval
  alias AshAgent.Run.Stepper
  alias AshProvenance.{Address, EntityRef}
  alias Harness.Execution.{AgentVersion, Identity, Mission, Run}
  alias Harness.Mission.ExplainerTest.ScriptedModel
  alias Harness.Repo

  @owner Identity.owner_actor()
  @base "http://harness.local"

  @locator %{
    "id" => "SYNTHETIC-1/AC-answer",
    "version" => 1,
    "wording" => "The answer names Harness.Daemons.Pool and 4100.",
    "observe" => [%{"type" => "locator", "expected" => ["Harness.Daemons.Pool", "4100"]}]
  }

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    unless table?("agent_missions") do
      raise "harness test database is not migrated (agent_missions missing): run `mix ecto.migrate`"
    end

    :ok
  end

  setup do
    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    on_exit(fn -> Application.put_env(:harness, Harness.AgentRuntime, runtime) end)

    key = "explainer-test-#{System.unique_integer([:positive])}"
    version = publish!(key)
    on_exit(fn -> cleanup(version.id) end)
    %{key: key, version: version}
  end

  test "the run map: mission, approval, verdict and evidence", ctx do
    ScriptedModel.script!([
      "SYNTHETIC: Harness.Daemons.Pool, range 4100-4199.",
      "SYNTHETIC: Harness.Daemons.Pool allocates ports from 4100."
    ])

    mission = mission!(ctx, [@locator])
    run = start!(mission, ctx.key)

    assert {:ok, :queued} = step(run)
    assert {:ok, :completed} = step(run)

    # The done-condition records what the verdict rests on before it decides;
    # a synthetic check stamped with the environment class stands in for the
    # workspace's checks here.
    :ok = Harness.Mission.Evidence.record(run, [%{"id" => "suite", "environment" => "test"}], nil)

    run = reload(run)

    assert {:ok,
            %{
              id: id,
              agent: agent,
              execution_context: :test,
              mission: mission_map,
              approved_by: approver,
              verdict: verdict,
              evidence: evidence
            }} = Harness.Mission.Explainer.run_map(run.id)

    assert id == run.id
    assert agent == ctx.key
    assert %DateTime{} = Harness.Mission.Explainer.run_map(run.id) |> elem(1) |> Map.get(:at)

    assert %{
             goal_item: "SYNTHETIC-1",
             goal_version: 1,
             approval_digest: digest
           } = mission_map

    assert is_binary(digest) and digest == mission.approval_digest
    assert approver == "owner"
    assert %{"verdict" => "met"} = verdict

    assert [%EntityRef{resource: "mission_evidence", id: _}] = evidence
  end

  test "the explanation: the plan and the verdict address on the steps", ctx do
    ScriptedModel.script!([
      "SYNTHETIC: Harness.Daemons.Pool, range 4100-4199.",
      "SYNTHETIC: Harness.Daemons.Pool allocates ports from 4100."
    ])

    mission = mission!(ctx, [@locator])
    run = start!(mission, ctx.key)

    assert {:ok, :queued} = step(run)
    assert {:ok, :completed} = step(run)
    :ok = Harness.Mission.Evidence.record(run, [%{"id" => "suite", "environment" => "test"}], nil)

    {:ok, explanation} = Harness.Mission.Explainer.explain("answer", run.id, run.id)

    assert %AshProvenance.Explanation{} = explanation
    assert explanation.gaps == []
    refute explanation.bounds.cut?

    assert {:ok, subject} = Address.new(base: @base, type: "answer", id: run.id)
    assert explanation.subject == subject

    # The generation step carries the mission as its plan:
    # `goal_item@goal_version#hash8` (the approval digest's first 8).
    generated =
      Enum.find(explanation.steps, fn step ->
        step.relation == :was_generated_by and step.entity == subject
      end)

    assert %AshProvenance.Plan{} = generated.plan
    assert generated.plan.key == "SYNTHETIC-1"
    assert generated.plan.version == "1"
    assert generated.plan.hash8 == String.slice(mission.approval_digest, 0, 8)

    # The verdict, addressed `<base>/agent_run/<id>#verdict`, generated by the
    # same activity with the verdict as its value, and derived from the
    # recorded evidence.
    {:ok, verdict_address} =
      Address.new(base: @base, type: "agent_run", id: run.id, attribute: "verdict")

    verdict_step =
      Enum.find(explanation.steps, fn step -> step.entity == verdict_address end)

    assert verdict_step.relation == :was_generated_by
    assert {:value, "met"} = verdict_step.value

    assert Enum.any?(explanation.steps, fn step ->
             step.relation == :was_derived_from and step.entity == verdict_address and
               match?(%EntityRef{resource: "mission_evidence"}, step.antecedent)
           end)
  end

  test "a mission run with no recorded verdict is a not_recorded gap", ctx do
    mission = mission!(ctx, [@locator])
    run = start!(mission, ctx.key)

    assert {:ok, explanation} = Harness.Mission.Explainer.explain("answer", run.id, run.id)
    assert [%AshProvenance.Gap{kind: :not_recorded, of: of}] = explanation.gaps

    {:ok, subject} = Address.new(base: @base, type: "answer", id: run.id)
    assert of == subject
  end

  test "a run with no mission gets no plan and no gap", ctx do
    ScriptedModel.script!(["SYNTHETIC: done."])

    run =
      Run
      |> Ash.create!(
        %{agent: ctx.key, input: "SYNTHETIC: which module allocates ports?"},
        action: :start,
        actor: @owner
      )
      |> Harness.RunInvariants.track()

    assert {:ok, %{mission: nil, approved_by: nil}} = Harness.Mission.Explainer.run_map(run.id)

    assert {:ok, explanation} = Harness.Mission.Explainer.explain("answer", run.id, run.id)
    assert explanation.gaps == []

    refute Enum.any?(explanation.steps, &match?(%AshProvenance.Plan{}, &1.plan))

    refute Enum.any?(explanation.steps, fn step ->
             match?(%AshProvenance.Address{type: "agent_run"}, step.entity)
           end)
  end

  # --- helpers ---------------------------------------------------------------

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: answer the question.",
          model_profile: "default",
          toolset: [],
          limits: %{
            max_steps: 20,
            max_tool_calls: 20,
            deadline: 600,
            token_budget: 100_000,
            max_repairs: 2
          },
          output_type: "string"
        },
        action: :create_draft,
        actor: @owner
      )

    {:ok, published} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: @owner
      )

    published
  end

  defp mission!(ctx, criteria) do
    attrs = %{
      goal_item: "SYNTHETIC-1",
      goal_version: 1,
      criteria: criteria,
      criteria_lock: Harness.Mission.Catalogue.criteria_lock(criteria),
      agent_key: ctx.key,
      agent_version_id: ctx.version.id
    }

    {:ok, mission} =
      Mission |> Ash.Changeset.for_create(:define, attrs, actor: @owner) |> Ash.create()

    {:ok, approved} =
      mission
      |> Ash.Changeset.for_update(:approve, %{digest: Approval.digest(mission)}, actor: @owner)
      |> Ash.update()

    approved
  end

  defp start!(mission, key) do
    {:ok, run} =
      Ash.create(
        Run,
        %{
          agent: key,
          input: "SYNTHETIC: which module allocates ports?",
          mission_id: mission.id
        },
        action: :start,
        actor: @owner
      )

    Harness.RunInvariants.track(run)
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: @owner)

  defp reload(run), do: Ash.get!(Run, run.id, actor: @owner)

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp cleanup(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_missions WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
