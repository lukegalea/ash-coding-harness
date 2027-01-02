# Support for the chaos suite (docs/design/test-suite/chaos.md): a database of its own, child BEAMs
# (`:peer`) that run the real application against it, and the shared shape of a kill scenario.
# Loaded by every test file under test/chaos. `child.exs` (the stand-in model and the fixture)
# is what runs inside each child BEAM.
#
# Nothing here reads the process environment: the children's configuration is the parent's
# application environment plus the overrides listed in `Node.child_env/2`.

defmodule Harness.Chaos.Database do
  @moduledoc """
  A database no other test, lane or gate shares, created for one test module and dropped after it.
  A half-dead peer holds connections and `oban_jobs` rows; it must not be able to poison a
  neighbour.
  """

  @doc "Creates and migrates `harness_chaos_<random>`; returns `%{name:, url:}`."
  def create! do
    name = "harness_chaos_" <> Base.encode16(:crypto.strong_rand_bytes(5), case: :lower)
    admin!(fn conn -> Postgrex.query!(conn, "CREATE DATABASE \"#{name}\"", []) end)
    db = %{name: name, url: url(name)}

    # Loading migration files defines modules in this VM, which two tests cannot do at once
    # ("cannot define module ... because it is currently being defined"): one migration at a time.
    try do
      :global.trans({{__MODULE__, :migrate}, self()}, fn -> migrate!(db) end)
    rescue
      error ->
        drop!(db)
        reraise error, __STACKTRACE__
    end

    db
  end

  @doc "Drops the database, disconnecting any peer still attached."
  def drop!(%{name: name}) do
    admin!(fn conn ->
      Postgrex.query!(conn, "DROP DATABASE IF EXISTS \"#{name}\" WITH (FORCE)", [])
    end)
  end

  @doc "Runs `sql` against the chaos database on a short-lived connection; returns the rows."
  def query!(%{name: name}, sql, params \\ []) do
    with_conn(name, fn conn -> Postgrex.query!(conn, sql, params).rows end)
  end

  @scheduler_like "%AshOban.Scheduler.%"

  @doc "Deletes every `:step` job of the run (the state a lost wake-up, docs/design/parked-runs.md, leaves); returns how many."
  def lose_step_jobs!(db, run_id) do
    worker = Oban.Worker.to_string(Harness.Execution.Run.AshOban.Worker.Step)

    with_conn(db.name, fn conn ->
      Postgrex.query!(
        conn,
        "DELETE FROM oban_jobs WHERE worker = $1 AND args->'primary_key'->>'id' = $2",
        [worker, run_id]
      ).num_rows
    end)
  end

  @doc """
  Time-travels the lease of every `executing` invocation to the past; returns how many there were.
  The vendor's invocation lease is 300 s (`lease_for` default, no host option); the scenario that
  kills a tool call mid-flight does not need to wait it out to learn what the engine does after.
  """
  def expire_invocation_leases!(db) do
    with_conn(db.name, fn conn ->
      Postgrex.query!(
        conn,
        "UPDATE invocations SET lease_expires_at = now() - interval '1 second' WHERE status = 'executing'",
        []
      ).num_rows
    end)
  end

  @doc "`[id, state]` of the `Worker.Execute` jobs that are `executing`: a dead BEAM's, once it is dead."
  def executing_execute_jobs(db) do
    query!(
      db,
      "SELECT id, state FROM oban_jobs WHERE state = 'executing' AND worker LIKE '%AshOban.Worker.Execute'",
      []
    )
  end

  @doc """
  `[id, state, attempt]` of the `Worker.Execute` jobs that ran more than once: the ones a dead BEAM
  left `executing` and `Oban.Lifeline` put back (a job's `attempt` counts its starts).
  """
  def rescued_execute_jobs(db) do
    query!(
      db,
      "SELECT id, state, attempt FROM oban_jobs WHERE attempt > 1 AND worker LIKE '%AshOban.Worker.Execute' ORDER BY id",
      []
    )
  end

  @doc "`[id, worker]` of every trigger scheduler job in the database that is `executing`: orphans, once their BEAM is dead."
  def orphaned_schedulers(db) do
    query!(
      db,
      "SELECT id, worker FROM oban_jobs WHERE state = 'executing' AND worker LIKE $1 ORDER BY id",
      [@scheduler_like]
    )
  end

  @doc """
  What the database holds for diagnostics: the runs, their invocations and every job that is not
  finished, as text. Attached to every failing assertion of the suite.
  """
  def describe(db) do
    runs =
      query!(
        db,
        "SELECT id::text, status::text, step_count, step_seq, tool_call_count, lease_epoch, " <>
          "lease_expires_at::text, blocked_on::text FROM runs ORDER BY id",
        []
      )

    invocations =
      query!(
        db,
        "SELECT invocation_key, status::text, lease_expires_at::text FROM invocations ORDER BY invocation_key",
        []
      )

    jobs =
      query!(
        db,
        "SELECT id, split_part(worker, '.', array_length(string_to_array(worker, '.'), 1) - 1) || '.' || " <>
          "split_part(worker, '.', array_length(string_to_array(worker, '.'), 1)), state, queue, " <>
          "attempted_at::text, inserted_at::text FROM oban_jobs WHERE worker LIKE 'Harness.%' " <>
          "ORDER BY id DESC LIMIT 40",
        []
      )

    peers = query!(db, "SELECT node, expires_at::text FROM oban_peers", [])

    """
    runs (id status step_count step_seq tool_calls lease_epoch lease_expires_at blocked_on):
    #{rows(runs)}
    invocations (key status lease_expires_at):
    #{rows(invocations)}
    oban_jobs, newest 40 (id worker state queue attempted_at inserted_at):
    #{rows(jobs)}
    oban_peers (node expires_at): #{inspect(peers)}
    """
  end

  defp rows(rows), do: Enum.map_join(rows, "\n", &("  " <> inspect(&1, limit: :infinity)))

  # -- connection plumbing ---------------------------------------------------------------------

  defp base do
    # The test database's own connection settings (host, port, role), parsed from its url.
    config = Harness.Repo.config()
    Keyword.take(config, [:hostname, :port, :username, :password])
  end

  defp url(name) do
    c = base()
    auth = if c[:password], do: "#{c[:username]}:#{c[:password]}", else: c[:username]
    "postgres://#{auth}@#{c[:hostname]}:#{c[:port]}/#{name}"
  end

  defp admin!(fun), do: with_conn("postgres", fun)

  defp with_conn(database, fun) do
    {:ok, conn} = Postgrex.start_link(Keyword.put(base(), :database, database))

    try do
      fun.(conn)
    after
      GenServer.stop(conn)
    end
  end

  # The application's own migrations, through a repo instance of their own (the suite's repo
  # stays on the test database).
  defp migrate!(%{url: url}) do
    {:ok, repo} = Harness.Repo.start_link(name: nil, url: url, pool_size: 2, log: false)

    # Every database loads the same migration files again in this VM: not a conflict worth a warning.
    previous = Code.compiler_options()[:ignore_module_conflict]
    Code.put_compiler_option(:ignore_module_conflict, true)

    try do
      path = Application.app_dir(:harness, "priv/repo/migrations")
      Ecto.Migrator.run(Harness.Repo, path, :up, all: true, dynamic_repo: repo, log: false)
    after
      Code.put_compiler_option(:ignore_module_conflict, previous)
      Supervisor.stop(repo)
    end
  end
