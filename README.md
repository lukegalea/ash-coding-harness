# ash-coding-harness

An Ash-native coding harness: one process that runs governed agent work —
agent versions, runs, steps and invocations — with mission-bound goals,
deterministic done-checks, a model-call journal, and an A/B benchmark that
measures it against coding-agent workbenches on the same tickets.

It composes the public `ash_agent` / `ash_agent_tools` / `ash_judgments` /
`ash_acceptance` / `ash_journeys` extension family (pinned under `vendor/`).

## Layout

- `harness/` — the harness (an Ash Mix app, no Phoenix): the execution plane
  (agent versions, runs, steps, invocations), the project catalog, missions,
  workspaces, the model-call journal, and the governed file effect.
  See `harness/README.md`.
- `harness/missions/m1-ash-bench/` — the A/B benchmark: feature, regression,
  lookup and replay tickets with fixtures, check scripts and acceptance
  criteria.
- `scripts/` — the bench drivers (`bench-ab.sh`, `bench-lib.sh`), the
  contamination detector, and the checks/hide proof scripts.
- `vendor/` — pinned clones of the extensions (gitignored); SHAs in
  `vendor/PINS.md`. `bin/setup-vendors.sh` bootstraps them.
- `.devcontainer/` + `devenv.nix` — the development environment
  (Elixir 1.20.5 / OTP 28.5.0.9, PostgreSQL 18 + pgvector).

## The mission model

A **mission** binds a run to a goal (an `ash_acceptance` item), an envelope
(deadline, steps, tool calls, tokens), a write scope, and a person's
approval. The done-condition evaluates deterministic criteria — check
scripts, the test suite, the file footprint — and only involves a judge or a
person when the facts cannot decide. Approval digests cover the write scope
and agent version, so a stale approval fails closed.

## Loop guards

The loop's guards are environment-tunable (defaults in
`harness/config/runtime.exs`). The context-window guard stops a run before it
overflows the model's window — `HARNESS_CONTEXT_WINDOW` overrides the window,
taken from the active registry model's entry by default;
`HARNESS_WINDOW_GUARD=off` turns the guard off. Every model call carries a
first-token deadline (`HARNESS_TTFB_MS`, ten minutes by default) and a
whole-call bound under the step's lease, so a hung endpoint cannot hold a
run. `HARNESS_REASONING_REPLAY=drop` — or `keep:N`, the latest N turns —
trades replayed reasoning for context.

## The benchmark

`scripts/bench-ab.sh` runs arms — the harness's native loop, its raw-shell
baseline, budget-limited and mission-bound variants, and the omp coding-agent
workbench — over the same tickets under the same 45-minute wall cap. Scoring
runs from a pristine checkout; agent worktrees are isolated (standalone git
repos, no shared history, paths confined to the workspace), and a
contamination detector annotates every row with `clean` / `probed` /
`contaminated` / `tampered`.

A ticket is markdown: a `prompt:` header (multi-paragraph, indented
continuation lines), then `setup:`, `check:` and `expect:` lines the
done-condition evaluates. The omp arms take their model, profile, config
overlay and workbench checkout through the `AB_OMP_*` environment; the
overlays in `harness/priv/bench/` (`omp-bench.yml`, `omp-profile/`,
`omp-profile-or27/`) pin one model across every role so a same-model
comparison stays same-model. `--check-arms` validates the arm tokens before
anything runs.

## Running it

```sh
bin/devc.sh build          # or: devenv up (Postgres 18, port -> $PGPORT)
cd harness
mix ecto.create && mix ecto.migrate
mix run priv/repo/seeds.exs
mix run priv/first_run.exs # one governed loop
mix test                   # the fast gate (~1,300 tests)
```

The `:engine`, `:chaos` and `:nightly` test layers are excluded from the
default run; `scripts/engine-tests.sh`, `scripts/chaos.sh` and
`scripts/properties-nightly.sh` run them on demand (`:chaos` also runs
nightly in CI).

Every pull request runs two GitHub Actions workflows, both required checks:
`gate` (format, a warning-free compile, the Ash codegen and domain-map
checks, and the test suite against a Postgres with pgvector) and
`leak-gate`, which scans the changed lines and file names for private
infrastructure detail and fails closed when its term list is missing.

Model endpoints are environment-driven — see the table in
`harness/README.md`. Local OpenAI-compatible endpoints are the default;
cloud providers need `HARNESS_CLOUD_APPROVED=<provider>` plus
`HARNESS_MODEL_KEY=<key>` (see `docs/model-registry.md`). API keys enter
through the environment only: a registry entry names the environment
variable that carries its credential, and no literal credential is
committed.

## License

MIT — see [LICENSE](LICENSE).
