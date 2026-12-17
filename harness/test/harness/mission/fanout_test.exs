defmodule Harness.Mission.FanoutTest do
  @moduledoc """
  The fan-out aggregation: pure over its arguments, folding children's verdicts with the
  vendor's lattice. No database, no clock.
  """
  use ExUnit.Case, async: true

  alias Harness.Mission.Fanout

  defp child(key, status, verdict),
    do: %{key: key, status: status, verdict: verdict}

  test "not_met anywhere is the parent's verdict" do
    children = [
      child("a", :completed, %{"verdict" => "met"}),
      child("b", :completed, %{"verdict" => "not_met"}),
      child("c", :completed, %{"verdict" => "met"})
    ]

    assert %{"verdict" => "not_met"} = Fanout.aggregate(children)
  end

  test "insufficient beats review beats met; attested counts as met" do
    assert %{"verdict" => "review"} =
             Fanout.aggregate([
               child("a", :completed, %{"verdict" => "met"}),
               child("b", :completed, %{"verdict" => "review"})
             ])

    assert %{"verdict" => "insufficient"} =
             Fanout.aggregate([
               child("a", :completed, %{"verdict" => "met"}),
               child("b", :completed, %{"verdict" => "insufficient"})
             ])

    assert %{"verdict" => "met"} =
             Fanout.aggregate([
               child("a", :completed, %{"verdict" => "met"}),
               child("b", :completed, %{"verdict" => "attested"})
             ])
  end

  test "a waiting child and a child with no verdict read insufficient; unknown never passes" do
    children = [
      child("waiting", :waiting, nil),
      child("no-verdict", :completed, %{}),
      child("bogus", :completed, %{"verdict" => "excellent"}),
      child("atom-status", :queued, %{"verdict" => "met"})
    ]

    assert %{"verdict" => "insufficient", "children" => rows} = Fanout.aggregate(children)

    assert %{"key" => "waiting", "verdict" => "insufficient", "settled" => true} = rows |> hd()
    assert %{"key" => "atom-status", "verdict" => "met", "settled" => false} = rows |> List.last()
  end

  test "no children is insufficient, never met" do
    assert %{"verdict" => "insufficient", "counts" => %{"total" => 0, "passing" => 0}} =
             Fanout.aggregate([])
  end

  test "the counts carry the passing share, and children keep their given order" do
    children = [
      child("one", :completed, %{"verdict" => "met"}),
      child("two", :failed, %{"verdict" => "not_met"}),
      child("three", :completed, %{"verdict" => "attested"})
    ]

    assert %{
             "verdict" => "not_met",
             "counts" => %{"total" => 3, "passing" => 2},
             "children" => rows
           } = Fanout.aggregate(children)

    assert Enum.map(rows, & &1["key"]) == ["one", "two", "three"]
    assert Enum.map(rows, & &1["status"]) == ["completed", "failed", "completed"]
  end

  test "settled? is the statuses a driver may aggregate over" do
    assert Fanout.settled?(:completed, nil)
    assert Fanout.settled?(:failed, nil)
    assert Fanout.settled?(:cancelled, nil)
    assert Fanout.settled?(:waiting, :human)
    assert Fanout.settled?(:waiting, :budget)
    refute Fanout.settled?(:waiting, :tools)
    refute Fanout.settled?(:running, nil)
    refute Fanout.settled?(:queued, nil)
    refute Fanout.settled?("completed", nil)
  end
end
