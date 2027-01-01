defmodule Harness.Daemons.Pool do
  @moduledoc """
  The in-memory half of the per-workspace daemon pool.

  One `ash_agent.serve` daemon per workspace worktree, on a registry port
  (4100-4119), run as a monitored task via `System.cmd` in the worktree's
  `harness/` subdir under the harness's child environment and its `sh` shim
  (`Harness.Execution.ChildEnv`). The pidfile records the outer launcher's host
  pid; stop kills that launcher, whose process view takes the daemon with it.
  Orphan daemons from a previous run are adopted, not double-spawned. The durable
  mirror is `Harness.Mission.DaemonRegistry` (one row per worktree); the
  pool is the source of truth while the harness is up, and re-registers
  whatever the database says on start; daemons it did not spawn but that
  still serve their registry ports are adopted.

  API:
    ensure_running(worktree_path) -> {:ok, port} | {:error, term}
    stop_for(worktree_path)       -> :ok
    port_for(worktree_path)       -> port | nil
    sweep!()                      -> :ok
  """
  use GenServer

  alias Harness.Execution.ChildEnv
  alias Harness.Mission.DaemonRegistry

  require Logger

  # --- client API ---------------------------------------------------------

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def ensure_running(worktree_path, timeout \\ nil) do
    timeout = timeout || pool_cfg(:boot_timeout_ms, 300_000) + 120_000
    call(:ensure, worktree_path, timeout)
  end

  def stop_for(worktree_path), do: call(:stop, worktree_path)
  def port_for(worktree_path), do: GenServer.call(__MODULE__, {:port_for, worktree_path})
  def sweep!(), do: GenServer.call(__MODULE__, :sweep)

  @doc """
  Kill daemons serving registry ports whose workspace is not ready.

  The pool reaps its own entries on idle TTL, but a daemon is a separate
  VM: when the harness VM dies mid-run (a killed acceptance, a VM crash)
  nothing reaps it, and the next pool adopts it into an entry that has no
  owner. Call this from setup/teardown: probe every registry port, resolve
  the daemon's worktree from its pidfile + `/proc/<pid>/cwd` (the daemon
  runs with the worktree's `harness/` as cwd), and kill it when no ready
  workspace exists for that path. Returns the killed ports.
  """
  def sweep_orphans() do
    {lo, hi} = pool_cfg(:port_range, {4100, 4119})

    case ready_workspace_paths() do
      {:ok, alive} ->
        lo..hi
        |> Enum.map(fn port ->
          case probe(port) do
            :ready ->
              pid = Path.join(System.tmp_dir!(), "harness-daemon-#{port}.pid") |> read_pidfile()
              worktree = daemon_worktree(pid)

              if worktree in alive,
                do: nil,
                else: kill_orphan(port, pid, worktree)

            # Down, unhealthy, or an HTTP error: nothing to reap on this
            # port (a dead daemon has no pidfile entry to kill).
            _ ->
              nil
          end
        end)
        |> Enum.reject(&is_nil/1)

      {:error, reason} ->
        # Cannot tell which daemons are live: kill none. A leak self-heals
        # on a later sweep; killing a daemon in use would break a run.
        IO.puts("pool: sweep_orphans skipped (workspace query failed: #{inspect(reason)})")
        []
    end
  end

  defp ready_workspace_paths do
    require Ash.Query

    query =
      Harness.Mission.Workspace
      |> Ash.Query.new()
      |> Ash.Query.filter(status: "ready")
      # A bare-atom list selects those attributes (the codebase idiom);
      # `select(path: true)` would read `path` as a relationship. And this
      # is an Ash query, so it must be read with `Ash.read/2`, not
      # `Repo.all/1` (Ecto does not implement Queryable for Ash.Query).
      |> Ash.Query.select([:path])

    case Ash.read(query, authorize?: false) do
      {:ok, workspaces} -> {:ok, Enum.map(workspaces, & &1.path)}
      {:error, other} -> {:error, other}
    end
  rescue
    err -> {:error, Exception.message(err)}
  end

  defp kill_orphan(port, pid, worktree) do
    IO.puts(
      "pool: orphan daemon on #{port} (worktree: #{worktree || "unknown"}); killing #{inspect(pid)}"
    )

    if pid, do: System.cmd("kill", [to_string(pid)])

    register(worktree || "(orphan:#{port})", port, nil, "stopped")
    port
  end

  defp daemon_worktree(nil), do: nil

  defp daemon_worktree(pid) do
    case File.read_link("/proc/#{pid}/cwd") do
      {:ok, harness_dir} -> Path.dirname(harness_dir)
      _error -> nil
    end
  rescue
    _err -> nil
  end

  # ensure waits for the daemon's registry port (the boot timeout, + a
  # margin so callers outlast the pool's own deadline); the other ops are
  # fast.
  defp call(op, arg, timeout \\ 30_000), do: GenServer.call(__MODULE__, {op, arg}, timeout)

  # --- server -------------------------------------------------------------

  @impl true
  def init(_opts) do
    send(self(), :tick)
    {:ok, %{entries: %{}, next_heartbeat: 0, booting: %{}}}
  end

  @impl true
  def handle_info(:tick, state) do
    {:noreply, tick(state)}
  end

  # The monitored daemon task (or adopted daemon) exits: reap the entry
  # and record the failure.
  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {dead, alive} =
      state.entries
      |> Enum.split_with(fn {_path, entry} -> entry.ref == ref end)

    for {_path, entry} <- dead do
      register(entry.path, entry.port, nil, "failed")
    end

    {:noreply, %{state | entries: Map.new(alive)}}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  @impl true
  def handle_call({:ensure, path}, _from, state) do
    try do
      case ensure_running_inner(path, state) do
        {:ok, port, state} ->
          {:reply, {:ok, port}, state}

        {:error, reason} ->
          {:reply, {:error, reason}, state}
      end
    rescue
      crash ->
        # A crash inside spawn_new (a wedged worktree whose daemon will not
        # boot) must not kill the pool — it serves every other workspace.
        Logger.error("daemon pool: ensure #{path} crashed: #{inspect(crash)}")

        register(path, nil, nil, "failed")
        {:reply, {:error, {:crashed, Exception.message(crash)}}, Map.delete(state.entries, path)}
    end
  end

  def handle_call({:stop, path}, _from, state) do
    {:reply, :ok, stop_inner(path, state)}
  end

  def handle_call({:port_for, path}, _from, state) do
    {:reply, port_inner(path, state), state}
  end

  def handle_call(:sweep, _from, state) do
    {:reply, :ok, sweep_inner(state)}
  end

  # --- internals ----------------------------------------------------------

  defp schedule_tick(state) do
    seconds = pool_cfg(:heartbeat_seconds, 30)
    Process.send_after(self(), :tick, seconds * 1000)
    state
  end

  defp tick(state) do
    now = System.system_time(:second)

    state =
      if now >= state.next_heartbeat do
        heartbeat(state)
      else
        state
      end

    state = sweep_inner(state)
    %{state | next_heartbeat: now + pool_cfg(:heartbeat_seconds, 30)} |> schedule_tick()
  end

  defp heartbeat(state) do
    entries =
      state.entries
      |> Enum.map(fn {path, entry} ->
        case probe(entry.port) do
          :ready ->
            touch(path, entry, "running")
            {path, %{entry | last_seen: DateTime.utc_now()}}

          other ->
            Logger.warning("daemon pool: #{path} probe #{inspect(other)}")
            touch(path, entry, "failed")
            {path, %{entry | last_seen: nil}}
        end
      end)

    %{state | entries: Map.new(entries)}
  end

  # Persists liveness to the daemon registry (best-effort: the heartbeat
  # must never fail because the database did). Raw SQL upsert by
  # worktree_path — the pool process has no actor, so the Ash actions'
  # owner policy is not a path here.
  defp touch(path, _entry, status) do
    Harness.Repo.query(
      """
      INSERT INTO daemon_registries (id, worktree_path, status, last_seen)
      VALUES (gen_random_uuid(), $1, $2, now())
      ON CONFLICT (worktree_path) DO UPDATE
        SET status = EXCLUDED.status,
            last_seen = CASE WHEN $2 = 'running' THEN now() ELSE daemon_registries.last_seen END
      """,
      [path, status]
    )

    :ok
  rescue
    _ ->
      :ok
  end

  defp ensure_running_inner(path, state) do
    case Map.get(state.entries, path) do
      nil ->
        spawn_new(path, state)

      entry ->
        # Liveness is the registry probe (the DOWN monitor reaps dead ports).
        if probe(entry.port) == :ready do
          {:ok, entry.port, state}
        else
          close_entry(entry)
          register(path, entry.port, nil, "failed")
          spawn_new(path, Map.delete(state.entries, path))
        end
    end
  end

  # An allocated port can be bound on the host by a daemon from a previous
  # run (a crashed VM or an old listener survives) while not answering the
  # status probe. Spawning on it dies with :eaddrinuse and wait_ready then
  # burns the full boot timeout. Walk forward to the next usable port:
  # unbound is usable; bound+ready is an orphan to adopt; bound+not-ready
  # is skipped (the sweep reaps the stale listener on its own cadence).
  defp settle_port(port) do
    {_lo, hi} = pool_cfg(:port_range, {4100, 4119})
    settle_port_in_range(port, hi)
  end

  defp settle_port_in_range(port, hi) when port > hi, do: {:ok, port}

  defp settle_port_in_range(port, hi) do
    cond do
      not port_bound?(port) ->
        {:ok, port}

      probe(port) == :ready ->
        {:ok, port}

      true ->
        Logger.warning("daemon pool: port #{port} bound but not ready; trying #{port + 1}")

        settle_port_in_range(port + 1, hi)
    end
  end

  defp body_text(map) when is_map(map), do: inspect(map, limit: :infinity)

  defp body_text(binary) when is_binary(binary) do
    case Jason.decode(binary) do
      {:ok, decoded} -> inspect(decoded, limit: :infinity)
      _ -> binary
    end
  end

  defp body_text(other), do: inspect(other, limit: :infinity)

  # A listening socket accepts a connection even when the app behind it is
  # wedged; a free port refuses. That distinguishes "no daemon here" from
  # "a stale daemon here" without trusting the probe.
  defp port_bound?(port) do
    case :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false], 2_000) do
      {:ok, socket} ->
        # Close at once: a leaked probe socket stays open in the pool
        # process, and a single-threaded listener (a test stub, a wedged
        # daemon) serves it before the real status probe.
        :gen_tcp.close(socket)
        true

      _error ->
        false
    end
  end

  # Allocates a registry port: the first free one in the configured range.
  # A port is "used" if some entry holds it; the daemon's own port is not
  # double-allocated because entries are removed on stop/sweep.
  defp allocate_port(state) do
    {lo, hi} = pool_cfg(:port_range, {4100, 4119})

    used =
      state.entries
      |> Map.values()
      |> Enum.map(& &1.port)
      |> Enum.reject(&is_nil/1)

    case find_free_port(lo, hi, used) do
      nil -> {:error, :no_free_ports}
      port -> {:ok, port}
    end
  end

  defp find_free_port(lo, hi, _used) when lo > hi, do: nil

  defp find_free_port(lo, hi, used) do
    if lo in used do
      find_free_port(lo + 1, hi, used)
    else
      lo
    end
  end

  # A worktree whose directory has vanished (teardown removed it but left
  # the registry row; a wiped disk) can never serve a daemon. The kill path
  # is double-gated on an independent second read (the daemon's /proc cwd),
  # so a single stat flake cannot kill a healthy daemon.
  defp worktree_gone?(path) do
    case File.stat(Path.join(path, "harness")) do
      {:ok, _} -> false
      {:error, _} -> true
    end
  end

  # Kills a leftover daemon serving a vanished worktree, but only when we
  # can verify from its /proc cwd that it belongs to that path. The port may
  # belong to a healthy daemon of another worktree, which must never be
  # killed; a failed verification leaves the listener alone.
  defp reap_leftover(path, port, pidfile) do
    pid = read_pidfile(pidfile)

    if pid && daemon_worktree(pid) == path do
      IO.puts("pool: killing leftover daemon #{pid} on #{port} (worktree #{path} gone)")
      System.cmd("kill", [Integer.to_string(pid)])
    else
      IO.puts("pool: unverified listener on #{port} for gone worktree #{path}; leaving it")
    end

    register(path, port, nil, "failed")
    :ok
  end

  defp spawn_new(path, state) do
    with {:ok, port} <- allocate_port(state),
         {:ok, port} <- settle_port(port) do
      log = Path.join(System.tmp_dir!(), "harness-daemon-#{port}.log")
      pidfile = Path.join(System.tmp_dir!(), "harness-daemon-#{port}.pid")
      File.rm(pidfile)

      # `$$` here is this outer shell's host pid, written before the shell
      # execs the shim: inside a private pid view `$$` would be namespaced.
      # Stop kills this outer pid; the shim's process view takes the daemon
      # down with it (and killing the task process alone only closes stdio).
      inner = "exec mix ash_agent.serve --port #{port} --no-watch"

      child_env = ChildEnv.for_child(closed_view: false)

      cmd =
        "cd #{quote_shell(Path.join(path, "harness"))} && echo $$ > #{quote_shell(pidfile)} && " <>
          "exec sh -c #{quote_shell(inner)} > #{quote_shell(log)} 2>&1"

      case probe(port) do
        :ready ->
          if worktree_gone?(path) do
            # A live listener for a vanished worktree is a leftover of an
            # earlier run (a killed VM orphans its daemon; the worktree
            # tears down behind it). Adopting it serves a deleted tree: file
            # ops fail and the port keeps lying "ready" (an adopted daemon). Fail fast with a clear reason instead.
            reap_leftover(path, port, pidfile)
            {:error, {:workspace_missing, path}}
          else
            # An orphan from a previous run already serves this port: adopt it.
            pid = read_pidfile(pidfile)

            entry = %{
              path: path,
              port: port,
              pid: pid,
              pidfile: pidfile,
              ref: live_ref(pid),
              started_at: DateTime.utc_now(),
              last_seen: DateTime.utc_now()
            }

            register(path, port, pid, "running")
            {:ok, entry.port, put_in(state.entries[path], entry)}
          end

        _other ->
          if worktree_gone?(path) do
            # A vanished worktree can never boot a daemon: the spawn's `cd`
            # dies in seconds and wait_ready would otherwise burn the full
            # boot timeout (900s for acceptance) probing a port nothing will
            # ever bind, then record a failed registry row the next run
            # reuses (a parked run once burned 15 minutes of connection-refused).
            register(path, port, nil, "failed")
            {:error, {:workspace_missing, path}}
          else
            task =
              Task.async(fn ->
                System.cmd("/bin/sh", ["-c", cmd], env: child_env)
              end)

            # Monitored, not linked: killing the task on stop must not take
            # the pool down with it.
            Process.unlink(task.pid)

            entry = %{
              path: path,
              port: port,
              pid: task.pid,
              pidfile: pidfile,
              ref: Process.monitor(task.pid),
              started_at: DateTime.utc_now(),
              last_seen: nil
            }

            register(path, port, task.pid, "starting")

            entry = wait_ready(entry)
            register(path, port, entry.pid, if(entry.last_seen, do: "running", else: "failed"))

            {:ok, entry.port, put_in(state.entries[path], entry)}
          end
      end
    end
  end

  # Adopted daemons live in a different BEAM VM (a separate `mix`), so
  # they cannot be monitored; their liveness is probe-only and they are
  # reaped by the sweep. Spawned tasks are monitored via their pid.
  defp live_ref(_pid), do: nil

  defp read_pidfile(path) do
    case File.read(path) do
      {:ok, text} ->
        case Integer.parse(String.trim(text)) do
          {pid, _rest} -> pid
          _ -> nil
        end

      _error ->
        nil
    end
  end

  defp wait_ready(entry) do
    deadline = System.system_time(:second) + pool_cfg(:boot_timeout_ms, 300_000) / 1000

    do_wait_ready(entry, deadline)
  end

  defp do_wait_ready(entry, deadline) do
    result = probe(entry.port)

    cond do
      result == :ready ->
        %{entry | last_seen: DateTime.utc_now()}

      System.system_time(:second) > deadline ->
        entry

      true ->
        Process.sleep(2_000)
        do_wait_ready(entry, deadline)
    end
  end

  defp stop_inner(path, state) do
    state =
      case Map.get(state.entries, path) do
        nil ->
          state

        entry ->
          close_entry(entry)
          register(path, entry.port, nil, "stopped")
          Map.put(state, :entries, Map.delete(state.entries, path))
      end

    state
  end

  defp port_inner(path, state) do
    case Map.get(state.entries, path) do
      entry when entry != nil ->
        if probe(entry.port) == :ready, do: entry.port, else: nil

      nil ->
        nil
    end
  end

  defp sweep_inner(state) do
    # The env wins (acceptance scripts set it at run time); the config
    # value is the default. The config is an integer (runtime.exs parses
    # the same env), but a string is tolerated for hand-edited configs.
    env_ttl =
      case Integer.parse(System.get_env("HARNESS_DAEMON_IDLE_TTL_SECONDS") || "") do
        {n, _rest} when n > 0 ->
          n

        _ ->
          nil
      end

    cfg_ttl =
      case pool_cfg(:idle_ttl_seconds, 1800) do
        n when is_integer(n) and n > 0 ->
          n

        s when is_binary(s) ->
          case Integer.parse(s) do
            {n, _rest} when n > 0 -> n
            _ -> 1800
          end

        _ ->
          1800
      end

    ttl = env_ttl || cfg_ttl

    now = DateTime.utc_now()

    {stop, keep} =
      state.entries
      |> Enum.split_with(fn {_path, entry} ->
        stale_dead?(entry, now) or
          (entry.last_seen != nil &&
             DateTime.diff(now, entry.last_seen, :second) > ttl)
      end)

    for {path, entry} <- stop do
      close_entry(entry)
      register(path, entry.port, nil, "stopped")
    end

    %{state | entries: Map.new(keep)}
  end

  # A dead daemon that has outlived its unready window: the entry's probe
  # went dark (`last_seen` nil) and the daemon is no longer expected to
  # come up. Adopted entries can only be watched this way (they live in
  # another VM and cannot be monitored); freshly spawned daemons inside
  # their boot window are left alone. `unready_timeout_ms` defaults to
  # `boot_timeout_ms`; a caller that wants a short readiness wait while
  # keeping an unready daemon alive can set it separately.
  defp stale_dead?(entry, now) do
    timeout = pool_cfg(:unready_timeout_ms, pool_cfg(:boot_timeout_ms, 300_000))

    entry.last_seen == nil and
      DateTime.diff(now, entry.started_at, :second) > div(timeout, 1000)
  end

  defp close_entry(entry) do
    kill_daemon(entry)

    if entry.ref do
      Process.demonitor(entry.ref, [:flush])
    end

    File.rm(entry.pidfile)
    :ok
  end

  defp kill_daemon(entry) do
    # -9 the daemon's outer launcher pid from the pidfile (the process-view
    # wrapper takes the daemon down with it), then the task process from
    # within this VM.
    if entry.pidfile, do: kill_pidfile(entry.pidfile)

    if is_pid(entry.pid) do
      Process.exit(entry.pid, :kill)
    end
  end

  defp kill_pidfile(path) do
    case File.read(path) do
      {:ok, text} ->
        text = String.trim(text)
        if text != "", do: System.cmd("kill", ["-9", text])

      _error ->
        :ok
    end
  end

  @impl true
  def terminate(_reason, state) do
    # Never leak daemons on app shutdown.
    for {_path, entry} <- state.entries do
      kill_daemon(entry)
      File.rm(entry.pidfile)
    end

    :ok
  end

  # The pool's own liveness probe: the daemon's ash_daemon_status card
  # through the raw JSON-RPC envelope (the full decode lives in
  # Harness.Mcp.Client; the pool only needs the status word).
  defp probe(port) do
    body =
      Jason.encode!(%{
        "jsonrpc" => "2.0",
        "id" => 1,
        "method" => "tools/call",
        "params" => %{"name" => "ash_daemon_status", "arguments" => %{}}
      })

    # No `:into`: the body is collected as a binary; the status word is read
    # from the decoded JSON (the vendor plug replies application/json).
    request =
      Req.new(
        method: :post,
        url: "http://127.0.0.1:#{port}",
        headers: [{"content-type", "application/json"}],
        body: body,
        receive_timeout: 30_000,
        adapter: Req.Finch,
        finch: [name: Harness.Finch]
      )

    # `Req.run/1` is the documented "request and response or error" API;
    # `Req.Request.run_request/1` is the lower-level executor and raises on
    # the error path in req 0.7.5 (a dead port crashed the sweep).
    case Req.run(request) do
      # Req 0.7.5 auto-decodes application/json bodies to maps; tolerate a
      # raw binary from a custom transport too.
      {_, %Req.Response{status: 200, body: body}} ->
        text = body |> body_text()

        if String.contains?(text, "ready"), do: :ready, else: :unhealthy

      {_, %Req.Response{status: status}} ->
        {:http, status}

      {_, exception} when is_struct(exception, Exception) ->
        {:refused, Exception.message(exception)}

      {_, other} ->
        {:down, inspect(other)}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # `port` is the daemon's HTTP registry port (an integer, 4100-4119);
  # `pid` is the daemon process (the task, or an adopted orphan) — informational.
  @spec register(String.t(), non_neg_integer(), pid() | nil, String.t()) :: :ok

  defp register(path, port, pid, status) do
    owner = Harness.Execution.Identity.owner_actor()

    now = DateTime.utc_now()

    # create + upsert (not update): this Ash version's `Ash.update/3`
    # requires a record, not a resource module, so insert-or-update has to
    # go through create with the worktree identity.
    case Ash.create(
           DaemonRegistry,
           %{
             worktree_path: path,
             port: port,
             pid: if(is_nil(pid), do: nil, else: inspect(pid)),
             status: status,
             started_at: now,
             last_seen: now
           },
           action: :register,
           actor: owner,
           upsert?: true,
           upsert_identity: :unique_worktree
         ) do
      {:ok, _record} ->
        :ok

      {:error, other} ->
        Logger.warning("daemon pool: registry write for #{path} failed: #{inspect(other)}")
    end
  end

  defp quote_shell(word), do: "'" <> String.replace(word, "'", "'\\''") <> "'"

  defp pool_cfg(key, default) do
    case Application.get_env(:harness, :daemon_pool, %{}) do
      map when is_map(map) ->
        Map.get(map, key, default)

      list when is_list(list) ->
        # Config files set this as a keyword list; tolerate both shapes.
        Keyword.get(list, key, default)
    end
  end
end
