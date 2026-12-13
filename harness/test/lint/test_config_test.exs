defmodule Harness.Lint.TestConfigTest do
  @moduledoc """
  The configuration the suite actually runs under, read from the running system, not from
  `config/test.exs` (docs/design/test-suite/lint.md).

  `config :harness, Oban, testing: :manual` set a key nothing read, so the suite's Oban was
  not manual and `MissionsTest` raced live queues. Reading the file would have passed; the effective
  `Oban.config/0` would not have. The same goes for the flags `config/runtime.exs` derives from the
  environment: it ignores the variables under `:test` ("Test ignores the variable: the suite stays
  hermetic"), and these tests assert the resulting application config, never `System.get_env`, so they
  fail when the promise breaks and hold wherever the suite runs .

  Async: it reads, never writes. No other async module may write these keys (`Harness.Lint.SuiteHygieneTest`).
  """
  use ExUnit.Case, async: true

  @moduletag :lint

  setup_all do
    {:ok, _} = Application.ensure_all_started(:harness)
    :ok
  end

  describe "Oban, as the application booted it" do
    test "is in manual mode: no queue, plugin or stager runs, the peer is isolated and never leader" do
      conf = Oban.config()

      assert conf.testing == :manual
      assert conf.queues == []
      assert conf.plugins == []
      assert conf.stager == false
      assert conf.peer == {Oban.Peers.Isolated, [leader?: false]}
    end

    test "uses the repo of the suite, on the real engine module" do
      conf = Oban.config()
      assert conf.repo == Harness.Repo
      assert conf.engine == Oban.Engines.Basic
    end
  end

  describe "runtime.exs's environment-driven flags hold their :test values" do
    # Each is `config_env() != :test and System.get_env(...)` or `if config_env() != :test, do: ...`
    # in config/runtime.exs: false (or nil) here whatever the environment says.
    @off_in_test [
      :edit_policy,
      :observation_intent,
      :coder_clauses,
      :success_patterns,
      :action_catalog,
      :reasoning_cap,
      :reasoning
    ]

    for key <- @off_in_test do
      test "config :harness, #{inspect(key)} is off" do
        value = Application.get_env(:harness, unquote(key))
        assert value in [false, nil], "#{inspect(unquote(key))} is #{inspect(value)} under :test"
      end
    end

    test "the model's stall policy is the suite's (no stall clock, one attempt), and the lease is the vendor's 300 s" do
      stall = Application.get_env(:harness, Harness.AI.GuardedReqLLM)
      assert stall[:stall_ms] == nil
      assert stall[:attempts] == 1
      assert Application.get_env(:harness, Harness.Execution.StepLease)[:ms] == 300_000
    end

    test "nothing calls the fleet: the fingerprint canary is off" do
      assert Application.get_env(:harness, Harness.Model.Fingerprint)[:enabled] == false
    end
  end

  describe "the suite's own infrastructure" do
    test "the deadline reaper's tick is an hour away: tests call reap/1 themselves" do
      assert Application.get_env(:harness, :deadline_reaper)[:interval_ms] >= 3_600_000
    end

    test "the repo is a test database, never the dev one, with room for overlapping transactions" do
      config = Harness.Repo.config()

      assert config[:database] =~ "test", "the suite is pointed at #{inspect(config[:database])}"
      refute config[:database] in ["harness_dev", "harness_prod"]

      assert config[:pool_size] >= 4,
             "pool_size #{config[:pool_size]}: the overlapping-transaction tests need several connections"
    end

    test "logging is quiet enough to read" do
      assert Logger.level() in [:warning, :error]
    end
  end
end