end

defmodule Harness.Chaos.Node do
  @moduledoc """
  A child BEAM (`:peer`) running the real application against a chaos database.

  The child gets the parent's application environment (the hermetic test configuration) with
  these overrides, and nothing from the process environment:

    * `Harness.Repo` points at the chaos database;
    * Oban is **not** in manual mode: the `:oban` entry is `config/config.exs`'s with the test
      environment's `testing: :manual` dropped (so the plugin list, queues and crontab are exactly
      the production ones: dropping `Harness.Oban.SchedulerRescue` or `Oban.Lifeline` from that file
      changes what the child runs), with only timings shortened (peer election, the two rescue
      plugins' `rescue_after` / `interval`);
    * the step lease is `lease_ms` (the suite's recovery has to wait for it to expire);
    * the run's model is `Harness.Chaos.StubModel`: a synthetic reply, no network.
  """

  @child Path.expand("child.exs", __DIR__)
  @run_invariants Path.expand("../../support/run_invariants.exs", __DIR__)

  # Timings shortened so a scenario is minutes, not an hour; none changes what is under test.
  # Oban's peer lease is `interval` (Oban.Peers.Database): a killed leader's row expires after it.
  @peer_interval 3_000
  @rescue_after 2_000
  @rescue_interval 1_000
  # `Oban.Lifeline` (production: `rescue_after` 1 h over a 1810 s tool ceiling, see ToolCeilingTest).
  # Here every tool is a `glob` that takes milliseconds, so 5 s rescues the dead victim's jobs at the
  # first sweep after it and cannot reach a live job of the successor.
  @lifeline_after 5_000
  @lease_ms 8_000

  defstruct [:peer, :node, :os_pid, :role, :log]

  @doc "The shortened timings, for tests that assert bounds from them."
  def timings,
    do: %{
      peer_interval: @peer_interval,
      rescue_after: @rescue_after,
      rescue_interval: @rescue_interval,
      lifeline_after: @lifeline_after,
      lease_ms: @lease_ms
    }

  @doc """
  Boots a child on `db`. Options: `faults:` kill points (`point` or `{point, opts}`) armed before
  the application starts; `idle: true` runs Oban in manual mode (nothing consumes a
  job, no plugin, no cron: a BEAM that only writes rows, as the suite's own VM does);
  `lifeline_after:` ms, the `Oban.Lifeline` window of this child; `env:` `{name, value}` pairs put in
  the child's process environment before it starts; `slow_turn: true` makes the stub model ask for
  one `test` call instead of the three `glob`s.
  """
  def start!(role, db, opts \\ []) do
    id = Base.encode16(:crypto.strong_rand_bytes(3), case: :lower)
    log = Path.join(System.tmp_dir!(), "chaos-#{role}-#{System.pid()}-#{id}.log")

    paths = Enum.flat_map(:code.get_path(), fn p -> [~c"-pa", p] end)

    {:ok, peer, node} =
      :peer.start(%{
        name: ~c"chaos_#{role}_#{id}",
        args: paths ++ [~c"+S", ~c"2:2"],
        connection: :standard_io,
        wait_boot: 30_000
      })

    node = %__MODULE__{
      peer: peer,
      node: node,
      role: role,
      log: log,
      os_pid: peer |> :peer.call(:os, :getpid, []) |> List.to_integer()
    }

    {:ok, _} = call(node, :application, :ensure_all_started, [:elixir])

    # Process environment of the child, for the programs its tools start (`env:`): a stand-in `mix` on
    # `PATH`. The harness itself reads none of it (the configuration above is the application env).
    for {name, value} <- Keyword.get(opts, :env, []),
        do: call(node, System, :put_env, [name, value])

    :ok = call(node, :application, :set_env, [child_env(db, opts), [persistent: true]])
    call(node, Code, :require_file, [@run_invariants])
    call(node, Code, :require_file, [@child])
    {:ok, _} = call(node, :application, :ensure_all_started, [:telemetry])

    for fault <- Keyword.get(opts, :faults, []) do
      {point, point_opts} = if is_tuple(fault), do: fault, else: {fault, []}
      :ok = call(node, Harness.Faults, :arm, [point, point_opts])
    end

    {:ok, _} = call(node, :application, :ensure_all_started, [:harness], 90_000)
    :ok = call(node, Harness.Chaos.Fixture, :log_to_file, [log])
    node
  end

  @doc "A call in the child. Exits when the child is gone."
  def call(%__MODULE__{peer: peer}, m, f, a, timeout \\ 30_000),
    do: :peer.call(peer, m, f, a, timeout)

  @doc "`{:down, reason}` once the child BEAM has stopped, `:alive` after `timeout` ms."
  def await_down(%__MODULE__{peer: peer}, timeout) do
    ref = Process.monitor(peer)

    receive do
      {:DOWN, ^ref, _, _, reason} -> {:down, reason}
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        :alive
    end
  end

  @doc """
  Stops the child if it is still running: politely first, then by its own OS pid, and only while
  that pid is still this node's process (its command line carries the node's name), never by
  pattern and never a recycled pid.
  """
  def stop(%__MODULE__{peer: peer, os_pid: os_pid, node: node, log: log}) do
    if Process.alive?(peer) do
      try do
        :peer.stop(peer)
      catch
        _, _ -> :ok
      end
    end

    name = node |> Atom.to_string() |> String.split("@") |> hd()

    with {:ok, cmdline} <- File.read("/proc/#{os_pid}/cmdline"),
         true <- String.contains?(cmdline, name) do
      System.cmd("kill", ["-9", Integer.to_string(os_pid)], stderr_to_stdout: true)
    end

    File.rm(log)
    :ok
  end

  @doc "The last `n` lines of the child's log (removed by `stop/1`)."
  def log_tail(%__MODULE__{log: log}, n \\ 60) do
    case File.read(log) do
      {:ok, text} -> text |> String.split("\n") |> Enum.take(-n) |> Enum.join("\n")
      _ -> "(no log)"
    end
  end

  # -- the child's configuration ---------------------------------------------------------------

  @core [
    :kernel,
    :stdlib,
    :elixir,
    :compiler,
    :mix,
    :ex_unit,
    :iex,
    :hex,
    :sasl,
    :os_mon,
    :runtime_tools
  ]

  defp child_env(db, opts) do
    others =
      for {app, _desc, _vsn} <- Application.loaded_applications(),
          app not in @core and app != :harness,
          do: {app, Application.get_all_env(app)}

    harness =
      :harness
      |> Application.get_all_env()
      |> Keyword.put(
        Harness.Repo,
        Keyword.merge(Application.get_env(:harness, Harness.Repo), url: db.url, pool_size: 10)
      )
      |> Keyword.put(
        :oban,
        if(opts[:idle],
          do: Application.fetch_env!(:harness, :oban),
          else: oban(opts)
        )
      )
      |> Keyword.put(Harness.Execution.StepLease, ms: @lease_ms)
      |> Keyword.put(:chaos_slow_turn, Keyword.get(opts, :slow_turn, false))
      |> Keyword.update(
        Harness.AgentRuntime,
        [req_llm: Harness.Chaos.StubModel, model: "openai:gpt-4o-mini"],
        &Keyword.merge(&1, req_llm: Harness.Chaos.StubModel, model: "openai:gpt-4o-mini")
      )

    [{:harness, harness} | others]
  end

  # `config :harness, :oban` as `config/config.exs` sets it (the test environment layers `testing:
  # :manual` on top; dropping that key is all that separates this from production).
  defp real_oban, do: :harness |> Application.fetch_env!(:oban) |> Keyword.delete(:testing)

  defp oban(opts) do
    lifeline_after = Keyword.get(opts, :lifeline_after, @lifeline_after)

    real_oban()
    |> Keyword.put(:peer, {Oban.Peers.Database, interval: @peer_interval})
    |> Keyword.update!(:plugins, fn plugins ->
      Enum.map(plugins, fn
        {Harness.Oban.SchedulerRescue, o} ->
          {Harness.Oban.SchedulerRescue,
           Keyword.merge(o, rescue_after: @rescue_after, interval: @rescue_interval)}

        {Oban.Lifeline, o} ->
          {Oban.Lifeline,
           Keyword.merge(o, rescue_after: lifeline_after, interval: @rescue_interval)}

        other ->
          other
      end)
    end)
  end
