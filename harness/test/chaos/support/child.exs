# Runs inside each chaos child BEAM (loaded by `Harness.Chaos.Node.start!/3`): the stand-in model
# and the fixture that seeds and observes a run against the child's database.

defmodule Harness.Chaos.StubModel do
  @moduledoc """
  The run's model transport, synthetic. Its reply depends only on the journal it is shown, so a
  restarted BEAM answers exactly as the killed one would have: with no tool result in the
  conversation it asks for a 3-call turn (three `glob`s), and once the results are in it
  answers in text. Chunks stream lazily, so a kill point between chunks is a real one.
  """

  @calls [
    {"call_a", "glob", %{"input" => %{"pattern" => "a.txt"}}},
    {"call_b", "glob", %{"input" => %{"pattern" => "b.txt"}}},
    {"call_c", "glob", %{"input" => %{"pattern" => "c.txt"}}}
  ]

  # The slow turn (`slow_turn: true` to `Harness.Chaos.Node.start!/3`): one `test` call, which
  # `mix test` in the workspace answers, slowly, through the stand-in `mix` the scenario put on `PATH`.
  @slow_call {"call_slow", "test", %{"input" => %{}}}

  def stream_text(model, messages, _opts) do
    slow? = Application.get_env(:harness, :chaos_slow_turn, false)
    calls = if slow?, do: [@slow_call], else: @calls

    {chunks, finish} =
      if Enum.any?(messages, &(Map.get(&1, :role) == :tool)) do
        {[ReqLLM.StreamChunk.text("SYNTHETIC: done")], :stop}
      else
        chunks =
          calls
          |> Enum.with_index()
          |> Enum.map(fn {{id, name, args}, i} ->
            ReqLLM.StreamChunk.tool_call(name, args, %{id: id, index: i})
          end)
          |> Stream.with_index()
          |> Stream.map(fn {chunk, i} ->
            # After the first chunk was consumed by the stepper.
            if i == 1, do: Harness.Faults.point(:after_model_chunk)
            chunk
          end)

        {chunks, :tool_calls}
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

