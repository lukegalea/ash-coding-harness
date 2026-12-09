defmodule Harness.MissionGovernanceTest do
  @moduledoc """
  Unit tests for the P6 governance layer: policy, envelope, lock (the
  mission contract is retired: see `Harness.Mission.Catalogue`). All three are
  pure value modules — no DB, no app boot.
  """
  use ExUnit.Case, async: true

  alias Harness.Mission.{Envelope, Lock, Policy}

  describe "Policy" do
    test "from_term builds a versioned policy with lane defaults" do
      {:ok, %Policy{} = p} =
        Policy.from_term(%{
          version: "2026-11-16.1",
          approved_by: "luke",
          lanes: %{
            routine: %{allow: [:ash_describe, :ash_edit, :memory_search]},
            sensitive: %{allow: [:run_test, :create_worktree], max_per_step: 1}
          }
        })

      assert p.version == "2026-11-16.1"
      assert Map.get(p.lanes, :reserved) != nil
    end

    test "authorize routes by lane: routine approved, sensitive gated, unknown reserved" do
      {:ok, p} =
        Policy.from_term(%{
          version: "v1",
          lanes: %{
            routine: %{allow: [:ash_edit]},
            sensitive: %{allow: [:run_test]}
          }
        })

      assert {:ok, :approved, :routine} = Policy.authorize(p, :ash_edit)
      assert {:ok, :gate, :sensitive} = Policy.authorize(p, :run_test)
      assert {:person_gate, :reserved, _reason} = Policy.authorize(p, :push)
      assert {:ok, :approved, :routine} = Policy.authorize(p, "ash_edit")
    end

    test "a policy without a version is rejected" do
      assert {:error, _} = Policy.from_term(%{lanes: %{routine: %{allow: []}}})
    end
  end

  describe "Envelope" do
    test "consumes usage and reports remaining budgets" do
      env = Envelope.init(%{tokens: 100, wall_ms: 100, steps: 2})
      {:ok, env} = Envelope.consume(env, %{tokens: 40, wall_ms: 30})

      assert env.tokens == 60
      assert env.wall_ms == 70
      assert env.steps == 1
      refute Envelope.exhausted?(env)
    end

    test "exhaustion is a stop condition with reasons, not a raise" do
      env = Envelope.init(%{tokens: 1, wall_ms: 1, steps: 1})

      {:exhausted, env, reasons} =
        Envelope.consume(env, %{tokens: 1, wall_ms: 1})

      assert env.exhausted == reasons
      assert :tokens in reasons
      assert :wall in reasons
      assert :steps in reasons
      assert Envelope.exhausted?(env)
    end

    test "repairs below zero exhausts the repair budget" do
      env =
        Envelope.init(%{
          budget: %{tokens: 1000, wall_ms: 1000, steps: 10},
          policy: %{budgets: %{repairs: 0}}
        })

      {:exhausted, env, [:repairs]} =
        Envelope.consume(env, %{tokens: 1, wall_ms: 1, repair: true})

      assert Envelope.exhausted?(env)
    end
  end

  describe "Lock" do
    test "generate + verify round-trips file and value pins" do
      tmp = Harness.TestTmp.dir("lock-test")
      File.mkdir_p!(tmp)

      try do
        policy_path = Path.join(tmp, "policy.exs")
        File.write!(policy_path, "[version: \"v1\"]")

        {:ok, lock} =
          Lock.generate("m1", %{
            code: {:value, "22a612a8910e819f321f70f9411d94a5dd6decd2"},
            policy: policy_path
          })

        assert lock["mission"] == "m1"
        assert lock["pins"]["code"]["version"] == "22a612a8910e"

        assert {:ok, _} =
                 Lock.verify(lock, %{
                   code: {:value, "22a612a8910e819f321f70f9411d94a5dd6decd2"},
                   policy: policy_path
                 })
      after
        File.rm_rf!(tmp)
      end
    end

    test "a tampered artifact mismatches; a missing artifact mismatches" do
      tmp = Harness.TestTmp.dir("lock-test")
      File.mkdir_p!(tmp)

      try do
        path = Path.join(tmp, "eval.exs")
        File.write!(path, "before")

        {:ok, lock} = Lock.generate("m1", %{eval_suite: path})
        assert {:ok, _} = Lock.verify(lock, %{eval_suite: path})

        File.write!(path, "after")
        assert {:mismatch, ["eval_suite"]} = Lock.verify(lock, %{eval_suite: path})
        assert {:mismatch, ["eval_suite"]} = Lock.verify(lock, %{})
      after
        File.rm_rf!(tmp)
      end
    end

    test "unknown pin keys and unreadable files fail at generate time" do
      assert {:error, _} = Lock.generate("m1", %{bogus: {:value, "x"}})
      assert {:error, _} = Lock.generate("m1", %{policy: "/nonexistent/policy.exs"})
    end
  end
end
