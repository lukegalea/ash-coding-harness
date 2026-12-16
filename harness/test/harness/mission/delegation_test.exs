defmodule Harness.Mission.DelegationTest do
  @moduledoc """
  The fan-out driver, pure parts: the child item's criteria subset and its fresh lock,
  the meters' partition, the await loop over an injected reader, and the verdict through
  `Harness.Mission.Fanout`. No database.
  """
  use ExUnit.Case, async: true

  alias Harness.Mission.Delegation

  @parent %{
    goal_item: "f1-note-priority",
    goal_version: 1,
    prompt: "the ticket's prompt",
    criteria: [
      %{"id" => "f1-note-priority/AC-answer", "version" => 1, "wording" => "names it"},
      %{"id" => "f1-note-priority/AC-check", "version" => 1, "wording" => "check passes"},
      %{"id" => "f1-note-priority/AC-suite", "version" => 1, "wording" => "suite passes"},
      %{"id" => "f1-note-priority/AC-scope", "version" => 1, "wording" => "scope holds"}
    ],
    criteria_lock: "parent-lock",
    max_prompt_tokens: 100_000,
    max_tool_calls: 60,
    deadline: 900,
    write_scope: %{"paths" => ["harness/"], "actions" => []}
  }

  defp ids(prefix),
    do: Enum.map(@parent.criteria, & &1["id"]) |> Enum.filter(&String.contains?(&1, prefix))

  test "a child is the parent with one group's criteria and a fresh lock over just those" do
    {:ok, child} = Delegation.child_item(@parent, ids("AC-answer") ++ ids("AC-check"), 2)

    assert Enum.map(child.criteria, & &1["id"]) == ids("AC-answer") ++ ids("AC-check")
    assert child.criteria_lock != @parent.criteria_lock
    assert child.criteria_lock == Harness.Mission.Catalogue.criteria_lock(child.criteria)
    # Everything else is the parent's, unchanged: goal, prompt, scope, deadline.
    assert child.goal_item == @parent.goal_item
    assert child.prompt == @parent.prompt
    assert child.write_scope == @parent.write_scope
    assert child.deadline == @parent.deadline
  end

  test "unknown criteria ids are refused, sorted" do
    assert {:error, {:unknown_criteria, ["f1-note-priority/AC-nope", "f1-note-priority/AC-zzz"]}} =
             Delegation.child_item(
               @parent,
               ["f1-note-priority/AC-zzz", "f1-note-priority/AC-nope"],
               2
             )
  end

  test "the meters partition the parent's: every child takes the quotient, the first the remainder" do
    {:ok, first} = Delegation.child_item(@parent, ids("AC-answer"), 3)
    {:ok, second} = Delegation.child_item(@parent, ids("AC-check"), 3, 1)
    {:ok, third} = Delegation.child_item(@parent, ids("AC-suite"), 3, 2)

    assert first.max_prompt_tokens + second.max_prompt_tokens + third.max_prompt_tokens ==
             @parent.max_prompt_tokens

    assert first.max_tool_calls + second.max_tool_calls + third.max_tool_calls ==
             @parent.max_tool_calls

    # 100_000 / 3 = 33_333 for everyone, the remainder 1 to index 0.
    assert {first.max_prompt_tokens, second.max_prompt_tokens, third.max_prompt_tokens} ==
             {33_334, 33_333, 33_333}

    # Nothing to partition: an unset meter stays unset.
    {:ok, unset} =
      Delegation.child_item(Map.delete(@parent, :max_tool_calls), ids("AC-answer"), 2)

    assert Map.has_key?(unset, :max_tool_calls) == false
  end

  test "await polls the injected reader until every child settles" do
    children = %{
      "fast" => %{run: %{id: "r1", status: :running, verdict: nil}},
      "slow" => %{run: %{id: "r2", status: :running, verdict: nil}}
    }

    reads = %{
      "r1" => %{id: "r1", status: :completed, verdict: %{"verdict" => "met"}},
      "r2" => %{id: "r2", status: :completed, verdict: %{"verdict" => "not_met"}}
    }

    settled =
      Delegation.await(children,
        reader: fn id -> Map.fetch!(reads, id) end,
        poll_ms: 1,
        timeout_ms: 5_000
      )

    assert settled["fast"].run.status == :completed

    assert Delegation.verdict(settled) == %{
             "verdict" => "not_met",
             "children" => [
               %{
                 "key" => "fast",
                 "status" => "completed",
                 "verdict" => "met",
                 "settled" => true
               },
               %{
                 "key" => "slow",
                 "status" => "completed",
                 "verdict" => "not_met",
                 "settled" => true
               }
             ],
             "counts" => %{"total" => 2, "passing" => 1}
           }
  end

  test "await gives up at its deadline with the last read state, and the verdict stays unknown" do
    children = %{"stuck" => %{run: %{id: "r1", status: :running, verdict: nil}}}

    settled =
      Delegation.await(children,
        reader: fn _id -> %{id: "r1", status: :running, verdict: nil} end,
        poll_ms: 1,
        timeout_ms: 50
      )

    assert settled["stuck"].run.status == :running
    assert Delegation.verdict(settled)["verdict"] == "insufficient"
    assert Delegation.verdict(settled)["counts"] == %{"total" => 1, "passing" => 0}
  end
end
