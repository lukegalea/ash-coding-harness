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
| Product code (`harness/lib`, `harness/test`, `harness/config`, `harness/missions`, `harness/priv`, `scripts/bench-*.sh`, `gate-worktree.sh`, `variant-bench.sh`) | Public; the private line holds the unsanitised original | identical apart from rename tokens across the 122 shared files |
| Vendor pins (`vendor/PINS.md`) and `harness/mix.exs` | Both, identical | the four SHAs and the dependency list match |
| `harness/mix.lock` | Public since this record (it was one line behind) | `ash_provenance` synced here |
| Environment and host wiring: deployment topology, endpoints, docker hosts, the 31 host-wired scripts | Private | public carries only localhost, env-driven defaults |
| Architecture history: design contracts, handoffs, research, review, tickets | Private | the public tree is what they describe |
| Public-hygiene leak sweep (`scripts/moat-check.sh`) | Private tooling | it gates a push of this repository |
| Licence and REUSE | Public (MIT, `REUSE.toml`) | public-only file |

## Working origin

For work started in this repository — including the symbolic-induction
programme — the public repository is the working origin. This replaces the
private line's stated rule (the private line as working origin, sanitised
snapshots published out) for that work. How product changes reach the
private line remains the private line's decision; this record writes
nothing there.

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

## Sync state (2026-12-13)

This tree carries the private line's product code through the lanes below.
The private line's `main` at the time was `8955e38`.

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

Small private items not yet carried: the canary script passing the runtime's
request options, and the progress-aware rerun guard behind
`HARNESS_RERUN_GUARD=progress` (default off).

Not carried, on purpose:

- **The invoice-reconciliation mission** (`Harness.Exemplar.*`, its migration and
  snapshots): a second mission domain on the same engine, held until it is
  decided whether this repository is the place for a business-domain exemplar.
- **The finish-gate census** (`scripts/finish-census.*`): analysis of the private
  line's own journals and tickets, with a documented negative result.
- **The run-invariants census and instrument controls**
  (`scripts/run-invariants-census.sh`, `instrument-controls.sh`, the nightly
  wrapper and thresholds): read the private line's live journals and run through
  its host drivers. The in-repo half, `Harness.RunInvariants`, is carried
  (`run-invariants.md`).
- **Host-wired scripts** (fleet checks, container and dev-host wrappers, the
  private bench-driver wrappers): private-canonical by the table above.
- **Architecture history**: handoffs, tickets, reviews.

Two things the next sync should not repeat:

- **A path that merges cleanly can still be wrong.** A lookup of the local
  model's registry entry by a private key would have fallen back silently to a
  constant that equalled the registry's value, passing every existing test. The
  port found it by reading, and the test now uses a registry whose local key and
  idle limit differ from the defaults.
- **Two sweeps, not one.** The domain-term sweep (`scripts/moat-check.sh`)
  checks private domain terms only; it does not see hosts, addresses, model ids
  of a private serve, internal ticket ids or journal prose. Those need their own
  scan over the **whole diff** (added lines, plus the PR body), not over the
  files one expects to be affected: one private model-id prefix reached `main`
  that way and was removed by a follow-up. Run the domain-term sweep against the
  pushed branch's remote ref, and a positive control (a scratch branch with a
  planted private string) before trusting a zero.
