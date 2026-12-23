defmodule CqGrader.MixProject do
  @moduledoc """
  The competency-question grader for the ontology benchmark: it grades what an asker
  run wrote (`AshAcceptance.AgentRun` JSON) against the key file an oracle wrote for the
  draw, under the CQ template, and gives one row per draw (`CqGrader.grade/4`). It is
  its own Mix project, built apart from the harness and from the app under test, and it
  never loads, imports or names a module of that app: it refuses to grade when one is
  loaded (`CqGrader.Isolation`).
  """
  use Mix.Project

  def project do
    [
      app: :cq_grader,
      version: "0.1.0",
      elixir: "~> 1.18",
      elixirc_paths: elixirc_paths(Mix.env()),
      # Outside priv/: the harness formats priv/**/*.{ex,exs}, which would reach the
      # grader's dependencies. The harness's own _build/ is ignored by git and by it.
      deps_path: Path.expand("../../../../_build/grader/deps", __DIR__),
      build_path: Path.expand("../../../../_build/grader/build", __DIR__),
      deps: deps()
    ]
  end

  def application do
    [extra_applications: [:logger, :crypto]]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      # The run record (`AshAcceptance.AgentRun`), the lock the CQ templates are held
      # under, and the probe observation a locked criterion reads. The harness's
      # vendored checkout, at the SHA in vendor/PINS.md.
      {:ash_acceptance, path: "../../../../../vendor/ash_acceptance", override: true},
      # The address form evidence is cited in (`AshProvenance.Address`), at the ref the
      # harness pins in its own mix.exs.
      {:ash_provenance,
       github: "lukegalea/ash_provenance", ref: "0de973b389ad1997c519cf0a953fc96494840daa"},
      # JSON Schema validation of templates and run records (`../cq/*.schema.json`).
      {:jsv, "~> 0.28"},
      {:jason, "~> 1.4"}
    ]
  end
end
