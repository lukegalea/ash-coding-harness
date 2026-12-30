defmodule Harness.ToolCall.LandingLockTest do
  @moduledoc """
  The landing lock's two rules: one landing per run (same-run reentry answers
  busy naming itself), and scope overlap by the glob's prefix before its first
  wildcard (landing review, points 10 and 12).
  """
  use ExUnit.Case, async: false

  alias Harness.ToolCall.LandingLock

  setup do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ets.delete_all_objects(LandingLock.table())
    :ok
  end

  test "a scope that overlaps only by a wildcard's prefix is refused" do
    # Every pair the review ran side by side: each overlaps by prefix.
    for {a, b} <- [
          {"**", "lib/a.ex"},
          {"lib/a*.ex", "lib/ab.ex"},
          {"*.md", "README.md"},
          {"**/*.ex", "lib/**"},
          {"lib/{a,b}.ex", "lib/a.ex"},
          {"lib/**", "lib/a.ex"}
        ] do
      :ets.delete_all_objects(LandingLock.table())

      parent = self()

      holder =
        Task.async(fn ->
          LandingLock.claim("base", [a], "holder", fn ->
            send(parent, :claimed)

            receive do
              :release -> :ok
            end
          end)
        end)

      assert_receive :claimed, 2_000

      assert {:busy, follow: "holder"} = LandingLock.claim("base", [b], "other", fn -> :ran end)

      send(holder.pid, :release)
      Task.await(holder, 2_000)
    end
  end

  test "a disjoint scope runs while another is in flight" do
    parent = self()

    holder =
      Task.async(fn ->
        LandingLock.claim("base", ["lib/**"], "holder", fn ->
          send(parent, :claimed)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :claimed, 2_000

    assert :ran = LandingLock.claim("base", ["test/**"], "other", fn -> :ran end)

    send(holder.pid, :release)
    Task.await(holder, 2_000)
  end

  test "the same run cannot claim twice: the second answers busy naming it" do
    parent = self()

    holder =
      Task.async(fn ->
        LandingLock.claim("base", ["lib/**"], "the-run", fn ->
          send(parent, :claimed)

          receive do
            :release -> :ok
          end
        end)
      end)

    assert_receive :claimed, 2_000

    assert {:busy, follow: "the-run"} =
             LandingLock.claim("base", ["lib/**"], "the-run", fn -> :ran end)

    send(holder.pid, :release)
    Task.await(holder, 2_000)
  end
end
