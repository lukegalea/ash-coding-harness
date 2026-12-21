defmodule Harness.Execution.RunReadingsTest do
  @moduledoc """
  How a run is doing, read from the harness's own rows (`Harness.Execution.RunReadings`, over the
  package's gatherer): a stepped run reads from its recorded turn, one whose lease lapsed reads as
  stalled, an id that is no run has no entry and a reader who is not the owner is refused. What each fact means is tested in the package.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  alias AshAgent.Run.Stepper
  alias Harness.Execution.{AgentVersion, Identity, Run, RunReadings}
  alias Harness.TestSupport.ScriptedModel
  alias Harness.Repo

  @owner Identity.owner_actor()

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    case Ecto.Adapters.SQL.query(Repo, "SELECT created_on FROM runs LIMIT 0") do
      {:ok, _} ->
        :ok

      _ ->
        raise "harness test database is not migrated (runs.created_on missing): run `mix ecto.migrate`"
    end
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

    key = "readings-test-#{System.unique_integer([:positive])}"
    version = publish!(key)
    on_exit(fn -> cleanup(version.id) end)
    %{key: key}
  end

  test "a run that took a turn is read from it, and is not stalled", ctx do
    ScriptedModel.script!(["SYNTHETIC: one."])
    run = start!(ctx.key)

    assert {:ok, :completed} = Stepper.step(Run, run.id, actor: @owner)

    assert {:ok, readings} = RunReadings.read([run.id])
    reading = readings[run.id]

    assert reading.run_id == run.id
    assert reading.agent_key == ctx.key
    assert reading.reading == :completed
    assert reading.children == []
  end

  test "a running run whose lease lapsed is stalled, and the reason names the lease", ctx do
    run = start!(ctx.key)
    lapsed = DateTime.add(DateTime.utc_now(), -900)

    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE runs SET status = 'running', lease_expires_at = $1, created_on = $1, modified_on = $1 WHERE id = $2",
      [lapsed, Ecto.UUID.dump!(run.id)]
    )

    assert {:ok, readings} = RunReadings.read([run.id])
    assert readings[run.id].reading == :stalled
    assert :lease_expired in Enum.map(readings[run.id].reasons, & &1.code)
  end

  test "a child is read beside its parent, and a pause above it reaches it", ctx do
    parent = start!(ctx.key)
    child = start!(ctx.key)
    paused = DateTime.add(DateTime.utc_now(), -30)

    Ecto.Adapters.SQL.query!(
      Repo,
      "UPDATE runs SET parent_run_id = $1, root_run_id = $1 WHERE id = $2",
      [Ecto.UUID.dump!(parent.id), Ecto.UUID.dump!(child.id)]
    )

    Ecto.Adapters.SQL.query!(Repo, "UPDATE runs SET paused_at = $1 WHERE id = $2", [
      paused,
      Ecto.UUID.dump!(parent.id)
    ])

    assert {:ok, readings} = RunReadings.read([parent.id, child.id])
    assert readings[parent.id].reading == :paused
    assert [%{run_id: child_id}] = readings[parent.id].children
    assert child_id == child.id
    assert readings[child.id].reading == :paused
    assert :paused_above in Enum.map(readings[child.id].reasons, & &1.code)
  end

  test "an id that is no run has no entry" do
    assert {:ok, readings} = RunReadings.read([Ecto.UUID.generate()])
    assert readings == %{}
  end

  test "a reader who is not the owner is refused, and learns nothing", ctx do
    run = start!(ctx.key)

    assert {:error, %Ash.Error.Forbidden{}} =
             RunReadings.read([run.id], actor: %{id: "stranger", type: :person, roles: []})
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

  defp start!(key) do
    {:ok, run} =
      Ash.create(Run, %{agent: key, input: "SYNTHETIC: which module allocates ports?"},
        action: :start,
        actor: @owner
      )

    Harness.RunInvariants.track(run)
  end

  defp cleanup(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
