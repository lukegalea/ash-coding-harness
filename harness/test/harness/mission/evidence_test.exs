defmodule Harness.Mission.EvidenceTest do
  @moduledoc """
  The stamp a mission run's checks get (`Harness.Mission.Evidence.stamp/1`):
  the environment class always, never a CI job; and the tree they ran on
  (`tree/2`), only over a clean worktree. Pure; no database.
  """
  use ExUnit.Case, async: true

  alias AshAcceptance.AgentRun
  alias AshAcceptance.AgentRun.Attestation
  alias Harness.Mission.Evidence

  @commit String.duplicate("a", 40)
  @tree %{"commit" => @commit, "id" => String.duplicate("b", 40)}
  @check %{"id" => "suite", "kind" => "test", "exit" => 0}

  test "checks are stamped with the environment class, never a CI job" do
    assert [%{"environment" => "test"} = stamped] = Evidence.stamp([@check])
    refute Map.has_key?(stamped, "ci")
  end

  test "the tree is the worktree's HEAD only when it was clean: no tree names uncommitted code" do
    assert Evidence.tree(@tree, true) == @tree
    assert Evidence.tree(@tree, false) == nil
  end

  test "an environment class outside the journey vocabulary is refused" do
    assert Evidence.class!(:operated) == "operated"

    assert_raise ArgumentError, ~r/not one of test, staging, operated/, fn ->
      Evidence.class!("eval")
    end
  end

  test "a stamped check is still not attested: no CI job ran it" do
    [stamped] = Evidence.stamp([@check])

    run =
      AgentRun.new!(%{
        "id" => "r",
        "agent" => "a",
        "status" => "completed",
        "tree" => @tree,
        "checks" => [stamped]
      })

    assert {:unattested, ["no CI job is recorded"]} = Attestation.of(run, stamped)
  end
end
