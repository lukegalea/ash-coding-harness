defmodule Fixture.MixProject do
  @moduledoc """
  A small Ash application for the ontology benchmark: one landing type keyed by raw
  source keys and two modelled types projected from it. It is built and loaded in its
  own VM, never inside the harness's, so the code that answers questions over it runs
  where its resources are loaded.
  """
  use Mix.Project

  def project do
    [
      app: :fixture,
      version: "0.1.0",
      elixir: "~> 1.18",
      start_permanent: Mix.env() == :prod,
      elixirc_paths: elixirc_paths(Mix.env()),
      # Outside priv/: the harness formats priv/**/*.{ex,exs}, which would reach the
      # fixture's dependencies. The harness's own _build/ is ignored by git and by it.
      deps_path: Path.expand("../../../../_build/fixture/deps", __DIR__),
      build_path: Path.expand("../../../../_build/fixture/build", __DIR__),
      deps: deps(),
      aliases: aliases()
    ]
  end

  def application do
    [extra_applications: [:logger], mod: {Fixture.Application, []}]
  end

  defp elixirc_paths(:test), do: ["lib", "test/support"]
  defp elixirc_paths(_env), do: ["lib"]

  defp deps do
    [
      {:ash, "~> 3.42"},
      {:ash_postgres, "~> 2.16"},
      # The read tools the asker is offered: one per read action, with filter, sort,
      # limit and a result type (rows, count, exists or one aggregate).
      {:ash_ai, "~> 1.5"},
      # The toolset an agent run offers (`AshAgent.Run.Toolset`) and the effects
      # declarations it reads. The harness's vendored checkout, at the SHA in
      # vendor/PINS.md, so the fixture and the harness run the same package.
      {:ash_agent, path: "../../../../../vendor/ash_agent", override: true},
      # The platform base and its grant model: grants are rows, and a policy check
      # reads a precomputed actor context, never a query.
      {:ash_platform,
       github: "lukegalea/ash_platform", ref: "0fd6fffbeece58609942afc023335b8f40e861b7"},
      # Ash's policy authorizer needs a SAT solver.
      {:simple_sat, "~> 0.1"},
      {:jason, "~> 1.4"}
    ]
  end

  defp aliases do
    [
      setup: ["deps.get", "ash.setup"],
      test: ["ash.setup --quiet", "test"]
    ]
  end
end
