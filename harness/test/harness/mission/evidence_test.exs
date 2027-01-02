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

  test "a hidden check under another id loses output and command" do
    hidden = %{
      "id" => "private-check",
      "kind" => "probe",
      "command" => "echo OTHER_SECRET",
      "exit" => 1,
      "output" => "OTHER_SECRET",
      "hidden" => true
    }

    assert [out] = Evidence.agent_run_checks([hidden])
    assert out["id"] == "private-check"
    assert out["exit"] == 1
    refute Map.has_key?(out, "output")
    refute Map.has_key?(out, "command")
  end

  test "hidden checks lose output and command before acceptance reasons; old rows are covered too" do
    hidden = %{
      "id" => "ticket-check",
      "kind" => "probe",
      "exit" => 1,
      "output" => "SECRET",
      "command" => "mix run priv/check.exs",
      "hidden" => true
    }

    old = %{
      "id" => "ticket-check",
      "kind" => "probe",
      "exit" => 1,
      "output" => "SECRET OLD",
      "command" => "mix run old_check.exs"
    }

    visible = %{
      "id" => "other",
      "kind" => "probe",
      "exit" => 1,
      "output" => "shown",
      "command" => "mix run visible.exs"
    }

    assert [
             %{"id" => "ticket-check"} = hidden_out,
             %{"id" => "ticket-check"} = old_out,
             %{"output" => "shown", "command" => "mix run visible.exs"}
           ] = Evidence.agent_run_checks([hidden, old, visible])

    refute Map.has_key?(hidden_out, "output")
    refute Map.has_key?(hidden_out, "command")
    refute Map.has_key?(old_out, "output")
    refute Map.has_key?(old_out, "command")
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
