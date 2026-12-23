# Layout, tests and CI

Back to the [README](../README.md).

## Repository layout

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

## Tests and CI

The `:engine`, `:chaos` and `:nightly` test layers are excluded from the
default run; `scripts/engine-tests.sh`, `scripts/chaos.sh` and
`scripts/properties-nightly.sh` run them on demand (`:chaos` also runs
nightly in CI).

Every pull request runs two GitHub Actions workflows, both required checks:
`gate` (format, a warning-free compile, the Ash codegen and domain-map
checks, and the test suite against a Postgres with pgvector) and
`leak-gate`, which scans the changed lines and file names for private
infrastructure detail and fails closed when its term list is missing.
