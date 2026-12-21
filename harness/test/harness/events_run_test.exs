defmodule Harness.EventsRunTest do
  @moduledoc """
  A run taking its turns publishes each recorded step and its status changes (`Harness.Events`).
  The model's replies are scripted; nothing reaches a network. SYNTHETIC data only.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Run.Stepper
  alias Harness.Events
  alias Harness.Events.Event
  alias Harness.Execution.{AgentVersion, Identity, Run}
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

  test "a turn is a step event with the counts, and the end of the run a status change" do
    key = "events-run-#{System.unique_integer([:positive])}"
    version = publish!(key)

    on_exit(fn ->
      id = Ecto.UUID.dump!(version.id)

      for sql <- [
            "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
            "DELETE FROM runs WHERE agent_version_id = $1",
            "DELETE FROM agent_versions WHERE id = $1"
          ],
          do: Harness.Repo.query!(sql, [id])
    end)

    ScriptedModel.script!([{:text, "SYNTHETIC: done"}])

    {:ok, run} =
      Ash.create(Run, %{agent: key, input: "SYNTHETIC: say done"}, action: :start, actor: @owner)

    Events.subscribe(Events.run_topic(run.id))
    id = run.id

    assert {:ok, :completed} = Stepper.step(Run, id, actor: @owner)

    assert_receive %Event{kind: :step, run_id: ^id, data: %{step_count: 1}}
    assert_receive %Event{kind: :run, run_id: ^id, data: %{status: :completed}}
  end

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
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

    {:ok, published} =
      Ash.update(draft, %{authority: %{"type" => "requester"}},
        action: :apply_publish,
        actor: @owner
      )

    published
  end
end
