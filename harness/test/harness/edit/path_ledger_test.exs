defmodule Harness.Edit.PathLedgerTest do
  @moduledoc """
  `Harness.Edit.PathLedger`: the per-path lock that makes sibling edits of one
  file run one at a time, and the per-run record of applied edits
  . The server is the application's own;
  every test uses keys of its own, so they share it safely.
  """

  use ExUnit.Case, async: true

  alias Harness.Edit.PathLedger

  defp key(tag), do: {"/ws/" <> tag, "/ws/#{tag}/f.ex#{System.unique_integer([:positive])}"}

  describe "with_lock/3" do
    test "holders of one key never overlap, and none is lost" do
      k = key("mutex")
      active = :counters.new(2, [])

      results =
        1..12
        |> Task.async_stream(
          fn i ->
            PathLedger.with_lock(k, fn ->
              :counters.add(active, 1, 1)
              # the number of holders at once: any value above 1 is an overlap
              if :counters.get(active, 1) > 1, do: :counters.add(active, 2, 1)
              Process.sleep(5)
              :counters.sub(active, 1, 1)
              i
            end)
          end,
          max_concurrency: 12,
          timeout: 10_000
        )
        |> Enum.map(fn {:ok, v} -> v end)

      assert Enum.sort(results) == Enum.to_list(1..12)
      assert :counters.get(active, 2) == 0
    end

    test "different keys do not wait for each other" do
      a = key("a")
      b = key("b")
      parent = self()

      holder =
        Task.async(fn ->
          PathLedger.with_lock(a, fn ->
            send(parent, :holding)

            receive do
              :release -> :done
            end
          end)
        end)

      assert_receive :holding
      assert :ran_meanwhile == PathLedger.with_lock(b, fn -> :ran_meanwhile end, 1_000)
      send(holder.pid, :release)
      assert :done == Task.await(holder)
    end

    test "waiters are served in the order they asked" do
      k = key("fifo")
      parent = self()

      holder =
        Task.async(fn ->
          PathLedger.with_lock(k, fn ->
            send(parent, :holding)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :holding

      waiters =
        for i <- 1..5 do
          task =
            Task.async(fn ->
              PathLedger.with_lock(k, fn ->
                send(parent, {:served, i})
                :ok
              end)
            end)

          # the server has queued this one before the next asks
          Process.sleep(20)
          task
        end

      send(holder.pid, :release)
      Task.await(holder)
      Enum.each(waiters, &Task.await/1)

      served =
        for _ <- 1..5 do
          assert_receive {:served, i}
          i
        end

      assert served == [1, 2, 3, 4, 5]
    end

    test "the lock is released when its holder dies" do
      k = key("crash")
      parent = self()

      {pid, ref} =
        spawn_monitor(fn ->
          PathLedger.with_lock(k, fn ->
            send(parent, :holding)
            Process.sleep(:infinity)
          end)
        end)

      assert_receive :holding
      waiter = Task.async(fn -> PathLedger.with_lock(k, fn -> :got_it end, 5_000) end)
      Process.sleep(30)
      Process.exit(pid, :kill)
      assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
      assert :got_it == Task.await(waiter)
    end

    test "a waiter that gives up writes nothing and does not block the next one" do
      k = key("timeout")
      parent = self()

      holder =
        Task.async(fn ->
          PathLedger.with_lock(k, fn ->
            send(parent, :holding)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :holding

      assert {:error, {:path_busy, message}} =
               PathLedger.with_lock(k, fn -> flunk("must not run") end, 50)

      assert message =~ "nothing was written"

      next = Task.async(fn -> PathLedger.with_lock(k, fn -> :next end, 5_000) end)
      Process.sleep(30)
      send(holder.pid, :release)
      Task.await(holder)
      assert :next == Task.await(next)
    end

    test "an exception in the critical section releases the lock" do
      k = key("raise")

      assert_raise RuntimeError, "boom", fn ->
        PathLedger.with_lock(k, fn -> raise "boom" end)
      end

      assert :free == PathLedger.with_lock(k, fn -> :free end, 1_000)
    end
  end

  describe "the ledger" do
    defp rec(run, step, call, before, after_),
      do: %{
        run: run,
        step: step,
        call: call,
        before: before,
        after: after_,
        selector: {:text, "a", "b"}
      }

    test "records come back oldest first" do
      k = key("order")
      assert [] == PathLedger.applied(k)

      :ok = PathLedger.record(k, rec("r", 3, "c1", "d0", "d1"))
      :ok = PathLedger.record(k, rec("r", 3, "c2", "d1", "d2"))

      assert ["c1", "c2"] == Enum.map(PathLedger.applied(k), & &1.call)
    end

    test "recording a new step drops the records of the old one: only siblings are eligible" do
      k = key("prune")
      :ok = PathLedger.record(k, rec("r", 3, "c1", "d0", "d1"))
      :ok = PathLedger.record(k, rec("r", 3, "c2", "d1", "d2"))
      :ok = PathLedger.record(k, rec("r", 9, "c3", "d2", "d3"))

      assert ["c3"] == Enum.map(PathLedger.applied(k), & &1.call)
    end

    test "another run's edits of the same workspace path are not kept alongside" do
      k = key("runs")
      :ok = PathLedger.record(k, rec("r1", 3, "c1", "d0", "d1"))
      :ok = PathLedger.record(k, rec("r2", 3, "c2", "d1", "d2"))

      assert ["c2"] == Enum.map(PathLedger.applied(k), & &1.call)
    end

    test "keys are independent" do
      a = key("ka")
      b = key("kb")
      :ok = PathLedger.record(a, rec("r", 1, "ca", "d0", "d1"))

      assert [] == PathLedger.applied(b)
    end
  end
end
