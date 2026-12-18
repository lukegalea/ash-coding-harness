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

  test "declared weights divide the meters in proportion and still sum to the parent's" do
    weights = [2, 1]
    {:ok, heavy} = Delegation.child_item(@parent, ids("AC-answer"), 2, 0, weights)
    {:ok, light} = Delegation.child_item(@parent, ids("AC-suite"), 2, 1, weights)

    assert {heavy.max_tool_calls, light.max_tool_calls} == {40, 20}
    # 100_000 * 2/3 = 66_666 and 33_333, the remainder 1 to index 0.
    assert {heavy.max_prompt_tokens, light.max_prompt_tokens} == {66_667, 33_333}

    # Equal weights are the default split.
    {:ok, a} = Delegation.child_item(@parent, ids("AC-answer"), 2, 0, [1, 1])
    {:ok, b} = Delegation.child_item(@parent, ids("AC-answer"), 2, 0)
    assert {a.max_tool_calls, a.max_prompt_tokens} == {b.max_tool_calls, b.max_prompt_tokens}
  end

  test "weights that are not the groups' keys, or not positive integers, are refused before anything is defined" do
    groups = %{"a" => ids("AC-answer"), "b" => ids("AC-suite")}

    assert {:error, {:weights_keys, ["a"], ["a", "b"]}} =
             Delegation.fanout_item(@parent, groups, %{}, weights: %{"a" => 1})

    assert {:error, {:weights_not_positive, _}} =
             Delegation.fanout_item(@parent, groups, %{}, weights: %{"a" => 2, "b" => 0})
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

  test "await keeps polling a child that waits on its own tools, and stops at one parked on a person" do
    children = %{
      "mid-step" => %{run: %{id: "r1", status: :waiting, blocked_on: :tools, verdict: nil}},
      "parked" => %{run: %{id: "r2", status: :waiting, blocked_on: :human, verdict: nil}}
    }

    {:ok, reads} = Agent.start_link(fn -> 0 end)

    settled =
      Delegation.await(children,
        reader: fn
          "r2" ->
            %{id: "r2", status: :waiting, blocked_on: :human, verdict: nil}

          "r1" ->
            # Waiting on tools for two polls, then the step lands and the run completes.
            if Agent.get_and_update(reads, &{&1, &1 + 1}) < 2,
              do: %{id: "r1", status: :waiting, blocked_on: :tools, verdict: nil},
              else: %{id: "r1", status: :completed, verdict: %{"verdict" => "met"}}
        end,
        poll_ms: 1,
        timeout_ms: 5_000
      )

    assert settled["mid-step"].run.status == :completed
    assert Agent.get(reads, & &1) >= 3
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

  describe "the respawn ladder" do
    defp child(status, verdict, extra \\ %{}) do
      Map.merge(
        %{mission: %{id: "m"}, run: %{id: "r0", status: status, verdict: verdict}},
        extra
      )
    end

    defp starter(test_pid) do
      fn mission, attrs, _opts ->
        send(test_pid, {:started, mission, attrs})
        {:ok, %{id: "r1", status: :running, verdict: nil}}
      end
    end

    test "a child that ended without a passing verdict is started once more, the others are left" do
      children = %{
        "failed" => child(:failed, nil),
        "unmet" => child(:completed, %{"verdict" => "not_met"}),
        "passed" => child(:completed, %{"verdict" => "met"}),
        "person" => child(:completed, %{"verdict" => "review"}),
        "running" => child(:running, nil),
        "parked" => child(:waiting, nil)
      }

      subjects = %{"failed" => %{subject_id: "w1"}, "unmet" => %{subject_id: "w2"}}

      {out, keys} = Delegation.respawn(children, subjects, starter: starter(self()))

      assert keys == ["failed", "unmet"]
      assert_received {:started, %{id: "m"}, %{subject_id: "w1"}}
      assert_received {:started, %{id: "m"}, %{subject_id: "w2"}}
      refute_received {:started, _, _}
      assert out["failed"].attempts == 2 and out["failed"].run.id == "r1"
      assert out["passed"] == children["passed"]
      assert out["running"] == children["running"]
    end

    test "no child is respawned twice" do
      children = %{"again" => child(:failed, nil, %{attempts: 2})}
      assert {^children, []} = Delegation.respawn(children, %{}, starter: starter(self()))
      refute_received {:started, _, _}
    end

    test "a respawn that cannot be started leaves the child as it was" do
      children = %{"c" => child(:failed, nil)}

      assert {^children, []} =
               Delegation.respawn(children, %{}, starter: fn _, _, _ -> {:error, :nope} end)
    end

    test "settle awaits, respawns the failed child once, awaits again and folds the second run" do
      children = %{
        "ok" => child(:running, nil, %{run: %{id: "r-ok", status: :running, verdict: nil}}),
        "bad" => child(:running, nil, %{run: %{id: "r-bad", status: :running, verdict: nil}})
      }

      reads = %{
        "r-ok" => %{id: "r-ok", status: :completed, verdict: %{"verdict" => "met"}},
        "r-bad" => %{id: "r-bad", status: :failed, verdict: nil},
        "r1" => %{id: "r1", status: :completed, verdict: %{"verdict" => "met"}}
      }

      {settled, keys} =
        Delegation.settle(children, %{"bad" => %{subject_id: "w"}},
          reader: fn id -> Map.fetch!(reads, id) end,
          starter: starter(self()),
          poll_ms: 1,
          timeout_ms: 5_000
        )

      assert keys == ["bad"]
      assert Delegation.verdict(settled)["verdict"] == "met"
    end

    test "settle_once awaits and never respawns: the single-agent baseline's shape" do
      children = %{"solo" => child(:running, nil, %{run: %{id: "r0", status: :running}})}

      {settled, []} =
        Delegation.settle_once(children, %{},
          reader: fn _ -> %{id: "r0", status: :failed, verdict: nil} end,
          starter: fn _, _, _ -> flunk("a baseline run is never started again") end,
          poll_ms: 1,
          timeout_ms: 5_000
        )

      assert settled["solo"].run.status == :failed
      assert Map.get(settled["solo"], :attempts) == nil
    end

    test "a second failure stands: the parent's verdict is the fold of what is left" do
      children = %{"bad" => child(:running, nil, %{run: %{id: "r-bad", status: :running}})}

      reads = %{
        "r-bad" => %{id: "r-bad", status: :failed, verdict: nil},
        "r1" => %{id: "r1", status: :failed, verdict: nil}
      }

      {settled, ["bad"]} =
        Delegation.settle(children, %{},
          reader: fn id -> Map.fetch!(reads, id) end,
          starter: starter(self()),
          poll_ms: 1,
          timeout_ms: 5_000
        )

      assert Delegation.verdict(settled)["verdict"] == "insufficient"
      assert settled["bad"].attempts == 2
    end
  end
end