defmodule Harness.Chaos.Fixture do
  @moduledoc "Runs inside a child BEAM: seeds a run, waits for its end, reads its invariants."

  alias Harness.Execution.{AgentVersion, Identity, Run}

  @owner Identity.owner_actor()
  @terminal [:completed, :failed]

  @doc "Writes the child's log to `path` instead of its console."
  def log_to_file(path) do
    :logger.remove_handler(:default)

    :logger.add_handler(:chaos_file, :logger_std_h, %{
      config: %{file: String.to_charlist(path)},
      level: :info,
      formatter:
        {:logger_formatter, %{single_line: true, template: [:time, " ", :level, " ", :msg, "\n"]}}
    })

    :ok
  end

  @doc """
  Publishes an agent, makes a workspace of `root` and starts a run asking for the 3-call turn.
  With `slow_tool: true` the agent has the `test` tool only and the turn is one `test` call (see
  `StubModel`). Returns the run id.
  """
  def start_run!(root, opts \\ []) do
    slow? = Keyword.get(opts, :slow_tool, false)
    key = "chaos-#{System.unique_integer([:positive])}"
    workspace_id = Ecto.UUID.generate()

    Ecto.Adapters.SQL.query!(
      Harness.Repo,
      "INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)",
      [Ecto.UUID.dump!(workspace_id), root, "ready"]
    )

    publish!(key, if(slow?, do: "Harness.ToolCall.kit_test", else: "Harness.ToolCall.kit_glob"))

    {:ok, run} =
      Ash.create(
        Run,
        %{
          agent: key,
          input:
            if(slow?, do: "SYNTHETIC: run the tests", else: "SYNTHETIC: which files are there?"),
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace_id
        },
        action: :start,
        actor: @owner
      )

    run.id
  end

  @mission_criterion %{
    "id" => "SYNTHETIC-1/AC-answer",
    "version" => 1,
    "wording" => "The answer says SYNTHETIC and done.",
    "observe" => [%{"type" => "locator", "expected" => ["SYNTHETIC", "done"]}]
  }

  @doc """
  Publishes an agent, approves a mission with one locator criterion and starts a run under it
  (a mission run: the done-condition is evaluated at the final answer). Returns the run id.
  """
  def start_mission_run!(root) do
    key = "chaos-mission-#{System.unique_integer([:positive])}"
    version = publish!(key, "Harness.ToolCall.kit_glob")
    git_checkout!(root)
    workspace_id = Ecto.UUID.generate()

    Ecto.Adapters.SQL.query!(
      Harness.Repo,
      "INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)",
      [Ecto.UUID.dump!(workspace_id), root, "ready"]
    )

    mission = mission!(key, version)

    {:ok, run} =
      Ash.create(
        Run,
        %{
          agent: key,
          input: "SYNTHETIC: which files are there?",
          mission_id: mission.id,
          subject_type: "Harness.Mission.Workspace",
          subject_id: workspace_id
        },
        action: :start,
        actor: @owner
      )

    run.id
  end

  # A mission workspace is a git checkout: the done-condition's tree and submodule checks
  # read it, and a directory that is not one turns its verdict `not_met`.
  defp git_checkout!(root) do
    {_, 0} =
      System.cmd("/bin/sh", [
        "-c",
        "cd '#{root}' && git init -q && " <>
          "git -c user.email=chaos@example.invalid -c user.name=chaos add -A && " <>
          "git -c user.email=chaos@example.invalid -c user.name=chaos commit -qm init"
      ])

    :ok
  end

  defp mission!(key, version) do
    criteria = [@mission_criterion]

    attrs = %{
      goal_item: "SYNTHETIC-1",
      goal_version: 1,
      criteria: criteria,
      criteria_lock: Harness.Mission.Catalogue.criteria_lock(criteria),
      agent_key: key,
      agent_version_id: version.id
    }

    {:ok, mission} =
      Harness.Execution.Mission
      |> Ash.Changeset.for_create(:define, attrs, actor: @owner)
      |> Ash.create()

    {:ok, approved} =
      mission
      |> Ash.Changeset.for_update(:approve, %{digest: AshAgent.Mission.Approval.digest(mission)},
        actor: @owner
      )
      |> Ash.update()

    approved
  end

  @doc "The run's status and verdict, as the row holds them."
  def verdict(run_id) do
    run = Ash.get!(Run, run_id, actor: @owner)
    %{status: run.status, verdict: run.verdict}
  end

  @doc """
  Waits until the run is `completed` or `failed`: re-reads it whenever a step or a job
  finishes on this BEAM (telemetry), never on a timer. `{:ok, status}`, or `{:timeout, status}`
  once `timeout` ms have passed.
  """
  def await_terminal(run_id, timeout) do
    id = {__MODULE__, make_ref()}
    me = self()

    :ok =
      :telemetry.attach_many(
        id,
        [[:ash_agent, :run, :step, :stop], [:oban, :job, :stop], [:oban, :job, :exception]],
        &__MODULE__.wake/4,
        me
      )

    try do
      loop(run_id, System.monotonic_time(:millisecond) + timeout)
    after
      :telemetry.detach(id)
    end
  end

  @doc false
  def wake(_event, _measurements, _meta, pid), do: send(pid, :chaos_wake)

  defp loop(run_id, deadline) do
    status = status(run_id)

    cond do
      status in @terminal ->
        {:ok, status}

      true ->
        left = deadline - System.monotonic_time(:millisecond)

        receive do
          :chaos_wake -> loop(run_id, deadline)
        after
          max(left, 0) -> {:timeout, status}
        end
    end
  end

  defp status(run_id), do: Ash.get!(Run, run_id, actor: @owner).status

  @doc """
  Waits until every job in `ids` has left `executing`: the rescue plugin cancelled it.
  Returns `{:ok, states}` or `{:timeout, states}`; event-driven (the plugin's telemetry).
  """
  def await_rescue(ids, timeout) do
    id = {__MODULE__, make_ref()}
    me = self()

    :ok = :telemetry.attach(id, [:oban, :plugin, :stop], &__MODULE__.wake/4, me)

    try do
      rescue_loop(ids, System.monotonic_time(:millisecond) + timeout)
    after
      :telemetry.detach(id)
    end
  end

  defp rescue_loop(ids, deadline) do
    states = job_states(ids)

    if Enum.all?(states, fn {_id, state} -> state != "executing" end) do
      {:ok, states}
    else
      receive do
        :chaos_wake -> rescue_loop(ids, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, states}
      end
    end
  end

  defp job_states(ids) do
    %{rows: rows} =
      Ecto.Adapters.SQL.query!(
        Harness.Repo,
        "SELECT id, state FROM oban_jobs WHERE id = ANY($1)",
        [ids]
      )

    Enum.map(rows, fn [id, state] -> {id, state} end)
  end

  @doc """
  Waits until every `{id, worker}` of `orphans` has a younger job of the same worker that
  `completed`: the sweep that the orphan was blocking ran again. Event-driven like `await_terminal/2`.
  """
  def await_resumed(orphans, timeout) do
    id = {__MODULE__, make_ref()}
    me = self()
    :ok = :telemetry.attach(id, [:oban, :job, :stop], &__MODULE__.wake/4, me)

    try do
      resumed_loop(orphans, System.monotonic_time(:millisecond) + timeout)
    after
      :telemetry.detach(id)
    end
  end

  defp resumed_loop(orphans, deadline) do
    pending =
      Enum.reject(orphans, fn {orphan_id, worker} ->
        %{rows: [[n]]} =
          Ecto.Adapters.SQL.query!(
            Harness.Repo,
            "SELECT count(*) FROM oban_jobs WHERE worker = $1 AND id > $2 AND state = 'completed'",
            [worker, orphan_id]
          )

        n > 0
      end)

    if pending == [] do
      :ok
    else
      receive do
        :chaos_wake -> resumed_loop(orphans, deadline)
      after
        max(deadline - System.monotonic_time(:millisecond), 0) -> {:timeout, pending}
      end
    end
  end

  @doc """
  The step journal's headline numbers, for the exactly-once assertions: `{assistant steps,
  tool calls requested, invocations by status}`.
  """
  def journal(run_id) do
    run = Ash.get!(Run, run_id, actor: @owner)

    %{rows: statuses} =
      Ecto.Adapters.SQL.query!(
        Harness.Repo,
        "SELECT status::text, count(*) FROM invocations WHERE run_id = $1 GROUP BY 1",
        [Ecto.UUID.dump!(run_id)]
      )

    %{
      status: run.status,
      step_count: run.step_count,
      tool_call_count: run.tool_call_count,
      lease_epoch: run.lease_epoch,
      invocations: Map.new(statuses, fn [s, n] -> {s, n} end)
    }
  end

  @doc "`Harness.RunInvariants.violations/1`, evaluated in this BEAM against its database."
  def violations(run_id), do: Harness.RunInvariants.violations(run_id)

  defp publish!(key, target) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: look for files.",
          model_profile: "default",
          toolset: [%{"target" => target}],
          limits: %{
            max_steps: 20,
            max_tool_calls: 20,
            deadline: 3600,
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
