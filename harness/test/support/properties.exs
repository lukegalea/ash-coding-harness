# Shared by the property tests (docs/design/test-suite/properties.md). Each test file loads it with
# `Code.require_file("../support/properties.exs", __DIR__)`; it is not a test file itself.
#
# One switch, no process environment: the gate runs every property at a small `max_runs` with a FIXED seed
# (the same cases on every host, every run, so a red gate is a defect, never a roll of the dice); the
# nightly runs `mix test --include nightly test/properties` (scripts/properties-nightly.sh), which this
# module reads off ExUnit's own configuration: deep `max_runs`, and the seed ExUnit printed for the run
# ("Randomized with seed N"), also printed here per property. A failure replays with
# `mix test --include nightly test/properties --seed N`: every generator is driven by that one seed.
defmodule Harness.Properties do
  @moduledoc false

  # The date of the layer; any constant would do.
  @gate_seed 20_261_213

  @doc "True when the run was asked to include `:nightly` tests (`--include nightly` / `--only nightly`)."
  def deep? do
    Enum.any?(ExUnit.configuration()[:include] || [], fn
      :nightly -> true
      {:nightly, _} -> true
      _ -> false
    end)
  end

  @doc """
  `{seed, max_runs}` for the property `label`: the fixed gate seed and `gate_runs` examples, or ExUnit's seed
  (printed) and `deep_runs` when deep. Used as `check all ..., initial_seed: seed, max_runs: runs do`
  (`check all` only reads a literal keyword list as options).
  """
  def plan(label, gate_runs, deep_runs \\ 500) do
    if deep?() do
      seed = ExUnit.configuration()[:seed]
      IO.puts("[properties] #{label}: seed=#{seed} max_runs=#{deep_runs}")
      {seed, deep_runs}
    else
      {@gate_seed, gate_runs}
    end
  end

  @doc """
  One property through `Harness.Verify.Property.check/4`, failing the test with
  the counterexample when it does not hold.

  The seed: `HARNESS_PROPERTY_SEED` when set (a recorded failure replays its
  exact cases and shrink), else what `plan/3` decides — the gate's fixed seed,
  so a red gate stays the same cases on every host, or ExUnit's seed when deep.
  `opts` pass through to `check/4` (`:max_runs`, `:evidence_path`), with
  `:gate_runs` naming the gate-depth run count (default 100).
  """
  def probe(label, generator, fun, opts \\ []) do
    gate_runs = Keyword.get(opts, :gate_runs, 100)
    {planned_seed, planned_runs} = plan(label, gate_runs)

    opts =
      opts
      |> Keyword.put(:seed, env_seed() || Keyword.get(opts, :seed) || planned_seed)
      |> Keyword.put_new(:max_runs, planned_runs)

    case Harness.Verify.Property.check(label, generator, fun, opts) do
      :ok ->
        :ok

      {:error, counterexample} ->
        raise ExUnit.AssertionError,
          message: """
          property failed: #{label}
          #{Jason.encode!(counterexample, pretty: true)}
          replay: HARNESS_PROPERTY_SEED=#{counterexample.seed} mix test <this file>, or \
          mix harness.replay #{counterexample.replay}\
          """
    end
  end

  defp env_seed do
    case System.get_env("HARNESS_PROPERTY_SEED") do
      nil ->
        nil

      text ->
        case Integer.parse(String.trim(text)) do
          {seed, ""} -> seed
          _ -> nil
        end
    end
  end
end
