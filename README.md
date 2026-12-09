# ash-enterprise-coding-harness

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
  contamination detector, and the parity/hide proof scripts.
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

## The benchmark

`scripts/bench-ab.sh` runs arms — the harness's native loop, a
mission-bound arm, and a competitor coding-agent workbench — over the same
tickets under the same 45-minute wall cap. Scoring runs from a pristine
checkout; agent worktrees are isolated (standalone git repos, no shared
history, paths confined to the workspace), and a contamination detector
annotates every row with `clean` / `probed` / `contaminated` / `tampered`.

## Running it

```sh
bin/devc.sh build          # or: devenv up (Postgres 18, port -> $PGPORT)
cd harness
mix ecto.create && mix ecto.migrate
mix run priv/repo/seeds.exs
mix run priv/first_run.exs # one governed loop
mix test                   # the fast gate (~270 tests)
```

Model endpoints are environment-driven — see the table in
`harness/README.md`. Local OpenAI-compatible endpoints are the default;
cloud providers need `HARNESS_CLOUD_APPROVED=<provider>` plus
`HARNESS_MODEL_KEY=<key>` (see `docs/model-registry.md`). API keys enter
through the environment only.

## License

MIT — see [LICENSE](LICENSE).
