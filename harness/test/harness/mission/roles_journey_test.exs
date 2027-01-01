defmodule Harness.Mission.RolesJourneyTest do
  @moduledoc """
  The four-role journey under one mission, end to end: a mission whose agent is the seeded
  `lead` agent, admitted to the `coder`, `reviewer` and `verifier` roles at the versions
  published at define time (`:delegate_to` on `Harness.Mission.Missions.define_and_approve_item/2`,
  stored as the mission's `admitted_agents` with a version pin per role). The scripted lead
  delegates each role in order, folds their answers into its own, and the mission's
  done-condition grades the parent run `met`.

  The list binds: a delegate call for an agent it omits is refused, and one for an admitted
  role whose version it pins is refused after the role re-publishes — the pin is what the
  approval covered, so a later publish of a role is another approval's to admit.

  Scripted model, no network, no workspace: the criteria are locator observations of the
  answer. SYNTHETIC data only.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias Harness.Execution.{AgentVersion, Identity, Invocation, Run}
  alias Harness.Mission.Missions
  alias Harness.Repo
  alias Harness.RunInvariants
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()

  @coder_key "harness.role.coder"
  @reviewer_key "harness.role.reviewer"
  @verifier_key "harness.role.verifier"

  @c1 %{
    "id" => "SYNTHETIC-JOURNEY/AC-module",
    "version" => 1,
    "wording" => "The answer names Harness.Daemons.Pool.",
    "observe" => [%{"type" => "locator", "expected" => ["Harness.Daemons.Pool"]}]
  }

  @c2 %{
    "id" => "SYNTHETIC-JOURNEY/AC-port",
    "version" => 1,
    "wording" => "The answer names the range's first port, 4100.",
    "observe" => [%{"type" => "locator", "expected" => ["4100"]}]
  }

  @item %{
    goal_item: "SYNTHETIC-JOURNEY",
    goal_version: 1,
    goal: "Have the planned change coded, reviewed and verified.",
    prompt: "SYNTHETIC: plan the port work, then have it coded, reviewed and verified.",
    criteria: [@c1, @c2],
    criteria_lock: Harness.Mission.Catalogue.criteria_lock([@c1, @c2]),
    max_prompt_tokens: 60_000,
    max_tool_calls: 30,
    deadline: 600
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

    # The four roles as the seeds publish them: the lead's version is the mission's
    # agent, the others its admitted agents.
    Harness.Dev.Seeds.seed_roles()

    :ok
  end

  test "the lead delegates coder, reviewer and verifier, and the mission grades its fold met" do
    assert {:ok, mission} =
             Missions.define_and_approve_item(@item,
               agent: "harness.role.lead",
               delegate_to: [@coder_key, @reviewer_key, @verifier_key]
             )

    # The approval pins each admitted role at the version published at define time.
    pins =
      Map.new(mission.admitted_agents, fn entry -> {entry["key"], entry["version_id"]} end)

    assert %{
             @coder_key => coder_pin,
             @reviewer_key => reviewer_pin,
             @verifier_key => verifier_pin
           } = pins

    assert coder_pin == published_version(@coder_key).id
    assert reviewer_pin == published_version(@reviewer_key).id
    assert verifier_pin == published_version(@verifier_key).id

    assert {:ok, parent} =
             Missions.start(mission, %{input: @item.prompt, variables: %{"goal" => @item.goal}})

    on_exit(fn -> cleanup(parent.id) end)

    # Each run has its own script (`ScriptedModel.script_for!/2`): the lead's three
    # delegate calls and its fold; each child's one answer.
    ScriptedModel.script_for!(parent.id, [
      {:tools,
       [
         delegate("d1", @coder_key, "SYNTHETIC: make the change", %{
           "goal" => "SYNTHETIC goal",
           "task" => "SYNTHETIC task"
         })
       ]},
      {:tools,
       [
         delegate("d2", @reviewer_key, "SYNTHETIC: review it", %{
           "goal" => "SYNTHETIC goal",
           "change_summary" => "SYNTHETIC change"
         })
       ]},
      {:tools,
       [
         delegate("d3", @verifier_key, "SYNTHETIC: verify it", %{
           "goal" => "SYNTHETIC goal",
           "acceptance" => "SYNTHETIC checks"
         })
       ]},
      # The fold, naming both locators the mission's criteria observe...
      "SYNTHETIC: done. Harness.Daemons.Pool allocates ports from 4100; the change reads well and the checks pass.",
      # ...and the self-check turn's answer, which is the run's last answer — the one the
      # done-condition grades — so it names the locators again.
      "SYNTHETIC: checked. The answer stands: Harness.Daemons.Pool allocates ports from 4100; the change reads well and the checks pass."
    ])

    # A child answers once, then reports in a turn of its own (`AshAgent.Delegation.Report`):
    # its second reply must read as the report, one JSON object whose claims cite its own
    # tool results — these children make none, so every list is empty.
    answers = %{
      @coder_key => [
        "SYNTHETIC: the coder changed Harness.Daemons.Pool to start at 4100.",
        ~s({"summary": "Changed Harness.Daemons.Pool to start at 4100.", "claims": [], "artifacts": [], "checks": []})
      ],
      @reviewer_key => [
        "SYNTHETIC: the change reads well.",
        ~s({"summary": "The change reads well.", "claims": [], "artifacts": [], "checks": []})
      ],
      @verifier_key => [
        "SYNTHETIC: the checks pass.",
        ~s({"summary": "The checks pass.", "claims": [], "artifacts": [], "checks": []})
      ]
    }

    # Delegate → child runs → fold, one role at a time in the order work passes through.
    # A delegated child settles over several engine ticks (`:queued` returns) before its
    # answer; the tick count is the engine's, not the test's.
    for key <- [@coder_key, @reviewer_key, @verifier_key] do
      assert {:ok, :waiting} = step(parent)
      call = ready_call(parent)
      assert {:ok, :dispatched} = Executor.execute(Invocation, call.id, actor: @owner)

      child = Ash.get!(Run, child_id(parent, call), actor: @owner, load: [:agent_role])
      assert child.agent_key == key
      assert child.root_run_id == parent.id

      ScriptedModel.script_for!(child.id, Map.fetch!(answers, key))

      statuses =
        Enum.reduce_while(1..10, [], fn _, seen ->
          case step(child) do
            {:ok, :completed} ->
              {:halt, Enum.reverse([:completed | seen])}

            {:ok, :queued} ->
              {:cont, [:queued | seen]}

            {:ok, :failed} ->
              failed = Ash.get!(Run, child.id, actor: @owner)

              IO.puts(
                "CHILD FAILED (#{key}): class=#{inspect(failed.failure_class)} code=#{inspect(failed.error_code)} seen=#{inspect(seen)} calls=#{inspect(Enum.map(ScriptedModel.calls(child.id), &{&1.n, &1.reply}))}"
              )

              {:halt, Enum.reverse([:failed | seen])}

            other ->
              raise "unexpected child step: #{inspect(other)}"
          end
        end)

      assert List.last(statuses) == :completed
    end

    # The lead's fold completes the mission; the done-condition grades it. The step that
    # consumes the fold may be preceded by engine ticks (`:queued`), as a child's are.
    parent_statuses =
      Enum.reduce_while(1..10, [], fn _, seen ->
        case step(parent) do
          {:ok, :completed} ->
            {:halt, Enum.reverse([:completed | seen])}

          {:ok, :queued} ->
            {:cont, [:queued | seen]}

          {:ok, :waiting} ->
            {:cont, [:waiting | seen]}

          {:ok, :failed} ->
            failed = Ash.get!(Run, parent.id, actor: @owner)

            IO.puts(
              "PARENT FAILED: class=#{inspect(failed.failure_class)} code=#{inspect(failed.error_code)} verdict=#{inspect(failed.verdict)} output=#{inspect(failed.output)}"
            )

            {:halt, Enum.reverse([:failed | seen])}

          other ->
            raise "unexpected parent step: #{inspect(other)}"
        end
      end)

    assert List.last(parent_statuses) == :completed
    parent = Ash.get!(Run, parent.id, actor: @owner, load: [:agent_role])

    assert parent.status == :completed
    assert parent.agent_key == "harness.role.lead"
    assert parent.agent_role == nil
    assert AshAgent.Mission.Verdict.passing?(parent.verdict["verdict"])
    assert Enum.map(parent.verdict["criteria"], & &1["id"]) == [@c1["id"], @c2["id"]]

    children =
      (tree(parent.id) -- [parent.id])
      |> Enum.map(&Ash.get!(Run, &1, actor: @owner))
      # Delegation order, not the read order of `tree/1` (arbitrary without a sort).
      |> Enum.sort_by(& &1.created_on, {:asc, DateTime})

    assert Enum.map(children, & &1.agent_key) == [@coder_key, @reviewer_key, @verifier_key]
    assert RunInvariants.violations(parent) == []
  end

  test "refuses a delegate call for an agent the list omits" do
    outsider = "journey-outsider-#{System.unique_integer([:positive])}"
    publish!(outsider)
    on_exit(fn -> cleanup_versions([outsider]) end)

    ScriptedModel.script!([
      {:tools, [delegate("d1", outsider, "SYNTHETIC: sneak", %{"task" => "SYNTHETIC outsider"})]}
    ])

    assert {:ok, mission} =
             Missions.define_and_approve_item(@item,
               agent: "harness.role.lead",
               delegate_to: [@coder_key]
             )

    assert {:ok, parent} =
             Missions.start(mission, %{input: @item.prompt, variables: %{"goal" => @item.goal}})

    on_exit(fn -> cleanup(parent.id) end)

    assert {:ok, :waiting} = step(parent)
    call = ready_call(parent)
    # A refused delegation is a business refusal: the invocation fails once, never retried,
    # and no child run exists.
    assert {:ok, :failed} = Executor.execute(Invocation, call.id, actor: @owner)

    assert Ash.get!(Invocation, call.id, actor: @owner).status in [:failed, :rejected]
    assert children_of(parent) == []
  end

  test "refuses a delegate call for an admitted role whose pinned version has been re-published" do
    ScriptedModel.script!([
      {:tools,
       [
         delegate("d1", @coder_key, "SYNTHETIC: make the change", %{
           "goal" => "SYNTHETIC goal",
           "task" => "SYNTHETIC task"
         })
       ]}
    ])

    assert {:ok, mission} =
             Missions.define_and_approve_item(@item,
               agent: "harness.role.lead",
               delegate_to: [@coder_key]
             )

    assert {:ok, parent} =
             Missions.start(mission, %{input: @item.prompt, variables: %{"goal" => @item.goal}})

    on_exit(fn -> cleanup(parent.id) end)

    # A new draft of the coder role is published: the version a delegate call binds is now
    # another one, and the approval's pin still names the one it covered. (`register_from_code`
    # would dedupe an unchanged declaration, so the re-publish is manual.)
    old_pin = published_version(@coder_key).id

    AgentVersion
    |> Ash.create!(
      %{
        key: @coder_key,
        instructions: "SYNTHETIC: answer, second edition.",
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
    |> Ash.update!(%{authority: %{"type" => "requester"}}, action: :apply_publish, actor: @owner)

    assert published_version(@coder_key).id != old_pin

    assert {:ok, :waiting} = step(parent)
    call = ready_call(parent)
    assert {:ok, :failed} = Executor.execute(Invocation, call.id, actor: @owner)

    assert Ash.get!(Invocation, call.id, actor: @owner).status in [:failed, :rejected]
    assert children_of(parent) == []
  end

  # --- helpers ------------------------------------------------------------------------------

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Harness.Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

  defp published_version(key) do
    AgentVersion
    |> Ash.Query.filter(key == ^key and status == :published)
    |> Ash.Query.sort(version: :desc)
    |> Ash.Query.limit(1)
    |> Ash.read_one!(authorize?: false)
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: @owner)

  defp calls(run) do
    Invocation
    |> Ash.Query.filter(run_id == ^run.id)
    |> Ash.Query.sort(step_seq: :asc)
    |> Ash.read!(actor: @owner)
  end

  defp ready_call(parent) do
    parent
    |> calls()
    |> Enum.find(&(&1.status == :ready))
  end

  defp child_id(parent, call) do
    id = parent.id

    Run
    |> Ash.Query.filter(parent_run_id == ^id and delegated_by_id == ^call.id)
    |> Ash.read_one!(actor: @owner)
    |> Map.fetch!(:id)
  end

  defp children_of(parent) do
    id = parent.id

    Run |> Ash.Query.filter(parent_run_id == ^id) |> Ash.read!(actor: @owner)
  end

  defp tree(root_id) do
    Run
    |> Ash.Query.filter(root_run_id == ^root_id)
    |> Ash.read!(actor: @owner)
    |> Enum.map(& &1.id)
  end

  defp delegate(id, key, task, variables) do
    {id, "delegate",
     %{
       "input" => %{
         "agent" => key,
         "task" => task,
         "tools" => ["read"],
         "variables" => variables
       }
     }}
  end

  defp publish!(key) do
    AgentVersion
    |> Ash.create!(
      %{
        key: key,
        instructions: "SYNTHETIC: answer.",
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
    |> Ash.update!(%{authority: %{"type" => "requester"}}, action: :apply_publish, actor: @owner)
  end

  defp cleanup(root_id) do
    ids = Enum.map(tree(root_id), &Ecto.UUID.dump!/1)

    for sql <- [
          "DELETE FROM agent_steps WHERE run_id = ANY($1)",
          "DELETE FROM agent_invocations WHERE run_id = ANY($1)",
          "DELETE FROM runs WHERE id = ANY($1)"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [ids])
    end

    Ecto.Adapters.SQL.query(
      Repo,
      "DELETE FROM agent_missions WHERE goal_item = 'SYNTHETIC-JOURNEY'"
    )
  end

  defp cleanup_versions(keys) do
    for sql <- [
          "DELETE FROM runs WHERE agent_version_id IN (SELECT id FROM agent_versions WHERE key = ANY($1))",
          "DELETE FROM agent_invocations WHERE agent_version_id IN (SELECT id FROM agent_versions WHERE key = ANY($1))",
          "DELETE FROM agent_missions WHERE agent_version_id IN (SELECT id FROM agent_versions WHERE key = ANY($1))",
          "DELETE FROM agent_versions WHERE key = ANY($1)"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [keys])
    end
  end
end
