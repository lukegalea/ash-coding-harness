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
      # The shared asker (`AshAsker.*`): the address a record cites, the answer type, the
      # spend guard, the run machinery, the toolset and the port's `ask` call. The fixture is
      # its first host (`Fixture.AskerHost`). Pinned by
      # commit, as the other packages the fixture's records and grader read.
      {:ash_asker,
       github: "lukegalea/ash_asker", ref: "15585e6d346a56d2d895a4de834d8bb0aeb7feae"},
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
      # The overlay (`docs/ontology.json`): which types exist, what backs each one and
      # which actions it offers. `mix fixture.ask` regenerates it and builds the asker's
      # agent version from it alone. Pinned by commit, so a change to the overlay's
      # format reaches the fixture only through a pin bump.
      {:ash_ontology,
       github: "lukegalea/ash_ontology", ref: "fa39f81bc1c9b1fe0c613929cc8183d32f832e0a"},
      # The address a record cites evidence in (`AshProvenance.Address`), at the pin the
      # harness and the grader use, so the asker writes the text the grader reads.
      # ash_strangler (through ash_agent) names it optionally with no ref; the override
      # settles the one pin.
      {:ash_provenance,
       github: "lukegalea/ash_provenance",
       ref: "0de973b389ad1997c519cf0a953fc96494840daa",
       override: true},
      # The semantic manifest the overlay is generated from
      # (`AshAgentTools.semantic_manifest/1`). The harness's vendored checkout.
      {:ash_agent_tools, path: "../../../../../vendor/ash_agent_tools", override: true},
      # The record an answer is written as (`AshAcceptance.AgentRun`), built from the
      # run's rows by `AshAcceptance.AgentRun.Records`. The harness's vendored checkout,
      # with the ash_journeys pin the harness settles.
      {:ash_acceptance, path: "../../../../../vendor/ash_acceptance", override: true},
      {:ash_journeys,
       github: "lukegalea/ash_journeys",
       ref: "c47f46c2c20fe2f93a13917f42f1ac005a686047",
       override: true},
      # ash_agent asks for v0.1.0, ash_a2ui (through ash_ontology) for v0.2.0; the lock
      # already held v0.2.0, and the override settles the one spec.
      {:scoped_env, github: "lukegalea/scoped_env", tag: "v0.2.0", override: true},
      # ash_agent_tools declares ash_state_machine `~> 0.2.13` (optional); the fixture's
      # lock already held 0.3.1 through ash_agent, and the override keeps it.
      {:ash_state_machine, "~> 0.3.1", override: true},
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
