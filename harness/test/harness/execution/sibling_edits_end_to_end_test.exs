defmodule Harness.Execution.SiblingEditsEndToEndTest.ScriptedModel do
  @moduledoc """
  Stands in for the guarded transport as a step's `req_llm:` module, answering with scripted tool
  calls or text. Synthetic only; nothing reaches a network.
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
    reply =
      Agent.get_and_update(__MODULE__, fn
        [reply | rest] -> {reply, rest}
        [] -> {{:text, "SYNTHETIC: the script ran out"}, []}
      end)

    {chunks, finish} =
      case reply do
        {:tools, calls} ->
          chunks =
            calls
            |> Enum.with_index()
            |> Enum.map(fn {{id, name, arguments}, i} ->
              ReqLLM.StreamChunk.tool_call(name, arguments, %{id: id, index: i})
            end)

          {chunks, :tool_calls}

        {:text, text} ->
          {[ReqLLM.StreamChunk.text(text)], :stop}
      end

    {:ok, handle} =
      ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
        %{usage: %{input_tokens: 40, output_tokens: 8}, finish_reason: finish}
      end)

    {:ok,
     %ReqLLM.StreamResponse{
       stream: chunks,
       metadata_handle: handle,
       cancel: fn -> :ok end,
       model: model,
       context: ReqLLM.Context.new(messages)
     }}
  end
end

defmodule Harness.Execution.SiblingEditsEndToEndTest do
  @moduledoc """
  The whole governed path for sibling edits: a scripted model
  sends three `apply_edit` calls for one file in ONE turn, all with the digest of its one read;
  the real stepper requests one invocation each, and the vendor executor runs them concurrently
  (as the Oban `execute` jobs do). The invocation key the executor hands the action carries the
  turn, so the later calls are siblings: all three land, and the journaled results say whom they
  followed. Nothing reaches a network.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Run.Stepper
  alias AshAgentTools.Kit
  alias Harness.Execution.{AgentVersion, Identity, Invocation, Run}
  alias Harness.Execution.SiblingEditsEndToEndTest.ScriptedModel
  alias Harness.Repo

  @owner Identity.owner_actor()
  @text "alpha = 1\nbeta = 1\ngamma = 1\n"

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)

    unless table?("invocations") do
      raise "harness test database is not migrated (invocations missing): run `mix ecto.migrate`"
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

    root = Harness.TestTmp.dir("sibling-e2e")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "n.txt"), @text)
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

    key = "sibling-e2e-#{System.unique_integer([:positive])}"
    version = publish!(key)

    on_exit(fn ->
      cleanup(version.id, workspace_id)
      File.rm_rf!(root)
    end)

    %{key: key, root: root, workspace_id: workspace_id}
  end

  test "three same-turn edits of one file, run concurrently, all land and name their siblings", %{
    key: key,
    root: root,
    workspace_id: workspace_id
  } do
    digest = Kit.digest(@text)

    edit = fn id, x ->
      {id, "apply_edit",
       %{
         "input" => %{
           "path" => "n.txt",
           "digest" => digest,
           "old_text" => "#{x} = 1",
           "new_text" => "#{x} = 2"
         }
       }}
    end

    ScriptedModel.script!([
      {:tools, [edit.("call_a", "alpha"), edit.("call_b", "beta"), edit.("call_c", "gamma")]},
      {:text, "SYNTHETIC: done"}
    ])

    run = start!(key, workspace_id)
    assert {:ok, status} = step(run)
    assert status in [:waiting, :queued]

    rows = invocations(run)
    assert length(rows) == 3
    assert Enum.all?(rows, &(&1.status == :ready)), inspect(Enum.map(rows, & &1.status))

    # the keys carry the turn the three calls share
    assert [step_seq] = rows |> Enum.map(& &1.step_seq) |> Enum.uniq()
    assert Enum.all?(rows, &String.starts_with?(&1.invocation_key, "run:#{run.id}:#{step_seq}:"))

    outcomes =
      rows
      |> Task.async_stream(
        fn row -> AshAgent.Invocation.Executor.execute(Invocation, row.id, actor: @owner) end,
        max_concurrency: 3,
        timeout: 60_000
      )
      |> Enum.map(fn {:ok, outcome} -> outcome end)

    assert Enum.all?(outcomes, &match?({:ok, _}, &1)), inspect(outcomes)

    done = invocations(run)
    assert Enum.map(done, & &1.status) == [:succeeded, :succeeded, :succeeded]

    assert File.read!(Path.join(root, "n.txt")) == "alpha = 2\nbeta = 2\ngamma = 2\n"

    # the journal's rows: the first to run followed nobody; each later one followed those before it
    %{rows: journaled} =
      Ecto.Adapters.SQL.query!(
        Repo,
        "SELECT result FROM tool_calls WHERE run_id = $1 AND tool = 'apply_edit'",
        [Ecto.UUID.dump!(run.id)]
      )

    followed =
      for [text] <- journaled do
        %{"ok" => true, "result" => result} = Jason.decode!(text)
        length(result["rebased_over"] || [])
      end

    assert Enum.sort(followed) == [0, 1, 2]
  end

  defp publish!(key) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: edit files.",
          model_profile: "default",
          toolset: [%{"target" => "Harness.ToolCall.kit_apply_edit"}],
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

  defp start!(key, workspace_id) do
    {:ok, run} =
      Ash.create(
        Run,
        %{
          agent: key,
          input: "SYNTHETIC: edit the file.",
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace_id
        },
        action: :start,
        actor: @owner
      )

    Harness.RunInvariants.track(run)
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: @owner)

  defp invocations(run) do
    run_id = run.id

    Invocation
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(invocation_key: :asc)
    |> Ash.read!(actor: @owner)
  end

  defp table?(name) do
    case Ecto.Adapters.SQL.query(Repo, "SELECT to_regclass($1)::text", [name]) do
      {:ok, %{rows: [[found]]}} -> found != nil
      _ -> false
    end
  end

  defp cleanup(version_id, workspace_id) do
    id = Ecto.UUID.dump!(version_id)

    for {sql, param} <- [
          {"DELETE FROM tool_calls WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM runs WHERE agent_version_id = $1", id},
          {"DELETE FROM agent_versions WHERE id = $1", id},
          {"DELETE FROM workspaces WHERE id = $1", Ecto.UUID.dump!(workspace_id)}
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [param])
    end
  end
end
