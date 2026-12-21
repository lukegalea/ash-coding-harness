defmodule Harness.Execution.RolesTest do
  @moduledoc """
  The four roles as agents declared in code, published by the seeds; a run's role; and a child
  run of a role started through `AshAgent.Delegation`, narrowed to tools its parent holds. The
  model's replies are scripted; nothing reaches a network. SYNTHETIC data only.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Invocation.Executor
  alias AshAgent.Run.Stepper
  alias Harness.Dev.Seeds
  alias Harness.Execution.{AgentVersion, Identity, Invocation, Roles, Run}
  alias Harness.Repo
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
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
    :ok
  end

  describe "the four roles" do
    test "are four agents with a key each, in the order work passes through them" do
      assert Enum.map(Roles.agents(), & &1.key()) ==
               for(role <- ~w(planner coder reviewer verifier), do: "harness.role.#{role}")

      assert Enum.map(Roles.agents(), & &1.role()) == [:planner, :coder, :reviewer, :verifier]
    end

    test "the role that only reads gets a smaller bound than the one that changes things" do
      limits = fn role -> Roles.agent(role).__agent__().limits end

      assert limits.(:planner)[:max_steps] < limits.(:coder)[:max_steps]
      assert limits.(:reviewer)[:token_budget] < limits.(:coder)[:token_budget]
    end

    test "a reading role holds no tool that changes a file" do
      for role <- [:planner, :reviewer, :verifier] do
        tools = Roles.agent(role).__agent__().tools
        refute {Harness.ToolCall, :kit_apply_edit} in tools
        refute {Harness.ToolCall, :kit_write} in tools
        refute {Harness.ToolCall, :kit_shell} in tools
      end

      assert {Harness.ToolCall, :kit_apply_edit} in Roles.agent(:coder).__agent__().tools
    end

    test "an agent key says its role: a role key, or one of the open-ended coder versions" do
      assert Roles.role("harness.role.verifier") == :verifier
      assert Roles.role("coder") == :coder
      assert Roles.role("coder-p3") == :coder
      assert Roles.role("something-else") == nil
      assert Roles.role(nil) == nil
    end

    test "the seeds publish them, and publish them again as the same versions" do
      first = Seeds.seed_roles()
      second = Seeds.seed_roles()

      assert Enum.map(first, & &1.key) == Enum.map(Roles.agents(), & &1.key())
      assert Enum.all?(first, &(&1.status == :published))
      assert Enum.map(first, & &1.id) == Enum.map(second, & &1.id)
    end
  end

  describe "a run's role" do
    test "is the role of its agent, and nil for an agent that plays none" do
      Seeds.seed_roles()
      other = publish!("roles-other-#{System.unique_integer([:positive])}", [])

      on_exit(fn -> cleanup_versions([other.id]) end)

      reviewer =
        Ash.create!(
          Run,
          %{
            agent: "harness.role.reviewer",
            input: "SYNTHETIC",
            variables: %{"goal" => "SYNTHETIC", "change_summary" => "SYNTHETIC"}
          },
          action: :start,
          actor: @owner
        )

      plain = start!(other.key, "SYNTHETIC")

      assert [%{agent_role: :reviewer}] = load_role([reviewer])
      assert [%{agent_role: nil}] = load_role([plain])
      on_exit(fn -> delete_runs([reviewer.id, plain.id]) end)
    end
  end

  describe "a child run of a role" do
    setup do
      Seeds.seed_roles()

      parent_version =
        publish!("roles-lead-#{System.unique_integer([:positive])}", [
          %{"target" => "Harness.ToolCall.kit_read"},
          %{"target" => "Harness.ToolCall.kit_grep"},
          %{"target" => "Harness.ToolCall.kit_glob"},
          %{"target" => "Harness.Execution.Run.delegate"}
        ])

      parent = start!(parent_version.key, "SYNTHETIC: have the change reviewed")

      on_exit(fn ->
        delete_runs(tree(parent.id))
        cleanup_versions([parent_version.id])
      end)

      %{parent: parent}
    end

    test "is started by delegate, narrowed to the tools asked for and its parent's budget", %{
      parent: parent
    } do
      ScriptedModel.script!([{:tools, [delegate("d1", %{"tools" => ["read"]})]}])
      assert {:ok, :waiting} = Stepper.step(Run, parent.id, actor: @owner)
      [call] = calls(parent)
      assert {:ok, :dispatched} = Executor.execute(Invocation, call.id, actor: @owner)

      child = Ash.get!(Run, child_id(parent), actor: @owner, load: [:agent_role])

      assert child.agent_key == "harness.role.reviewer"
      assert child.agent_role == :reviewer
      assert child.parent_run_id == parent.id
      assert child.root_run_id == parent.id
      assert child.delegated_by_id == call.id
      assert [%{"target" => "Harness.ToolCall.kit_read"}] = child.delegation["tools"]

      assert %{"prompt_tokens" => _, "output_tokens" => _, "tool_calls" => _} =
               child.delegation["grant"]

      parent = Ash.get!(Run, parent.id, actor: @owner)
      assert map_size(parent.delegated["held"]) == 1
    end

    test "is refused a tool its parent does not hold", %{parent: parent} do
      ScriptedModel.script!([{:tools, [delegate("d1", %{"tools" => ["write"]})]}])
      assert {:ok, :waiting} = Stepper.step(Run, parent.id, actor: @owner)
      [call] = calls(parent)

      Executor.execute(Invocation, call.id, actor: @owner)

      assert Ash.get!(Invocation, call.id, actor: @owner).status in [:failed, :rejected]
      assert children(parent) == []
    end
  end

  # --- helpers -----------------------------------------------------------------------------

  defp delegate(id, input) do
    {id, "delegate",
     %{
       "input" =>
         Map.merge(
           %{
             "agent" => "harness.role.reviewer",
             "task" => "SYNTHETIC: review the change",
             "tools" => ["read"],
             "variables" => %{"goal" => "SYNTHETIC goal", "change_summary" => "SYNTHETIC change"}
           },
           input
         )
     }}
  end

  defp calls(run) do
    run_id = run.id

    Invocation
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(step_seq: :asc)
    |> Ash.read!(actor: @owner)
  end

  defp children(run) do
    id = run.id
    Run |> Ash.Query.filter(parent_run_id == ^id) |> Ash.read!(actor: @owner)
  end

  defp child_id(run), do: run |> children() |> hd() |> Map.fetch!(:id)

  defp tree(root_id) do
    id = root_id

    ids =
      Run |> Ash.Query.filter(root_run_id == ^id) |> Ash.read!(actor: @owner) |> Enum.map(& &1.id)

    [root_id | ids]
  end

  defp load_role(runs), do: Ash.load!(runs, :agent_role, actor: @owner)

  defp start!(key, input),
    do: Ash.create!(Run, %{agent: key, input: input}, action: :start, actor: @owner)

  defp publish!(key, toolset) do
    AgentVersion
    |> Ash.create!(
      %{
        key: key,
        instructions: "SYNTHETIC: lead.",
        model_profile: "default",
        toolset: toolset,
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

  defp delete_runs(ids) do
    ids = Enum.map(ids, &Ecto.UUID.dump!/1)

    for sql <- [
          "DELETE FROM invocations WHERE run_id = ANY($1)",
          "DELETE FROM tool_calls WHERE run_id = ANY($1)",
          "DELETE FROM agent_steps WHERE run_id = ANY($1)",
          "DELETE FROM runs WHERE id = ANY($1)"
        ],
        do: Repo.query!(sql, [ids])
  end

  defp cleanup_versions(ids) do
    ids = Enum.map(ids, &Ecto.UUID.dump!/1)

    for sql <- [
          "DELETE FROM agent_versions WHERE id = ANY($1)"
        ],
        do: Repo.query!(sql, [ids])
  end
end
