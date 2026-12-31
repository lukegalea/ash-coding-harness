defmodule Harness.MixProject do
  use Mix.Project

  def project do
    [
      app: :harness,
      version: "0.1.0",
      elixir: "~> 1.20",
      start_permanent: Mix.env() == :prod,
      compilers: Mix.compilers(),
      ecto_repos: [Harness.Repo],
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger, :crypto],
      mod: {Harness.Application, []}
    ]
  end

  defp deps do
    [
      # Floors track the vendored extensions (vendor/PINS.md); hex resolves
      # the single shared version they all require (pinned in mix.lock).
      # Format rule (learned the hard way): a *hex* dep's requirement string
      # is validated by hex, which takes ONE comparison or a `~>` with at
      # least two segments — "and"/"," joins and one-segment `~>` are
      # rejected (path deps go through mix/Version, which accepts all of
      # those); comparisons additionally need three version segments.
      {:ash, ">= 3.33.6"},
      {:ash_sql, ">= 0.8.4"},
      {:ash_postgres, ">= 2.14.0"},
      {:ash_oban, ">= 0.9.0"},
      {:oban, ">= 2.18.0"},
      # Oban 2.24's `mix oban.install` (its tables: oban_jobs, oban_peers, ...)
      # runs through igniter, which is an optional oban dep; we need it, so we
      # materialize it here the same way ash_ai does.
      {:igniter, "~> 0.5"},
      {:req_llm, ">= 1.28.0"},
      # The embeddings client (Harness.Memory.Embedder) calls Req directly;
      # it resolves transitively through req_llm, so declare it explicitly.
      {:req, ">= 0.5.0"},
      # The model catalogue (models.dev et al.) behind req_llm; the harness
      # reads it directly for the local-fleet overlay (Harness.Model.Registry).
      {:llm_db, ">= 2026.11.0"},
      {:finch, ">= 0.19.0"},
      {:jason, "~> 1.4"},
      # Split measures and record digests round ratios through Decimal and
      # never let a float cross the boundary (Harness.Induction.*).
      {:decimal, "~> 3.2"},
      # Structured edits (Harness.Edit.*): symbol spans come from
      # Sourceror ranges, codemods run through ex_ast, and a JSON edit can
      # check its result against a JSON Schema. ex_ast and jsv also arrive
      # transitively (igniter, req_llm); declared here because the harness
      # calls them directly.
      {:sourceror, "~> 1.2"},
      {:ex_ast, "~> 0.16"},
      {:jsv, "~> 0.28"},
      {:telemetry, "~> 1.1"},
      # Run events (`Harness.Events`) are published on a PubSub. Already in the lock, under phoenix.
      {:phoenix_pubsub, "~> 2.1"},
      # ash_judgments imports Telemetry.Metrics and declares
      # telemetry_metrics as an *optional* dep ("hosts without it" build
      # fine only if they never compile ash_judgments — the vendor chains
      # don't). We do, so the host must materialize it. Since telemetry
      # 1.4.0 the Elixir Metrics layer lives in this package, not in
      # telemetry itself (1.4.x is pure Erlang).
      {:telemetry_metrics, "~> 1.0"},
      # Ash's authorizer verifies field policies with a SAT solver at module
      # load (spark catches the missing-solver exception as a compile warning;
      # policy checks then misbehave at runtime). Pure Elixir, no NIF - the
      # same pick the vendor ships (ash_agent: only :test).
      {:simple_sat, "~> 0.1"},
      # ash_ai is hex again (2026-12-02, R1): the fork's one commit shipped
      # upstream in 1.4.0. The vendored copies below override the hex
      # requirements of the other path deps; their SHAs are in vendor/PINS.md.
      {:ash_ai, "~> 1.5"},
      {:ash_agent, path: "../vendor/ash_agent", override: true},
      {:ash_judgments, path: "../vendor/ash_judgments", override: true},
      # Acceptance criteria, the agent-run evidence source and its observation
      # kinds: the missions' done-condition (`Harness.Mission.DoneCondition`)
      # evaluates criteria with `AshAcceptance.AgentRun.Criterion`, which
      # ash_agent reaches by name at run time (it does not depend on it).
      {:ash_acceptance, path: "../vendor/ash_acceptance", override: true},
      # ash_acceptance pins ash_journeys by ref; ash_agent_tools declares it
      # optional with no ref. The host settles the one spec.
      {:ash_journeys,
       github: "lukegalea/ash_journeys",
       ref: "c47f46c2c20fe2f93a13917f42f1ac005a686047",
       override: true},
      # The provenance explainer (`AshProvenance.AgentRun.explain/3`,
      # `Harness.Mission.Explainer`). ash_judgments brings this dep already;
      # the explicit pin settles the one ref (#2, agent-run explanation) and
      # the override wins over any other declaration of it.
      {:ash_provenance,
       github: "lukegalea/ash_provenance",
       ref: "c6bb3ae85b2d5cdd99cd532bea44c1056dc4f93c",
       override: true},
      # The mapping engine behind `Harness.Work` (#174, #175): versioned
      # schema mappings, the survivorship fold and attribute assertions as
      # resource macros the harness instantiates on its own base. The spike
      # (docs/design/2026-12-23-work-repo-governance.md) found it fits. It
      # brings its sibling for the event ledger and the keyed digest; both
      # refs are merged heads of `main` with green CI, and `ash_provenance`
      # keeps the explicit pin above (the override settles its one ref).
      {:ash_mdm,
       github: "lukegalea/ash_mdm",
       ref: "eea1c68605291849316de9d3aef6122db54a201c",
       override: true},
      {:ash_discrete_business_events,
       github: "lukegalea/ash_discrete_business_events",
       ref: "ed45499f63d536637b476c5ed9d315fba2544d72",
       override: true},
      # The promotion lifecycle (the promotion-slots design note, PR #288): a
      # slot serves one current implementation and changes only by promotion.
      # The pin is the merged head of `main` whose upstream CI is green.
      {:ash_promotion,
       github: "lukegalea/ash_promotion", ref: "2ce8163ce8454c8c8b3b2ce42a6f4da6eb98e019"},
      # The package declares `ash_rules` optional; the pinned package's rule
      # decoder (`AshPromotion.Kind.Rule`) compiles against it, and a compile
      # that cannot see the module fails the type checker. The harness hosts
      # no rule slot yet, but the module has to be here to compile the
      # package at all. The pin is the merged head of `main`, CI green.
      {:ash_rules,
       github: "lukegalea/ash_rules",
       ref: "57212a4afc28a71e4950d5015d81234bab0335fe",
       override: true},
      # The read-only GitHub operations behind the work adapter: rulesets, branch
      # protection, issues, pull requests and checks, exposed through AshOperations.
      # Pin the merged green commit so the adapter can depend on the reads.
      {:ash_operations_github,
       github: "lukegalea/ash_operations_github", ref: "833036073ded922e6c3e71201009acf7d59db723"},
      # Two declarants disagree on this tag: the vendored ash_agent asks for
      # v0.2.0 and ash_open_lineage (through ash_mdm) for v0.1.0. The vendor's
      # wins, which is what the lock already held; the override settles it now
      # that a second declarant exists.
      {:scoped_env,
       git: "https://github.com/lukegalea/scoped_env.git", tag: "v0.2.0", override: true},
      # The Ash introspection/edit facade (P3): the MCP daemon
      # (`mix ash_agent.serve`) runs in mission worktrees, and the
      # `ash_agent.edit` JSON task is invoked through it. It also carries
      # the ash_ai adapter, so the vendor override applies to it too.
      {:ash_agent_tools, path: "../vendor/ash_agent_tools", override: true},
      # The symbolic-induction kernel: a pure, zero-dependency package. One Space per
      # harness IR lives under Harness.Induction.*; the kernel proposes and never
      # decides. Upstream extracted it from ash_enterprise into its own repository
      # and deleted the sparse path there, so this pins the standalone repository's
      # head; bump when upstream moves. `override`: ash_agent_tools pins an earlier commit
      # of the same repository (an ancestor of this one); drop it when the two pins meet.
      {:ash_induction,
       git: "https://github.com/lukegalea/ash_induction.git",
       ref: "badf5ce2ab7ad2859540cd9a3565de444ff45f12",
       override: true},
      # The two vendors disagree on ash_state_machine (ash_agent: `~> 0.2`,
      # ash_agent_tools: `~> 0.2.13`); the intersection is what we pin here
      # with the override that unifies them.
      {:ash_state_machine, "~> 0.2.13", [env: :prod, override: true]},
      # `ash_agent.serve` needs a real HTTP surface: plug + bandit.
      # (Phoenix's bandit is optional, so it never materialized on its own.)
      {:plug, "~> 1.16"},
      {:bandit, "~> 1.5"},
      # Property tests (test/properties). Already in mix.lock (1.4.0): ash requires it in every
      # environment, so it is declared here without an :only restriction (a restriction diverges from
      # ash's own requirement and mix refuses the dependency set).
      {:stream_data, "~> 1.0"}
    ]
  end
end
