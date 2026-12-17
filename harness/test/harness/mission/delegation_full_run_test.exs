defmodule Harness.Mission.DelegationFullRunTest do
  @moduledoc """
  The two-child fan-out, end to end: `Delegation.fanout_item/4` defines and approves two
  child missions over one synthetic parent's criteria subsets, starts one run per child
  (scripted model, no workspace — the criteria are locator observations of the answer),
  and stepping each child through the real engine completes both with met verdicts, whose
  fold through `Harness.Mission.Delegation.verdict/1` is the parent's `met`. The child
  missions carry exactly their subsets with fresh locks, and every run passes the run
  invariants at rest.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Run.Stepper
  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Mission.{Catalogue, Delegation}
  alias Harness.Repo
  alias Harness.RunInvariants
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()

  @c1 %{
    "id" => "SYNTHETIC-DELEGATE/AC-module",
    "version" => 1,
    "wording" => "The answer names Harness.Daemons.Pool.",
    "observe" => [%{"type" => "locator", "expected" => ["Harness.Daemons.Pool"]}]
  }

  @c2 %{
    "id" => "SYNTHETIC-DELEGATE/AC-port",
    "version" => 1,
    "wording" => "The answer names the range's first port, 4100.",
    "observe" => [%{"type" => "locator", "expected" => ["4100"]}]
  }

  @parent %{
    goal_item: "SYNTHETIC-DELEGATE",
    goal_version: 1,
    goal: "Answer the delegated questions.",
    prompt: "SYNTHETIC: which module allocates ports, and from which number?",
    criteria: [@c1, @c2],
    criteria_lock: Catalogue.criteria_lock([@c1, @c2]),
    max_prompt_tokens: 40_000,
    max_tool_calls: 20,
    deadline: 600,
    write_scope: %{"paths" => [], "actions" => []}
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

    key = "delegate-test-#{System.unique_integer([:positive])}"
    version = publish!(key)
    on_exit(fn -> cleanup(version.id) end)
    %{key: key, version: version}
  end

  test "two children over one parent's criteria subsets complete and fold to the parent's met",
       %{key: key} do
    # The turn order is the test's: child a's answer, child b's answer, then each child's
    # self-check turn. Each first answer satisfies its own child's locator only.
    ScriptedModel.script!([
      "SYNTHETIC: Harness.Daemons.Pool allocates them.",
      "SYNTHETIC: the range starts at 4100.",
      "SYNTHETIC: Harness.Daemons.Pool allocates them.",
      "SYNTHETIC: the range starts at 4100."
    ])

    assert {:ok, children} =
             Delegation.fanout_item(
               @parent,
               %{"module" => [@c1["id"]], "port" => [@c2["id"]]},
               %{
                 "module" => %{input: "SYNTHETIC: which module allocates ports?"},
                 "port" => %{input: "SYNTHETIC: which number does the range start at?"}
               },
               agent: key,
               weights: %{"module" => 2, "port" => 1}
             )

    # The declared weights reach the stored missions (the option is not a mission attribute):
    # 20 tool calls divide 2:1, the remainder to the first child.
    assert {children["module"].mission.max_tool_calls, children["port"].mission.max_tool_calls} ==
             {14, 6}

    # The children's missions carry exactly their subset, with a lock over just those
    # entries — not the parent's lock.
    assert Enum.map(children["module"].mission.criteria, & &1["id"]) == [@c1["id"]]
    assert Enum.map(children["port"].mission.criteria, & &1["id"]) == [@c2["id"]]
    assert children["module"].mission.criteria_lock != @parent.criteria_lock
    assert children["module"].mission.criteria_lock == Catalogue.criteria_lock([@c1])

    assert {:ok, :queued} = step(children["module"].run)
    assert {:ok, :queued} = step(children["port"].run)

    assert {:ok, :completed} = step(children["module"].run)
    assert {:ok, :completed} = step(children["port"].run)

    settled = Delegation.await(children, reader: &reload/1, poll_ms: 1)

    assert %{
             "verdict" => "met",
             "counts" => %{"total" => 2, "passing" => 2},
             "children" => rows
           } = Delegation.verdict(settled)

    assert %{"key" => "module", "verdict" => "met", "settled" => true} = hd(rows)

    for {key, child} <- settled do
      run = Ash.get!(Run, child.run.id, actor: @owner)
      assert run.status == :completed
      assert AshAgent.Mission.Verdict.passing?(run.verdict["verdict"])
      assert [entry] = run.verdict["criteria"]
      assert entry["verdict"] == "met"
      assert entry["id"] == if(key == "module", do: @c1["id"], else: @c2["id"])
      assert RunInvariants.violations(run) == []
    end
  end

  # -- fixtures --------------------------------------------------------------

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Harness.Repo, "SELECT to_regclass('#{name}')") do
      {:ok, %{rows: [[nil]]}} -> false
      {:ok, _} -> true
      _ -> false
    end
  rescue
    _ -> false
  end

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

  defp step(run), do: Stepper.step(Run, run.id, actor: @owner)

  defp reload(id), do: Ash.get!(Run, id, actor: @owner)
end
