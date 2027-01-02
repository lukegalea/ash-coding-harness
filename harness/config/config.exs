import Config

# Mix tasks that operate on repositories (ash_postgres.create/migrate,
# oban.install, ecto.rollback) resolve repos through this config. Without it
# they silently no-op on a multi-repo-looking app — the 2026-11-14
# "migrate ran, zero tables created" failure.
config :harness, ecto_repos: [Harness.Repo]

# Cap mix's parallel compile. On this 24-core box the default (one job per
# core) exhausts what the compiler processes can address and the BEAM then
# dies non-deterministically mid-compile (v3_core/SSA asserts, "bad tag for
# 0x80", segfaults — observed across yamerl/decimal/postgrex/iterex/req_llm
# on 2026-11-14). The vendor CI runs on 4-core runners, where the same
# compiler never shows it; 8 jobs keeps the build fast while matching a
# load regime the toolchain is known to survive.
config :elixir, :elixirc, jobs: 8

# Ash 3.37 requires an explicit string-length count. Codepoints is what the
# SQL data layer counts, so `max_length` bounds the stored size and
# validation agrees between Elixir and the database.
config :ash, default_string_length_count: :codepoints

# `:harness_term` is the harness's `:term` (bytea external term) with the
# `:safe` decode flag removed — the built-in's safe decode proved
# non-deterministic on the pinned toolchain (see
# Harness.Type.HarnessTerm). Read-only docs: the swap is invisible
# at the storage level (same `:binary` column, same encoder).
config :ash, custom_types: [harness_term: Harness.Type.HarnessTerm]

# The one domain of the harness (silences Ash's config-inclusion warning).
config :harness,
  ash_domains: [Harness.Domain, Harness.Telemetry.SpanStore, Harness.Exemplar.Domain]

# The model registry: llm_db's catalogue (models.dev,
# OpenRouter and provider APIs, refreshed upstream) plus this overlay for the
# Local model providers. We maintain only these entries. Execution still routes through
# `Harness.AgentRuntime`'s model map (runtime.exs); this is the metadata the
# engine reads (context window, capabilities) via `Harness.Model.Registry`.
# The declared weights revision lives in `config :harness, :local_model` (a claim);
# `Harness.Model.Fingerprint` is the behavioural check.
config :llm_db,
  custom: %{
    vllm: [
      name: "Local coder serve",
      base_url: "http://localhost:8080/v1",
      models: %{
        "local-coder/qwen3.8-27b" => %{
          name: "Qwen3.8 27B (Local)",
          family: "qwen3",
          capabilities: %{chat: true, tools: %{enabled: true}, reasoning: %{enabled: true}},
          limits: %{context: 262_144, output: 32_768},
          cost: %{input: 0.0, output: 0.0}
        }
      }
    ],
    local_judge: [
      name: "Local judge models (typesafe API)",
      base_url: "http://localhost:8080",
      models: %{
        "judge-model:e4b" => %{capabilities: %{chat: false}, cost: %{input: 0.0, output: 0.0}},
        "judge-model:12b" => %{capabilities: %{chat: false}, cost: %{input: 0.0, output: 0.0}},
        "decider:4b" => %{capabilities: %{chat: false}, cost: %{input: 0.0, output: 0.0}}
      }
    ],
    local_embed: [
      name: "Local embeddings (llama.cpp)",
      base_url: "http://localhost:8080/v1",
      models: %{
        "Qwen3-Embedding-0.6B" => %{
          capabilities: %{chat: false, embeddings: true},
          limits: %{context: 32_768},
          cost: %{input: 0.0, output: 0.0}
        }
      }
    ]
  }

# The keyed model registry : which models a run can be pointed at by
# HARNESS_MODEL_KEY. Data only, no secrets (config/models.exs). `active:` is set
# in runtime.exs from the run's environment.
config :harness, Harness.Model.Registry,
  entries: elem(Code.eval_file(Path.join(__DIR__, "models.exs")), 0)

# The repository is Harness.Repo (AshPostgres.Repo); each resource names it
# in its own `postgres` block. The datasource itself is in runtime.exs.

