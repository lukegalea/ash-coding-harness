# Fixtures for tests that drive a real run with a scripted model (test/properties/run_machine_test.exs and
# reap_deadline_test.exs). Required by those files; not loaded by test_helper.exs.
defmodule Harness.TestSupport.RunMachine do
  @moduledoc """
  A published agent version whose only tool is `glob`, a workspace row over a scratch directory holding `a.txt`, and the
  suite's shared scripted model (`Harness.TestSupport.ScriptedModel`; `ScriptedModel.calls/0` counts what it was asked). `fixture!/0` is for a `setup_all` (it registers its own cleanup, including the
  restore of the runtime's model); `start!/1` and `cleanup/1` are per case. Nothing reaches a network.
  """

  alias Harness.Execution.{AgentVersion, Identity, Run}
  alias Harness.Repo

  @owner Identity.owner_actor()

  @doc "The reply of a model turn of `n` parallel `glob` calls, ids `t<turn>c<i>`."
  def tool_turn(turn, n),
    do:
      {:tools,
       for(i <- 1..n, do: {call_id(turn, i), "glob", %{"input" => %{"pattern" => "a.txt"}}})}

  def call_id(turn, i), do: "t#{turn}c#{i}"

  @doc """
  Boots the app, points the run's model at the scripted model, makes the workspace and the published version. Returns
  `%{key: agent key, workspace_id: id}`. Raises when the test database is not migrated.
  """
  def fixture! do
    {:ok, _} = Application.ensure_all_started(:harness)

    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass('invocations')::text", []) do
      {:ok, %{rows: [[found]]}} when found != nil ->
        :ok

      _ ->
        raise "harness test database is not migrated (invocations missing): run `mix ecto.migrate`"
    end

    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, Harness.TestSupport.ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    root = Harness.TestTmp.dir("run-machine")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "a.txt"), "a\n")
    workspace_id = Ecto.UUID.generate()

    Ecto.Adapters.SQL.query!(
      Repo,
      "INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)",
      [
        Ecto.UUID.dump!(workspace_id),
        root,
        "ready"
      ]
    )

    key = "run-machine-#{System.unique_integer([:positive])}"
    version = publish!(key)

    ExUnit.Callbacks.on_exit(fn ->
      Application.put_env(:harness, Harness.AgentRuntime, runtime)

      Ecto.Adapters.SQL.query(Repo, "DELETE FROM agent_versions WHERE id = $1", [
        Ecto.UUID.dump!(version.id)
      ])

      Ecto.Adapters.SQL.query(Repo, "DELETE FROM workspaces WHERE id = $1", [
        Ecto.UUID.dump!(workspace_id)
      ])

      File.rm_rf!(root)
    end)

    %{key: key, workspace_id: workspace_id}
  end

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: look for files.",
          model_profile: "default",
          toolset: [%{"target" => "Harness.ToolCall.kit_glob"}],
          limits: %{
            max_steps: 20,
            max_tool_calls: 40,
            deadline: 3600,
            token_budget: 1_000_000,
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

  @doc "Starts a run of the fixture's agent."
  def start!(%{key: key, workspace_id: workspace_id}) do
    {:ok, run} =
      Ash.create(
        Run,
        %{
          agent: key,
          input: "SYNTHETIC: which files are there?",
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace_id
        },
        action: :start,
        actor: @owner
      )

    run
  end

  @doc "Deletes everything a run wrote (the version and workspace live for the module)."
  def cleanup(run_id) do
    id = Ecto.UUID.dump!(run_id)

    for sql <- [
          "DELETE FROM oban_jobs WHERE args->'primary_key'->>'id' = $1::uuid::text OR " <>
            "args->'primary_key'->>'id' IN (SELECT id::text FROM invocations WHERE run_id = $1)",
          "DELETE FROM tool_calls WHERE run_id = $1",
          "DELETE FROM invocations WHERE run_id = $1",
          "DELETE FROM agent_steps WHERE run_id = $1",
          "DELETE FROM runs WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
