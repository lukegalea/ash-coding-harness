# Reconciliation: the public harness and the private line

This repository is the public line of the coding harness. A second, private
line carries the unsanitised history of the same product. This record states
how the two relate, which side is canonical for what, and what this
reconciliation changed. It was written on 2026-12-09.

## What was compared

- The public line's `main` at `6fb2a68` and the private line's `main` at
  the time. The histories are unrelated; the comparison is between trees,
  not commits.
- Method: a full tree diff between the two checkouts, then an
  identifier-token comparison of the 122 shared non-document source files
  (comments, docstrings and string literals stripped) to separate real
  drift from sanitisation renames.
- Tree diff result: 94 files modified, 94 private-only, 1 public-only
  (`REUSE.toml`).
- Identifier comparison result: every differing identifier across the 122
  shared files is a sanitisation rename (internal environment names mapped
  to neutral ones such as `local`/`default`/`chat`/`judge-model`), except
  the two defects fixed below.

## What is canonical for what

| Concern | Canonical | Evidence |
|---|---|---|
| Product code (`harness/lib`, `harness/test`, `harness/config`, `harness/missions`, `harness/priv`, `scripts/bench-*.sh`, `gate-worktree.sh`, `variant-bench.sh`) and the design notes that describe it | **Public, and only public** (from 2026-12-14; see "Working origin") | identical apart from rename tokens across the 122 shared files when this record was written |
| Vendor pins (`vendor/PINS.md`) and `harness/mix.exs` | Both, identical | the four SHAs and the dependency list match |
| `harness/mix.lock` | Public since this record (it was one line behind) | `ash_provenance` synced here |
| Environment and host wiring: deployment topology, endpoints, docker hosts, the 31 host-wired scripts | Private | public carries only localhost, env-driven defaults |
| Architecture history: design contracts, handoffs, research, review, tickets | Private | the public tree is what they describe |
| Public-hygiene gate | Public: `scripts/leak-gate.sh`, run on every pull request by CI and on every push by a hook (`docs/design/leak-gate.md`); the name list it needs is a secret held outside the repository | it gates a push of this repository |
| Licence and REUSE | Public (MIT, `REUSE.toml`) | public-only file |

## Working origin

**Since 2026-12-14 this repository is the only origin of product code.** Every
change to the harness's code, tests, configuration, mission fixtures, bench
scripts and the design notes about them is authored here, reviewed here, and
gated here. Nothing is ported from the private line any more: two origins
meant a port step, and the port step is where errors entered (a private
profile name left in a test, a lookup keyed by a private name, a threshold
counting private fixtures).

The private line becomes an overlay. It keeps what must not be public:
handoffs, journals and tickets; fleet and host-wired scripts; the real
configuration for its serves; the private domain terms; its unsanitised
history. It takes this repository as its upstream, as it takes any
dependency, and authors no product code of its own. How it does that is the
private line's decision; this record writes nothing there, and until the
private line acts, its copy of the product code is a stale mirror, not a
rival.

What keeps a public origin safe is the leak gate: no change reaches `main`
without passing `scripts/leak-gate.sh` in CI (`docs/design/leak-gate.md`).
The earlier rule, a sanitising step on the way out, is gone with the second
origin.

## Architecture decisions the public tree still honours

Each line below names a contract the public tree implements.

- The mission mechanism: goal, envelope, done-condition, evidence.
- The native engine path, slices 3.x: `Harness.Execution.Runner` /
  `Harness.Execution.Executor`, `Harness.Loop.*`, `Harness.Edit.*`.
- The P3 slice contracts: `Harness.Daemons.Pool`, `Harness.Mcp.Client`,
  `Harness.Tools.Daemon`.
- P4 memory v1: `Harness.Memory.*`.
- Orchestration slice A: `Harness.Loop.Handles`.
- The runner-node seam: `Harness.Execution.Executor` with an `InVm`
  implementation; a remote `RunnerNode` exists in neither line.

Superseded: the earlier public/private split list (the flip published what
it had kept private) and the phase list P1–P9 (history).

## Filed back

Documents that contradict the tree, recorded here so nobody trusts them
over the code:

- The induction plan document says the harness already records iron-law
  hits: nothing in `harness/lib` calls the laws judge and no hit/miss
  history is stored.
- "CI-failure clusters": the harness has no CI. The nearest records are the
  `runs`/`invocations` tables (`failure_class`, `error_code`), check
  records, the two pure readers (`Harness.Tools.TestReport.parse/1`,
  `Harness.Bench.Suite.classify/1`), and the bench TSV's `check_detail`.
- A cited plan document (`ash-synthesis`) was absent from every branch that
  cited it when this record was written (2026-12-09); it has since been
  published upstream. It assigns this repository the consumer role —
  the kernel, Gate 0 and the ladder inherited, the harness's own IRs and
  corpora owned here, releases through the gated-release flow — and it
  defines the pass bars the arms and counterexample work is held to.
  The contradiction is resolved; the bullets below stand.
- The private line's working-origin rule versus this repository being the
  product: resolved to public-first, see *Working origin* above.

## Public defects

Fixed in this reconciliation:

- `harness/mix.lock` pinned `ash_provenance` to a stale SHA contradicting
  `harness/mix.exs`; the lock now carries the pinned ref.
- `.devcontainer/Dockerfile.enterprise` referenced `${NODE_BASE}` and
  `${ELIXIR_BASE}` without defining either `ARG`; the defaults are
  restored.
- The repository title in `README.md` and the devenv project name still
  carried the private line's name; both read `ash-coding-harness` now.