# The Oban engine that AshOban's triggers enqueue onto. Queues are named
# after the triggers (AshOban's default): step and recover for run
# lifecycles, execute and reconcile for governed effects. A slow model or
# a slow effect must not hold up the other lane, so each has its own
# budget.
config :harness, :oban,
  # Oban 2.24: the engine, postgres notifier, and stager all resolve the
  # Ecto repo from this key (a module with config/0). Absent, Oban.Config
  # defaults it to nil and the notifier child crashes at boot.
  repo: Harness.Repo,
  cron: [
    # AshOban requires the cron baseline in the app config; the vendor's
    # lease/recover triggers are scheduled jobs, not crontab entries.
    crontab: []
  ],
  plugins: [
    # A trigger's scheduler job is unique while `executing`, so one orphaned by a
    # hard BEAM stop (the bench's one-shot scripts end with System.halt/1) switches
    # that sweep off for every later BEAM on the database.
    {Harness.Oban.SchedulerRescue, domains: [Harness.Domain]},
    # A job a hard BEAM stop left `executing` is unique over its record (AshOban's workers are
    # `unique: [period: :infinity, states: :incomplete]`), so the `:execute` sweep can never enqueue a
    # tool call's job again and the run parks until its deadline (docs/design/test-suite/chaos.md).
    # Lifeline puts such a job back to `available` (or `discarded` once its attempts are spent) when it
    # has been `executing` for `rescue_after`. It judges by time alone, never by whether the job's
    # process is alive, so `rescue_after` MUST exceed the longest legitimate job: 3600 s against a
    # ceiling of 1810 s (a shell tool at the kit's 1800 s cap plus `timeout -k 10`) and a step lease of
    # at most 1800 s. `ProdObanConfigTest` derives the ceiling from the tools and fails when this stops
    # holding; the derivation and the residual risk are in docs/design/test-suite/chaos.md.
    {Oban.Lifeline, rescue_after: {1, :hour}},
    # `oban_jobs` takes about 6,000 rows a day from the four minutely sweeps alone. 7 days keeps a
    # failed (`discarded`) job readable for a post-mortem; the censuses under scripts/ read `completed`
    # sweep rows and need a draw's whole window, which is hours.
    {Oban.Pruner, max_age: {7, :days}}
  ],
  queues: [
    # The slot's trim sweep is the only promotion sweep scheduled in this
    # recording-only step; reading and purge are left unscheduled by
    # Harness.Oban.Config. The ShadowRun replay trigger's queue is registered
    # so the missing-queue check stays on, but its cron is false and no
    # recording-only path enqueues on it.
    ash_promotion_sweeps: 2,
    ash_promotion_shadow: 2,
    default: 4,
    step: 16,
    recover: 4,
    execute: 16,
    reconcile: 4
  ]

# The promotion lifecycle (the promotion-slots design note, PR #288): the four
# host resources and the host behaviours the package reads — the package never
# reads a table or a host module itself (`AshPromotion.Info`). The modules are
# the same in every environment, so this is the one place; nothing moves per env.
config :ash_promotion,
  slot: Harness.Promotion.Slot,
  candidate: Harness.Promotion.Candidate,
  shadow_run: Harness.Promotion.ShadowRun,
  seam_row: Harness.Promotion.SeamRow,
  proposal: Harness.Promotion.Proposals,
  residual: Harness.Promotion.Residual

# What a run's step calls: the model spec and the options every
# `stream_text/3` gets (Harness.AgentRuntime). Endpoint identity and
# limits are set in runtime.exs from environment.
config :harness, Harness.AgentRuntime,
  req_llm_opts: [
    max_tokens: 32_768
  ]

# Optional service principals per agent key (`Harness.Execution.Identity`): a map of
# agent keys to their publish authority (`%{"type" => "automation", "name" => ...}`)
# and a map of service principal names to roles granted to their actors. Empty
# means every seeded version runs as its requester and no service actor has a grant.
config :harness, :agent_authorities, %{}
config :harness, :service_principals, %{}

import_config "#{config_env()}.exs"
