defmodule Harness.Execution.NulToolCallTest.ScriptedModel do
  @moduledoc """
  Stands in for the guarded transport as a step's `req_llm:` module, answering with scripted tool
  calls or text. Synthetic only; nothing reaches a network.

    * `{:tools, [{id, name, arguments}]}`: the model calls those tools;
    * `{:text, text}`: the model answers.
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

defmodule Harness.Execution.NulToolCallTest do
  @moduledoc """
  A NUL character (`\\u0000`) in a model's tool call used to fail the whole run: PostgreSQL cannot
  store it, the invocation write was refused, and the stepper failed the run as `permanent`
  (`error`) with no cause recorded. This is the harness end to end, on the ash_agent that
  refuses such a call at request time (and answers a malformed one), with the harness's own
  runtime callbacks (the loop guards) in the path: the call is refused, the model is told, and the
  run goes on. The model's replies are scripted; nothing reaches a network.

  Raises when the test database is not migrated.
  """
  use ExUnit.Case, async: false

  require Ash.Query

  alias AshAgent.Run.Stepper
  alias Harness.Execution.{AgentVersion, Identity, Invocation, Run}
  alias Harness.Execution.NulToolCallTest.ScriptedModel
  alias Harness.Repo

  @owner Identity.owner_actor()
  @nul <<0>>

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

    key = "nul-test-#{System.unique_integer([:positive])}"
    version = publish!(key)
    on_exit(fn -> cleanup(version.id) end)
    %{key: key}
  end

  test "a NUL in a glob pattern is refused at request time; the model is told and the run completes",
       %{key: key} do
    ScriptedModel.script!([
      {:tools, [{"call_nul", "glob", %{"input" => %{"pattern" => "lib/" <> @nul <> "*.ex"}}}]},
      {:text, "SYNTHETIC: done"}
    ])

    run = start!(key)

    # The call is refused when it is requested; the run waits one step, then reads the refusal.
    assert {:ok, status} = step(run)
    assert status in [:waiting, :queued]

    [row] = invocations(run)
    assert row.status == :rejected
    assert row.error_code =~ "pattern contains a NUL character"

    # The row is stored with the NUL marked as visible text, so the refusal itself could be written.
    assert row.args["pattern"] == "lib/\\u0000*.ex"

    assert {:ok, :completed} = step(run)
    assert %{status: :completed} = reload(run)
  end

  test "a malformed input that also holds a NUL is answered, not fatal", %{key: key} do
    ScriptedModel.script!([
      {:tools, [{"call_str", "glob", %{"input" => ~s({"pattern": "lib/#{@nul}*.ex"})}}]},
      {:text, "SYNTHETIC: done"}
    ])

    run = start!(key)

    # A string for `input` is answered at once; no invocation is written, and the run goes on.
    assert {:ok, :queued} = step(run)
    assert invocations(run) == []
    assert {:ok, :completed} = step(run)
    assert %{status: :completed} = reload(run)
  end

  test "flat arguments that hold a NUL are read as inputs, then refused for the NUL", %{key: key} do
    ScriptedModel.script!([
      {:tools, [{"call_flat", "glob", %{"pattern" => "lib/" <> @nul <> "*.ex"}}]},
      {:text, "SYNTHETIC: done"}
    ])

    run = start!(key)
    assert {:ok, status} = step(run)
    assert status in [:waiting, :queued]

    [row] = invocations(run)
    assert row.status == :rejected
    assert row.error_code =~ "NUL"

    assert {:ok, :completed} = step(run)
    assert %{status: :completed} = reload(run)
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
      Ash.create(Run, %{agent: key, input: "SYNTHETIC: which files are under lib?"},
        action: :start,
        actor: @owner
      )

    Harness.RunInvariants.track(run)
  end

  defp step(run), do: Stepper.step(Run, run.id, actor: @owner)

  defp reload(run), do: Ash.get!(Run, run.id, actor: @owner)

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

  defp cleanup(version_id) do
    id = Ecto.UUID.dump!(version_id)

    for sql <- [
          "DELETE FROM invocations WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM agent_steps WHERE run_id IN (SELECT id FROM runs WHERE agent_version_id = $1)",
          "DELETE FROM runs WHERE agent_version_id = $1",
          "DELETE FROM agent_versions WHERE id = $1"
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [id])
    end
  end
end