- `README.md` named proof scripts by a name they do not have.
- `harness/README.md` documented `HARNESS_MODEL` where the tree reads
  `HARNESS_AGENT_MODEL`.

Recorded, deliberately not fixed:

- `scripts/bench-lib.sh` allow-lists a script that does not exist here.
- The compose `enterprise` service mounts a source tree outside this
  repository.
- One migration file name carries an internal ticket id; it is not renamed
  because Ecto tracks migrations by file name.

## Sync state (closed 2026-12-14)

This tree carries the private line's product code through the lanes below.
The private line's `main` when porting stopped was `1119bfb`; its last code was
`8955e38`, and the commits after that touch a private handoff document only.
**This was the last sync.** From here changes are made in this repository only
(see "Working origin"); this section records where porting ended.

Carried, one pull request each, each gated (compile with zero non-vendor
warnings, format check, `ash.codegen --check`, the domain-map check, the full
suite) and each with a design note under `docs/design/`:

| Lane | What it adds | Note |
|---|---|---|
| Parked runs | `WakeAfterCommit`, `SchedulerRescue`, `scripts/wake-census.sh` | `parked-runs.md` |
| Step lease | host-set `claim_step` lease, `scripts/lease-census.*` | `step-lease.md` |
| Per-model stall limit | `Harness.Model.Stall`, registry `stall_limit_ms` / `stall_idle_ms`, `scripts/stall-limit.sh` | `step-lease.md` |
| Reasoning cap and thinking-off | `Harness.AI.ReasoningCap`, `HARNESS_REASONING_CAP`, `HARNESS_REASONING`, three `model_calls` columns | `reasoning-cap.md` |
| Paired arms | arm variants and `AB_INTERLEAVE` in `scripts/bench-ab.sh`, `Harness.Bench.Pool.Pairs` | `paired-arms.md` |
| Run invariants | `Harness.RunInvariants`, asserted after every full-run test | `run-invariants.md` |
| Economy variant | `HARNESS_ECONOMY=2` (economy-2); measured verdict keep economy-1 | `economy-pair.md` |
| Vendor contracts and suite lints | `test/contracts/*` with `PinsTest`, `test/lint/*`; one defect fixed (`SchemaValidation` had no failure class) | `test-suite/contracts.md`, `test-suite/lint.md` |
| Real-engine layer | `Harness.EngineCase`, `test/engine/*`, `scripts/engine-tests.sh` | `test-suite/engine.md` |
| Property and stateful tests | `test/properties/*`, `scripts/properties-nightly.sh`; one defect fixed (a reaped run left its unstarted tool calls `ready`) | `test-suite/properties.md` |
| Chaos suite and the Lifeline fix | `test/chaos/*`, `Harness.Faults`, `scripts/chaos.sh`; `Oban.Lifeline` and `Oban.Pruner` in the production plugin list | `test-suite/chaos.md` |
| Thinking-off correction | the local serve's switch is `reasoning_effort: "none"`; the template kwarg alone is ignored | `reasoning-cap.md` |
| Business exemplar | `Harness.Exemplar.*`: a non-coding mission (invoice reconciliation) on the same engine, its migration, snapshots, hermetic tests, `priv/exemplars/`; dev and test support, never in the coder toolset. Its host-wired fire script stays in the overlay; `run.exs` is the portable entry point | `2026-12-12-business-exemplar.md` |
| Loop guards | `Harness.Loop.ToolClasses` (the edit class from the tool declarations: a defect fix), `Harness.Loop.RerunProgress` behind `HARNESS_RERUN_GUARD=progress` (default off), the canary passing the runtime's request options, a prefix-stability test | `loop-guards.md` |
| Bench v3 corpus | tickets h7 to h14, f10 to f13, x1, x2 with their hidden checks and fixtures (25 tickets in all), their tier rows, `FixturesApplyTest` over h1 to h14; proved through the evaluator and mission probe here, references kept out of the repository | `bench-v3-and-instruments.md` |

Where the rest goes, now that there is one origin:

- **The invoice-reconciliation mission**: carried (see the table). The recorded
  result rows came with it and were not re-run here.
- **The bench v3 corpus**: carried and proved here (see the table). Its six reference solutions
  (f10 to f13, x1, x2) are not in the repository, by design; the private line's notes record that
  its own were deleted after use.
- **The finish-gate census** (`scripts/finish-census.*`) and the **run-invariants
  census and instrument controls** (`scripts/run-invariants-census.sh`,
  `instrument-controls.sh`, the nightly wrapper and thresholds): they read the
  private line's own journals and tickets through its host drivers, so they stay
  in the overlay. The in-repo half, `Harness.RunInvariants`, is here
  (`run-invariants.md`).
- **Host-wired scripts** (fleet checks, container and dev-host wrappers, the
  private bench-driver wrappers): the overlay.
- **Architecture history**: handoffs, tickets, reviews: the overlay.

Two things the porting taught, kept because they apply to any change:

- **A path that merges cleanly can still be wrong.** A lookup of the local
  model's registry entry by a private key would have fallen back silently to a
  constant that equalled the registry's value, passing every existing test. The
  port found it by reading, and the test now uses a registry whose local key and
  idle limit differ from the defaults.
- **One sweep over the whole diff, with a positive control.** The domain-term
  sweep alone does not see hosts, addresses, model ids of a private serve,
  internal ticket ids or journal prose, and a scan of the files one expects to
  be affected misses the rest: one private model-id prefix reached `main` that
  way and was removed by a follow-up (its commit is still in history). The leak
  gate (`docs/design/leak-gate.md`) scans added lines, added file names, every
  commit message and the PR text together, and ships its own planted-leak
  self-test, so a zero is never trusted without a positive control.
