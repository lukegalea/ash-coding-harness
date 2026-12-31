# Layer (b) of the test suite (docs/design/test-suite/engine.md): runs driven by the REAL Oban engine. Loaded by
# test_helper.exs.
defmodule Harness.EngineCase do
  @moduledoc """
  A case template for tests that start a run and let the engine take it: real queues, the advisory lock
  behind Oban's unique inserts, the stager and the notifier, the real stepper, executor and invocation
  transactions; only the model is a script (`Harness.TestSupport.ScriptedModel`) and the cron is off.

  **Why it exists.** The gate's Oban is `testing: :manual` (config/test.exs): no queue, no plugin, no advisory
  lock, and the test is the scheduler. Every defect that lived in what the engine does *between* jobs, the lost
  wake-up (docs/design/parked-runs.md: a unique insert dropped inside a sibling's transaction), the lease stall, a lost update
  between concurrent `execute` jobs, was invisible to it. Here the same run is left alone and must reach a
  terminal state **with every backstop off** (the `:step`/`:recover` sweeps are cron-driven and the crontab is
  emptied; a test that wants a sweep calls `sweep/1` on purpose), then the run's rows must satisfy
  `Harness.RunInvariants` including the strict `:wake_gap`.

  **What the boot swap does** (`setup_all`, undone by `on_exit`): stops the app, raises the Repo's pool to
  production's 10+ (the gate's 2 would serialise the very concurrency under test), starts it again, replaces the
  app's manual Oban with one started from the SAME config the app boots with (`config :harness, :oban`: the real
  queues, the real plugin list) but `testing: :disabled` and an empty crontab, truncates `oban_jobs` (a manual-mode
  test leaves jobs behind that a live queue would run against deleted rows) and only then resumes the queues. On
  exit the app is restarted from its original config. About 2 s each way: engine modules are `async: false`.

  **Waiting.** `await_run/2` returns when the run is terminal, when the engine has gone quiet with the run not
  terminal (**parked**: no job of the run or of its invocations is available, scheduled, retryable or executing;
  seen twice in a row), or at the upper bound (30 s). It wakes on Oban's own job telemetry and re-checks the
  database every 25 ms; there is no sleep standing in for an event, and a timeout or a park is a failure that
  prints the run's journal, never a retry. **No test in this layer is retried, ever** (a flake here is a finding).

  Use with `use Harness.EngineCase`; modules are `async: false` and tagged by their author (`@moduletag :engine`
  for everything that is not in the gate's smoke).
  """
  use ExUnit.CaseTemplate

  import Ecto.Query

  require Ash.Query

  alias Harness.Execution.{AgentVersion, Identity, Invocation, Run, Step}
  alias Harness.Repo
  alias Harness.RunInvariants
  alias Harness.TestSupport.ScriptedModel

  @owner Identity.owner_actor()
  @bound_ms 30_000
  @poll_ms 25
  @pool_size 16
  @pending ["available", "scheduled", "retryable", "executing"]
  @terminal [:completed, :failed, :cancelled]

  using do
    quote do
      import Harness.EngineCase
      alias Harness.Execution.{Invocation, Run, Step}
      alias Harness.RunInvariants
      alias Harness.TestSupport.ScriptedModel
    end
  end

  setup_all do
    Harness.EngineCase.boot!()
    :ok
  end

  setup do
    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])
    guarded = Application.get_env(:harness, Harness.AI.GuardedReqLLM, [])
    lease = Application.get_env(:harness, Harness.Execution.StepLease, [])

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      runtime
      |> Keyword.put(:req_llm, ScriptedModel)
      |> Keyword.put_new(:model, "openai:gpt-4o-mini")
    )

    ScriptedModel.script!([])

    on_exit(fn ->
      Application.put_env(:harness, Harness.AgentRuntime, runtime)
      Application.put_env(:harness, Harness.AI.GuardedReqLLM, guarded)
      Application.put_env(:harness, Harness.Execution.StepLease, lease)
    end)

    :ok
  end

  @doc """
  Puts `Harness.AI.GuardedReqLLM` between the stepper and the script (the production path: model-call rows, the
  stall retry, the output-cap retry); `opts` are its config (`stall_ms:` switches the retries on). Restored when
  the test ends.
  """
  def guarded!(opts) do
    runtime = Application.get_env(:harness, Harness.AgentRuntime, [])

    Application.put_env(
      :harness,
      Harness.AgentRuntime,
      Keyword.put(runtime, :req_llm, Harness.AI.GuardedReqLLM)
    )

    Application.put_env(
      :harness,
      Harness.AI.GuardedReqLLM,
      Keyword.put(opts, :transport, ScriptedModel)
    )
  end

  # -- the engine -------------------------------------------------------------------------------

  @doc false
  def boot! do
    {:ok, _} = Application.ensure_all_started(:harness)

    original = %{
      oban: Application.get_env(:harness, :oban),
      repo: Application.get_env(:harness, Harness.Repo)
    }

    restart_app!(fn ->
      Application.put_env(
        :harness,
        Harness.Repo,
        Keyword.put(original.repo, :pool_size, @pool_size)
      )
    end)

    # The app is up on the manual Oban; take its place.
    sup = app_supervisor!()
    :ok = Supervisor.terminate_child(sup, Oban)
    {:ok, oban} = Oban.start_link(live_config(original.oban))
    truncate_jobs!()
    :ok = Oban.resume_all_queues(Oban, local_only: true)

    ExUnit.Callbacks.on_exit(fn ->
      ScriptedModel.release_all()
      stop(oban)
      truncate_jobs!()

      restart_app!(fn ->
        Application.put_env(:harness, :oban, original.oban)
        Application.put_env(:harness, Harness.Repo, original.repo)
      end)
    end)

    :ok
  end

  # The app's own Oban config, live: the real engine, the real queues and plugins, no cron, queues paused until
  # the stale rows are gone.
  defp live_config(base) do
    config =
      base
      |> Keyword.put(:testing, :disabled)
      |> Keyword.put(:shutdown_grace_period, 2_000)
      |> Keyword.update!(:queues, fn queues ->
        for {queue, limit} <- queues, do: {queue, limit: limit, paused: true}
      end)
      |> then(&AshOban.config([Harness.Domain], &1, require?: false))

    Keyword.update!(config, :cron, &Keyword.put(&1, :crontab, []))
  end

  defp restart_app!(env_change) do
    :ok = Application.stop(:harness)
    env_change.()
    {:ok, _} = Application.ensure_all_started(:harness)
  end

  defp app_supervisor! do
    {:dictionary, dictionary} = Process.info(Oban.whereis(Oban), :dictionary)

    case dictionary |> Keyword.fetch!(:"$ancestors") |> hd() do
      name when is_atom(name) -> Process.whereis(name)
      pid -> pid
    end
  end

  defp stop(oban) do
    if Process.alive?(oban) do
      ref = Process.monitor(oban)
      Process.unlink(oban)
      Supervisor.stop(oban, :normal, 15_000)

      receive do
        {:DOWN, ^ref, _, _, _} -> :ok
      after
        15_000 -> :ok
      end
    end
  end

  defp truncate_jobs!, do: Repo.query!("TRUNCATE oban_jobs", [])

  @doc """
  Runs a trigger's sweep once, now, instead of waiting for the minute (the crontab is empty): inserts the
  trigger's scheduler job, which finds what the trigger's `where` matches and enqueues the work, and returns when
  that job has finished (everything it enqueues is in the table by then).
  """
  def sweep(trigger, resource \\ Run) when is_atom(trigger) do
    case AshOban.Info.oban_trigger(resource, trigger) do
      %{scheduler: scheduler} when not is_nil(scheduler) ->
        worker = Oban.Worker.to_string(scheduler)
        before = completed_jobs(worker)
        AshOban.schedule(resource, trigger)
        wait_until("the #{trigger} sweep to finish", fn -> completed_jobs(worker) > before end)

      _ ->
        ExUnit.Assertions.flunk(
          "#{inspect(resource)} has no scheduler for the :#{trigger} trigger (its scheduler_cron is off): " <>
            "the sweep this test relies on does not exist"
        )
    end
  end

  defp completed_jobs(worker) do
    %{rows: [[n]]} =
      Repo.query!("SELECT count(*) FROM oban_jobs WHERE worker = $1 AND state = 'completed'", [
        worker
      ])

    n
  end

  # -- fixtures ---------------------------------------------------------------------------------

  @doc """
  A published agent version whose toolset is `targets` (default: `kit_glob`), and a workspace holding `files`
  (`%{"a.txt" => "a\\n"}`). Removed when the test ends, after the engine has finished with their runs.
  Returns `%{key: key, workspace_id: id, root: path}`.
  """
  def fixture!(files \\ %{}, targets \\ ["Harness.ToolCall.kit_glob"]) do
    root = Harness.TestTmp.dir("engine")
    File.mkdir_p!(root)
    for {path, text} <- files, do: File.write!(Path.join(root, path), text)

    workspace_id = Ecto.UUID.generate()

    Repo.query!("INSERT INTO workspaces (id, path, status) VALUES ($1,$2,$3)", [
      Ecto.UUID.dump!(workspace_id),
      root,
      "ready"
    ])

    key = "engine-#{System.unique_integer([:positive])}"
    version = publish!(key, targets)

    ExUnit.Callbacks.on_exit(fn ->
      # a test that failed with a model call still held must not leave its worker blocked
      ScriptedModel.release_all()

      if await_idle(version.id) == :timeout do
        IO.puts("engine cleanup: jobs still pending for #{key}:\n" <> pending_report(version.id))
      end

      cleanup(version.id, workspace_id)
      File.rm_rf!(root)
    end)

    %{key: key, workspace_id: workspace_id, root: root}
  end

  defp publish!(key, targets) do
    {:ok, draft} =
      Ash.create(
        AgentVersion,
        %{
          key: key,
          instructions: "SYNTHETIC: work in the workspace.",
          model_profile: "default",
          toolset: Enum.map(targets, &%{"target" => &1}),
          limits: %{
            max_steps: 40,
            max_tool_calls: 80,
            deadline: 600,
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

  @doc """
  Starts a run of the fixture and returns it. The `:step` queue is paused while the run is created and its
  `script` registered (`ScriptedModel.script_for!/2`, keyed by the run's id, so concurrent runs keep their own
  replies), then resumed: the engine takes the run from there.
  """
  def start_run!(%{key: key, workspace_id: workspace_id}, script, input \\ "SYNTHETIC: go") do
    :ok = Oban.pause_queue(Oban, queue: :step, local_only: true)

    try do
      run =
        Ash.create!(
          Run,
          %{
            agent: key,
            input: input,
            subject_type: "Harness.Mission.Workspace",
            subject_id: workspace_id
          },
          action: :start,
          actor: @owner
        )

      ScriptedModel.script_for!(run.id, script)
      run
    after
      :ok = Oban.resume_queue(Oban, queue: :step, local_only: true)
    end
  end

  # -- waiting ----------------------------------------------------------------------------------

  @doc """
  Waits for the engine to finish with `run`: `{:terminal, run}`, `{:parked, report}` (the engine is idle and the
  run is not terminal) or `{:timeout, report}`. See the moduledoc.
  """
  def await_run(%{id: run_id}, opts \\ []) do
    bound = Keyword.get(opts, :bound_ms, @bound_ms)
    deadline = System.monotonic_time(:millisecond) + bound
    handler = "engine-await-#{System.unique_integer([:positive])}"
    me = self()

    :telemetry.attach_many(
      handler,
      [[:oban, :job, :stop], [:oban, :job, :exception]],
      fn _event, _measurements, _meta, _config -> send(me, :engine_job) end,
      nil
    )

    try do
      wait_loop(run_id, deadline, 0)
    after
      :telemetry.detach(handler)
      flush_job_events()
    end
  end

  defp wait_loop(run_id, deadline, quiet) do
    run = Ash.get!(Run, run_id, actor: @owner)

    cond do
      run.status in @terminal ->
        {:terminal, run}

      System.monotonic_time(:millisecond) > deadline ->
        {:timeout, report(run_id, "no terminal state within the upper bound")}

      pending_jobs(run_id) == 0 and quiet >= 1 ->
        {:parked, report(run_id, "the engine went quiet with the run not terminal")}

      true ->
        quiet = if pending_jobs(run_id) == 0, do: quiet + 1, else: 0

        receive do
          :engine_job -> wait_loop(run_id, deadline, 0)
        after
          @poll_ms -> wait_loop(run_id, deadline, quiet)
        end
    end
  end

  defp flush_job_events do
    receive do
      :engine_job -> flush_job_events()
    after
      0 -> :ok
    end
  end

  @doc "`await_run/2` that fails the test with the run's journal unless the run is terminal; returns the run."
  def await_terminal!(run, opts \\ []) do
    case await_run(run, opts) do
      {:terminal, run} ->
        run

      {kind, report} ->
        label = if opts[:label], do: " (#{opts[:label]})", else: ""
        ExUnit.Assertions.flunk("run #{run.id}#{label}: #{kind}\n#{report}")
    end
  end

  @doc """
  Waits until `condition` (a 0-arity function) is truthy, polling every 25 ms, and fails the test with
  `description` (and the run's journal, with `run:`) at the upper bound. For conditions of the world the test
  set up (a lease that must expire on the database's clock, a queue that must have drained); events the
  engine emits are waited on with `assert_receive`.
  """
  def wait_until(description, condition, opts \\ []) do
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :bound_ms, @bound_ms)
    poll_until(description, condition, deadline, opts[:run])
  end

  defp poll_until(description, condition, deadline, run) do
    cond do
      condition.() ->
        :ok

      System.monotonic_time(:millisecond) > deadline ->
        detail = if run, do: "\n" <> report(run.id), else: ""
        ExUnit.Assertions.flunk("timed out waiting for: #{description}#{detail}")

      true ->
        receive do
        after
          @poll_ms -> poll_until(description, condition, deadline, run)
        end
    end
  end

  @doc """
  Waits until the engine has no job left for the run (an extra `:step` job that ends `:skipped` may still be
  in flight when the run is terminal) and returns once it is quiet, or at the bound.
  """
  def await_idle(run_or_version, bound \\ @bound_ms)

  def await_idle(%{id: run_id}, bound), do: wait_idle(fn -> pending_jobs(run_id) end, bound)

  def await_idle(version_id, bound) when is_binary(version_id),
    do: wait_idle(fn -> pending_jobs_of_version(version_id) end, bound)

  defp wait_idle(count, bound),
    do: wait_idle(count, System.monotonic_time(:millisecond) + bound, :poll)

  defp wait_idle(count, deadline, :poll) do
    cond do
      count.() == 0 ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        :timeout

      true ->
        receive do
        after
          @poll_ms -> wait_idle(count, deadline, :poll)
        end
    end
  end

  @doc """
  The run's rows must hold every `Harness.RunInvariants` check, the strict `:wake_gap` included (the model
  calls' times come from the scripted model). Waits for the engine to go idle first.
  """
  def assert_invariants!(run, opts \\ []) do
    if await_idle(run) == :timeout,
      do:
        ExUnit.Assertions.flunk(
          "the engine is still busy with the run at the bound\n" <> report(run.id)
        )

    RunInvariants.assert!(
      run,
      Keyword.merge([wake_gap: true, model_calls: ScriptedModel.times(run.id)], opts)
    )
  end

  # -- rows -------------------------------------------------------------------------------------

  @doc "The run's invocations, oldest key first."
  def invocations(%{id: run_id}) do
    Invocation
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(invocation_key: :asc)
    |> Ash.read!(actor: @owner)
  end

  @doc "The run's journal steps in order."
  def steps(%{id: run_id}) do
    Step
    |> Ash.Query.filter(run_id == ^run_id)
    |> Ash.Query.sort(seq: :asc)
    |> Ash.read!(actor: @owner)
  end

  @doc "The run, reloaded."
  def reload(%{id: run_id}), do: Ash.get!(Run, run_id, actor: @owner)

  @doc "Jobs of the run (its step jobs and its invocations' jobs) in insertion order: `[%{worker, state, ...}]`."
  def jobs_of(run_id) do
    Repo.all(
      from(j in Oban.Job,
        where: ^jobs_of_filter(run_id),
        order_by: [asc: j.id],
        select: %{
          id: j.id,
          worker: j.worker,
          state: j.state,
          attempt: j.attempt,
          inserted_at: j.inserted_at,
          attempted_at: j.attempted_at,
          completed_at: j.completed_at
        }
      )
    )
  end

  defp jobs_of_filter(run_id) do
    dynamic(
      [j],
      fragment("?->'primary_key'->>'id' = ?", j.args, ^run_id) or
        fragment(
          "?->'primary_key'->>'id' IN (SELECT id::text FROM invocations WHERE run_id = ?)",
          j.args,
          type(^run_id, Ecto.UUID)
        )
    )
  end

  defp pending_jobs(run_id) do
    Enum.count(jobs_of(run_id), &(&1.state in @pending))
  end

  defp pending_jobs_of_version(version_id) do
    %{rows: [[n]]} =
      Repo.query!(
        """
        SELECT count(*) FROM oban_jobs j
        WHERE j.state = ANY($2)
          AND (j.args->'primary_key'->>'id' IN (SELECT id::text FROM runs WHERE agent_version_id = $1)
            OR j.args->'primary_key'->>'id' IN
               (SELECT i.id::text FROM invocations i JOIN runs r ON r.id = i.run_id WHERE r.agent_version_id = $1))
        """,
        [Ecto.UUID.dump!(version_id), @pending]
      )

    n
  end

  defp pending_report(version_id) do
    %{rows: rows} =
      Repo.query!(
        """
        SELECT j.id, j.worker, j.state, j.attempt, j.attempted_at FROM oban_jobs j
        WHERE j.state = ANY($2)
          AND (j.args->'primary_key'->>'id' IN (SELECT id::text FROM runs WHERE agent_version_id = $1)
            OR j.args->'primary_key'->>'id' IN
               (SELECT i.id::text FROM invocations i JOIN runs r ON r.id = i.run_id WHERE r.agent_version_id = $1))
        """,
        [Ecto.UUID.dump!(version_id), @pending]
      )

    Enum.map_join(rows, "\n", &("  " <> inspect(&1)))
  end

  @doc "A readable dump of the run: status and counters, the journal, the invocations, the jobs, the model calls, the violations."
  def report(run_id, headline \\ "") do
    run = Ash.get!(Run, run_id, actor: @owner)

    jobs =
      for j <- jobs_of(run_id) do
        "  #{j.id} #{short(j.worker)} #{j.state} attempt #{j.attempt} inserted #{time(j.inserted_at)} ran #{time(j.attempted_at)}..#{time(j.completed_at)}"
      end

    invs =
      for i <- invocations(run),
          do: "  #{i.invocation_key} #{i.status}"

    steps =
      for s <- steps(run),
          do: "  #{s.seq} #{s.role} calls=#{length(s.tool_calls || [])}"

    calls =
      for c <- ScriptedModel.calls(run_id), do: "  ##{c.n} #{inspect(c.reply)} at #{time(c.utc)}"

    violations =
      for {code, message} <-
            RunInvariants.violations(run_id,
              wake_gap: true,
              model_calls: ScriptedModel.times(run_id)
            ),
          do: "  #{code}: #{message}"

    Enum.join(
      [
        headline,
        "run #{run.status} blocked_on=#{inspect(run.blocked_on)} step_count=#{run.step_count} step_seq=#{run.step_seq} " <>
          "lease_epoch=#{run.lease_epoch} lease=#{time(run.lease_expires_at)} error=#{inspect(run.error_code)}",
        "journal:" | steps
      ] ++
        ["invocations:" | invs] ++
        ["jobs:" | jobs] ++
        ["model calls:" | calls] ++ ["violations:" | violations],
      "\n"
    )
  end

  defp short(worker), do: worker |> String.split(".AshOban.") |> List.last()
  defp time(nil), do: "-"
  defp time(%DateTime{} = at), do: Calendar.strftime(at, "%M:%S.%f")
  defp time(%NaiveDateTime{} = at), do: time(DateTime.from_naive!(at, "Etc/UTC"))

  # -- cleanup ----------------------------------------------------------------------------------

  defp cleanup(version_id, workspace_id) do
    id = Ecto.UUID.dump!(version_id)
    runs = "(SELECT id FROM runs WHERE agent_version_id = $1)"

    for {sql, param} <- [
          {"DELETE FROM oban_jobs WHERE args->'primary_key'->>'id' IN " <>
             "(SELECT id::text FROM runs WHERE agent_version_id = $1 " <>
             "UNION SELECT id::text FROM invocations WHERE run_id IN #{runs})", id},
          {"DELETE FROM model_calls WHERE split_part(caller, ':', 2) IN (SELECT id::text FROM runs WHERE agent_version_id = $1)",
           id},
          {"DELETE FROM tool_calls WHERE run_id IN #{runs}", id},
          {"DELETE FROM invocations WHERE run_id IN #{runs}", id},
          {"DELETE FROM agent_steps WHERE run_id IN #{runs}", id},
          {"DELETE FROM runs WHERE agent_version_id = $1", id},
          {"DELETE FROM agent_versions WHERE id = $1", id},
          {"DELETE FROM workspaces WHERE id = $1", Ecto.UUID.dump!(workspace_id)}
        ] do
      Ecto.Adapters.SQL.query(Repo, sql, [param])
    end
  end
end
