defmodule Harness.Edit.PathLedger do
  @moduledoc """
  Serializes edits of one file and remembers what the run applied to it
  .

  **Why a lock.** The tool calls of one model turn are separate governed
  invocations; each is its own job on the `execute` queue (16 workers), and
  Oban hands a whole turn's jobs to the queue in one fetch. Same-path
  sibling edits therefore run *concurrently*: in the 12-06..12 journal every
  one of 23 same-path sibling groups was fetched in one batch (identical
  `attempted_at`, to the microsecond) and started before any of them
  finished. The edit mechanisms read the file, check the digest and write it
  with no lock between the check and the rename, so the digest guard is a
  hard gate only for calls that do not overlap: in 7 of those groups two or
  more edits were reported `ok` from the same input digest (or with none),
  and at most one of them can have survived (f6, one turn: five `ok` results
  from one digest). `with_lock/3` closes that window: the whole
  read-check-write of one path runs inside one critical section, first come
  first served, keyed by workspace and absolute path.

  **The ledger.** Inside that critical section the kit records every
  `apply_edit` it applied: `%{run, step, call, before, after, selector}`,
  the run, the model turn (`step`) and tool call that made it, the file's
  digest before and after, and what it edited. `Harness.Edit.Rebase` reads
  it to decide whether a call carrying an older digest is a sibling of
  edits already applied (and nothing else). The record lives in a public
  ETS table owned by this process (the `Harness.Loop.Verdicts` pattern), per
  `{workspace, path}`; recording a step prunes every record of another run
  or step (only same-step siblings are ever eligible, and a step's calls all
  finish before the next model turn), and the table is cleared past
  `@max_paths` entries, which can only turn a rebase back into a refusal.
  It is process memory: it dies with the VM and is empty for a workspace no
  edit has touched.

  Locks are held by the calling process and released when it exits, so a
  crashed worker never wedges a path.
  """

  use GenServer

  @table __MODULE__
  @max_paths 5_000
  @wait_ms 120_000

  @type key :: {String.t(), String.t()}

  def start_link(_opts), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  # --- the lock -----------------------------------------------------------------

  @doc """
  Runs `fun` while holding the lock of `key`, waiting its turn behind earlier
  holders. After `wait` milliseconds without getting it, nothing runs and
  the result is `{:error, {:path_busy, message}}`.
  """
  @spec with_lock(key(), (-> result), timeout()) :: result | {:error, {:path_busy, String.t()}}
        when result: term()
  def with_lock(key, fun, wait \\ @wait_ms) when is_function(fun, 0) do
    case acquire(key, wait) do
      :ok ->
        try do
          fun.()
        after
          GenServer.cast(__MODULE__, {:release, key, self()})
        end

      # No server (a script that did not start the application): the edit
      # runs as it did before the lock existed.
      :down ->
        fun.()

      :timeout ->
        {:error,
         {:path_busy,
          "another edit of this file did not finish within #{div(wait, 1000)} s; nothing was " <>
            "written. Retry the edit."}}
    end
  end

  defp acquire(key, wait) do
    GenServer.call(__MODULE__, {:acquire, key, self()}, wait)
  catch
    :exit, {:timeout, _} ->
      GenServer.cast(__MODULE__, {:cancel, key, self()})
      :timeout

    :exit, {:noproc, _} ->
      :down
  end

  # --- the ledger ---------------------------------------------------------------

  @doc """
  The records the run applied to `key`, oldest first (an empty list when
  there are none). Read under the key's lock.
  """
  @spec applied(key()) :: [map()]
  def applied(key) do
    if table?() do
      case :ets.lookup(@table, key) do
        [{_, records}] -> records
        [] -> []
      end
    else
      []
    end
  end

  @doc """
  Appends `record` (`%{run, step, ...}`) to the key's ledger, dropping the
  records of any other run or step. Call it under the key's lock, in the
  same critical section as the write it records.
  """
  @spec record(key(), map()) :: :ok
  def record(key, %{run: run, step: step} = record) do
    if table?() do
      kept = for r <- applied(key), r.run == run and r.step == step, do: r
      if :ets.info(@table, :size) > @max_paths, do: :ets.delete_all_objects(@table)
      :ets.insert(@table, {key, kept ++ [record]})
    end

    :ok
  end

  defp table?, do: :ets.whereis(@table) != :undefined

  # --- the lock server ----------------------------------------------------------

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, %{}}
  end

  # state: key => %{holder: {pid, monitor_ref}, queue: :queue of {from, pid, monitor_ref}}
  @impl true
  def handle_call({:acquire, key, pid}, from, locks) do
    ref = Process.monitor(pid)

    case Map.get(locks, key) do
      nil ->
        {:reply, :ok, Map.put(locks, key, %{holder: {pid, ref}, queue: :queue.new()})}

      %{queue: queue} = lock ->
        {:noreply, Map.put(locks, key, %{lock | queue: :queue.in({from, pid, ref}, queue)})}
    end
  end

  @impl true
  def handle_cast({:release, key, pid}, locks), do: {:noreply, release(locks, key, pid)}

  def handle_cast({:cancel, key, pid}, locks) do
    case Map.get(locks, key) do
      nil ->
        {:noreply, locks}

      %{holder: {^pid, _}} ->
        {:noreply, release(locks, key, pid)}

      %{queue: queue} = lock ->
        {dropped, kept} = :queue.to_list(queue) |> Enum.split_with(fn {_, p, _} -> p == pid end)
        Enum.each(dropped, fn {_, _, ref} -> Process.demonitor(ref, [:flush]) end)
        {:noreply, Map.put(locks, key, %{lock | queue: :queue.from_list(kept)})}
    end
  end

  @impl true
  def handle_info({:DOWN, ref, :process, pid, _reason}, locks) do
    locks =
      Enum.reduce(locks, locks, fn
        {key, %{holder: {^pid, ^ref}}}, acc ->
          release(acc, key, pid)

        {key, %{queue: queue} = lock}, acc ->
          kept = :queue.to_list(queue) |> Enum.reject(fn {_, _, r} -> r == ref end)
          Map.put(acc, key, %{lock | queue: :queue.from_list(kept)})
      end)

    {:noreply, locks}
  end

  def handle_info(_other, locks), do: {:noreply, locks}

  # Hands the lock to the next live waiter, or drops the key.
  defp release(locks, key, pid) do
    case Map.get(locks, key) do
      %{holder: {^pid, ref}, queue: queue} ->
        Process.demonitor(ref, [:flush])

        case :queue.out(queue) do
          {{:value, {from, next_pid, next_ref}}, rest} ->
            GenServer.reply(from, :ok)
            Map.put(locks, key, %{holder: {next_pid, next_ref}, queue: rest})

          {:empty, _} ->
            Map.delete(locks, key)
        end

      _not_the_holder ->
        locks
    end
  end
end