end

defmodule Harness.Chaos.Scenario do
  @moduledoc """
  The shared shape of a chaos scenario: a seeder child writes a run (nothing consumes its job), a
  victim child boots with a kill point armed and dies there, a successor child boots on the same
  database and must carry the run to its end. Every wait is bounded by `bound_ms/0`; a failure
  prints the database and the child's log.
  """
  alias Harness.Chaos.{Check, Database, Fixture, Node}

  # Upper bound on a victim reaching its kill point: the next cron tick (60 s) plus boot.
  @victim_bound_ms 120_000

  # (docs/design/test-suite/chaos.md, findings) Defects the suite found live here only while they
  # are unfixed: the scenario asserts the clean shape for every point, so a regression turns red
  # on its own. `:after_record_step_before_enqueue` asserted an uncounted turn until the vendored
  # stepper began counting a turn in the write that journals it (2026-12-14).

  # Upper bound on one wait of the schedulers tests (a victim reaching a scheduler job, a
  # rescue, a sweep resuming): the minutely cron plus the peer election, with room.
  @bound_ms 180_000

  def bound_ms, do: @bound_ms

  # The longest a successor may take to finish the run: the lease the dead BEAM held, then the
  # cron sweeps that act on the expiry (a run can need three, one after the other: the
  # sweep that frees the work, the one that finishes the invocations, `:step`), the dead
  # leader's peer row and the successor's election. (A kill inside a tool call leaves an
  # invocation under the vendor's 300 s `lease_for` default; `kill_and_recover/2` time-travels it,
  # so the bound here is the sweeps' alone. The step lease note fixed the step lease only.)

  def recovery_bound_ms(:after_tool_result_before_settlement) do
    # This recovery waits on the reconciler's own decision for a non-repeatable tool, on top
    # of the sweeps, and CI runners sit exactly at the generic bound: the first nightly
    # (2026-12-16) measured one recovery at 207 s and two timeouts at the 224 s bound on the
    # same tree. Double it for this point.
    2 * recovery_bound_ms(:generic)
  end

  def recovery_bound_ms(:after_mission_verdict) do
    # The stepper claims a mission run with the done-condition's lease: the vendor's default
    # 300 s when the criteria read no checks, which is this scenario's locator criterion. The
    # dead BEAM's lease therefore outlives the generic bound; the sweeps after it are the same.
    t = Node.timings()
    300_000 + 3 * 60_000 + 2 * t.peer_interval + 30_000
  end

  def recovery_bound_ms(_point) do
    t = Node.timings()
    t.lease_ms + 3 * 60_000 + 2 * t.peer_interval + 30_000
  end

  @doc "A workspace directory with the three files the stub model's turn globs."
  def workspace! do
    root = Harness.TestTmp.setup_dir("chaos-ws")
    for name <- ~w(a.txt b.txt c.txt), do: File.write!(Path.join(root, name), "#{name}\n")
    root
  end

  @doc "Starts a child and stops it when the test ends, however it ends."
  def start!(role, db, opts \\ []) do
    node = Node.start!(role, db, opts)
    ExUnit.Callbacks.on_exit(fn -> Node.stop(node) end)
    node
  end

  @doc """
  Kills a victim at `point` during a 3-call turn, boots a successor and requires the run to
  complete with its invariants intact. Returns `%{recovery_ms:, journal:}`.

  Two points are the compound of docs/design/parked-runs.md, a lost wake-up and a dead sweep. In both the run's
  `:step` jobs are taken away once the victim is dead (nobody alive to race it), so the `:step`
  sweep is the only thing that can carry the turn:

    * `:inside_scheduler_job`: the victim dies inside that very sweep, leaving its row `executing`;
      the run's job is also taken away before the victim boots, so the run has none at all;
    * `:after_invocation_commit_before_wake`: the victim dies after the *last* of the turn's three
      invocations committed, before `WakeAfterCommit` woke the run (the crash variant of the lost wake-up: with the
      vendor's in-transaction wake dropped or already consumed, nothing else is left).
  """
  def kill_and_recover(db, point) do
    scheduler? = point == :inside_scheduler_job
    lost_wakeup? = point in [:inside_scheduler_job, :after_invocation_commit_before_wake]

    seeder = start!(:seeder, db, idle: true)
    run_id = Node.call(seeder, Fixture, :start_run!, [workspace!()])
    Node.stop(seeder)

    if scheduler? do
      Check.that(Database.lose_step_jobs!(db, run_id) >= 1, fn ->
        "the seeded run has no :step job to lose.\n#{Database.describe(db)}"
      end)
    end

    # The scheduler point stops the victim inside the `:step` sweep itself, so that sweep's row is
    # the one left `executing` (a bench incident left `:step` and `:reconcile` so).
    fault =
      case point do
        :inside_scheduler_job ->
          {point, workers: [Oban.Worker.to_string(Harness.Execution.Run.AshOban.Scheduler.Step)]}

        :after_invocation_commit_before_wake ->
          # The last of the three invocations to commit.
          {point, nth: 3}

        _ ->
          point
      end

    victim = start!(:victim, db, faults: [fault])

    Check.that(match?({:down, _}, Node.await_down(victim, @victim_bound_ms)), fn ->
      "kill point #{point} was never reached: the victim is still running.\n#{Database.describe(db)}\n" <>
        "victim log:\n#{Node.log_tail(victim)}"
    end)

    # Restore the state under test, with nobody alive to race it: no `:step` job for the run.
    if lost_wakeup?, do: Database.lose_step_jobs!(db, run_id)

    if scheduler? do
      Check.that(Database.orphaned_schedulers(db) != [], fn ->
        "no scheduler job was left executing.\n#{Database.describe(db)}"
      end)
    end

    if point == :mid_execute do
      Check.that(Database.expire_invocation_leases!(db) >= 1, fn ->
        "the kill left no invocation executing.\n#{Database.describe(db)}"
      end)
    end

    [[status]] =
      Database.query!(db, "SELECT status::text FROM runs WHERE id::text = $1", [run_id])

    Check.that(status not in ["completed", "failed"], fn ->
      "the victim finished the run before kill point #{point} stopped it: nothing was interrupted.\n" <>
        Database.describe(db)
    end)

    successor = start!(:successor, db)
    t0 = System.monotonic_time(:millisecond)

    bound = recovery_bound_ms(point)

    result =
      Node.call(successor, Fixture, :await_terminal, [run_id, bound], bound + 10_000)

    recovery_ms = System.monotonic_time(:millisecond) - t0
    journal = Node.call(successor, Fixture, :journal, [run_id])
    violations = Node.call(successor, Fixture, :violations, [run_id])

    ctx = %{
      point: point,
      db: db,
      successor: successor,
      result: result,
      journal: journal,
      violations: violations,
      recovery_ms: recovery_ms,
      bound: bound
    }

    expect_clean!(ctx)
    expect_lifeline!(ctx)

    IO.puts("CHAOS point=#{point} recovery_ms=#{recovery_ms} lease_epoch=#{journal.lease_epoch}")
    %{recovery_ms: recovery_ms, journal: journal}
  end

  @doc """
  The mission mid-flight kill: a run under an approved mission is stopped at `point` inside the
  done-condition (the verdict is in hand, the terminal write is not committed), and a successor
  BEAM must land the mission's verdict alone — `completed`, verdict `met`, no invariant broken.
  """
  def kill_and_recover_mission(db, point) do
    seeder = start!(:seeder, db, idle: true)
    run_id = Node.call(seeder, Fixture, :start_mission_run!, [workspace!()])
    Node.stop(seeder)

    victim = start!(:victim, db, faults: [point])

    Check.that(match?({:down, _}, Node.await_down(victim, @victim_bound_ms)), fn ->
      "kill point #{point} was never reached: the victim is still running.\n#{Database.describe(db)}\n" <>
        "victim log:\n#{Node.log_tail(victim)}"
    end)

    [[status]] =
      Database.query!(db, "SELECT status::text FROM runs WHERE id::text = $1", [run_id])

    Check.that(status not in ["completed", "failed"], fn ->
      "the victim finished the run before kill point #{point} stopped it: nothing was interrupted.\n" <>
        Database.describe(db)
    end)

    successor = start!(:successor, db)
    t0 = System.monotonic_time(:millisecond)
    bound = recovery_bound_ms(point)
    result = Node.call(successor, Fixture, :await_terminal, [run_id, bound], bound + 10_000)
    recovery_ms = System.monotonic_time(:millisecond) - t0
    final = Node.call(successor, Fixture, :verdict, [run_id])
    violations = Node.call(successor, Fixture, :violations, [run_id])

    ctx = %{
      point: point,
      db: db,
      successor: successor,
      result: result,
      violations: violations,
      recovery_ms: recovery_ms,
      bound: bound
    }

    ok? =
      result == {:ok, :completed} and violations == [] and
        is_map(final.verdict) and final.verdict["verdict"] == "met"

    Check.that(ok?, fn ->
      "the mission did not land its verdict after a kill at #{point}: #{inspect(result)} after " <>
        "#{recovery_ms} ms (bound #{bound}); verdict #{inspect(final)}; violations " <>
        "#{inspect(violations)}\n#{diagnostics(ctx)}"
    end)

    IO.puts(
      "CHAOS point=#{point} recovery_ms=#{recovery_ms} verdict=#{inspect(final.verdict["verdict"])}"
    )

    %{recovery_ms: recovery_ms, verdict: final.verdict}
  end

  # Liveness and exactly-once, then accounting: the run completed, the killed model call left no
  # second step behind, the three requests were answered by three invocations, and the run's
  # counters agree with its journal (`Harness.RunInvariants`). Every point asserts this: a turn
  # is counted in the write that journals it (the vendored stepper's own), so a kill between
  # "made" and "counted" is no longer a state the engine can be recovered into.
  defp expect_clean!(ctx) do
    ok? =
      ctx.result == {:ok, :completed} and ctx.violations == [] and ctx.journal.step_count == 2 and
        ctx.journal.tool_call_count == 3 and ctx.journal.invocations == %{"succeeded" => 3}

    Check.that(ok?, fn ->
      "the run did not resume cleanly after a kill at #{ctx.point}: #{inspect(ctx.result)} after " <>
        "#{ctx.recovery_ms} ms (bound #{ctx.bound}); invariant violations #{inspect(ctx.violations)}; " <>
        "journal #{inspect(ctx.journal)} (expected completed, step_count 2, tool_call_count 3, " <>
        "three succeeded invocations, no violations)\n#{diagnostics(ctx)}"
    end)
  end

  # A kill during a tool call leaves the `Worker.Execute` jobs `executing`; they are unique over their
  # invocation, so only `Oban.Lifeline` frees them (the first chaos finding, now fixed; docs/design/test-suite/chaos.md). Completing is
  # not enough: the jobs must be the rescued ones, finished, with none left `executing`.
  defp expect_lifeline!(%{point: :mid_execute} = ctx) do
    orphans = Database.executing_execute_jobs(ctx.db)
    rescued = Database.rescued_execute_jobs(ctx.db)

    Check.that(
      orphans == [] and rescued != [] and Enum.all?(rescued, &(Enum.at(&1, 1) == "completed")),
      fn ->
        "the run completed after a kill at mid_execute, but not through Oban.Lifeline: executing " <>
          "execute jobs #{inspect(orphans)}, execute jobs run more than once #{inspect(rescued)} " <>
          "(expected none executing and every rescued one completed)\n#{diagnostics(ctx)}"
      end
    )

    IO.puts("CHAOS point=mid_execute rescued_execute_jobs=#{length(rescued)}")
  end

  defp expect_lifeline!(_ctx), do: :ok

  defp diagnostics(ctx),
    do: "#{Database.describe(ctx.db)}\nsuccessor log:\n#{Node.log_tail(ctx.successor)}"
end

defmodule Harness.Chaos.Check do
  @moduledoc """
  `assert` with a message built only on failure. ExUnit evaluates an assert's message
  expression before the check, and ours query a database and read a log.
  """
  def that(true, _message), do: :ok
  def that(_false, message), do: ExUnit.Assertions.flunk(message.())
end
