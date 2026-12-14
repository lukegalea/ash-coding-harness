# The engine layer: runs driven by the real Oban engine (`Harness.EngineCase`)

The oracle half is `Harness.RunInvariants` (`../run-invariants.md`), here extended
with `:wake_gap`. Companions: [`contracts.md`](contracts.md), [`lint.md`](lint.md).

## What it is

The gate's Oban is `testing: :manual`: no queue, no plugin, no advisory lock, no
stager, and the test is the scheduler. The lost wake-up (`../parked-runs.md`), the
lease stall (`../step-lease.md`) and a lost update between concurrent `execute`
jobs all happened **between** jobs, in what the engine does, and are invisible to a
suite that calls `Stepper.step/3` by hand.

`Harness.EngineCase` (`harness/test/support/engine_case.exs`) lets a run be driven
by the real engine instead:

| | |
|---|---|
| real | Oban queues (`step`, `execute`, `recover`, `reconcile` at their production limits), `testing: :disabled`, the advisory lock behind unique inserts, the stager, the Postgres notifier, the leader peer, the real plugin list (`SchedulerRescue`), the real stepper, executor and invocation transactions |
| scripted | the model: `Harness.TestSupport.ScriptedModel` (replies: tool turns, text, `:length`, held streams, delays, failures), per run |
| **off** | **the cron**: the crontab is emptied, so no `:step`, `:recover` or `:reconcile` sweep can hide a lost wake-up. A test that wants a backstop calls `sweep/1` on purpose (it runs the trigger's scheduler job and returns when that job has finished) |

**Boot swap** (`setup_all`, undone by `on_exit`; about a second each way): stop the
app, raise the Repo pool, start it, replace the app's manual Oban with one built
from the same `config :harness, :oban` and `AshOban.config` (`testing: :disabled`,
empty crontab, queues paused), truncate `oban_jobs` (manual-mode tests leave rows
a live queue would run against deleted rows), resume the queues. On exit the app is
restarted from its original config. Modules are `async: false`.

**Waiting** (`await_run/2`, `await_terminal!/2`): returns when the run is terminal,
when the engine goes quiet with the run not terminal (`parked`: no job of the run or
of its invocations is available, scheduled, retryable or executing, seen on two
consecutive 25 ms polls), or at a 30 s upper bound. It wakes on Oban's own
`[:oban, :job, :stop | :exception]` telemetry and re-checks the database every 25 ms.
A park or a timeout prints the run's journal and every invariant violation and fails
the test; nothing is retried. `wait_until/3` is the same bounded condition wait for
facts the test set up (a lease that must expire on the database's clock).

**Stalls are events, not sleeps.** `{:hold, tag, reply}` in a script blocks the
model's stream until the test releases it (`ScriptedModel.release/1`), after telling
the test who it is. A held call in a failed test is released by the fixture's
cleanup.

**`:wake_gap`** (`RunInvariants.violations(run, wake_gap: true, model_calls: [...])`)
is the strict timestamp form of the parked-run rule. An invocation carries no
timestamp, so the clock is its `:execute` job's. Every closed tool turn must be
followed by a model call that began within 3 s of the turn's last job completing
with **no step job inserted by the `:step` sweep in between** (the census's
definition of a lost wake-up, `scripts/wake-census.sh`), or, while the run still
waits, by a step job inserted after the turn's last call started. It cannot run in
manual mode (a waiting job from before the turn is always there), which is why
`:parked` is the gate's check and this is the engine's.

## Modules (`harness/test/engine/`)

| Module | Test | Tag | Catches |
|---|---|---|---|
| `ParallelTurnsTest` | a four-call turn whose last *refused* wake-up commits after the run's waiting step job ran on the real queue: the run must be woken | **gate (smoke)** | any mechanism that leaves nothing to wake the run |
| | turns of 2 to 6 parallel calls, 25 runs, left to race, no backstop | `:engine` | the lost wake-up as it happens in production |
| | a lost wake-up (jobs deleted) is healed by `sweep(:step)`, and `:wake_gap` still names it | `:engine` | the `:step` sweep, the strict check itself |
| `ConcurrentEditsTest` | 3 and 6 sibling `apply_edit`s of one 0.8 MB file on the real `execute` queue, 3 and 5 rounds: the file ends with every edit, all results `ok`, `rebased_over` lengths exactly `0..K-1` | `:engine` | the lost update |
| `StallAndLeaseTest` | a held model call outlasts a 1 s lease: the claim holds the host's lease (not 300 s), `sweep(:recover)` re-claims, the second claim answers, the first answer is dropped: one journaled step, two claims | **gate (smoke)** | `StepLease`, the `:recover` sweep |
| | the same stall inside a covering lease is not re-claimed; an expired lease with no sweep is left alone | `:engine` | the harness's own "backstops off" |
| `InvocationLeaseTest` | a `test` call that has run for ten minutes (the stand-in `mix` is held by the test; the row's lease moved 600 s into the past) holds a lease of at least 960 s and is left alone by the `:reconcile` sweep: one claim, one start of the tool, one recorded result; control: the same call with its lease expired is declared `outcome_unknown` while the tool still runs | `:engine` | `InvocationLease` on the claim |
| `RunawayLengthTest` | through `GuardedReqLLM` (the production model path, `transport:` = the script): a `:length` reply is re-asked inside one claim, bounded at 3, last one kept; no re-ask without a stall limit | `:engine` | the runaway re-ask |

## How to run

    # the two smoke tests are part of `mix test` (the gate)
    cd harness && mix test --include engine test/engine      # the whole layer
    mix test --only engine                                   # the tagged tests only
    scripts/engine-tests.sh [--repeat N] [mix test args]     # the same, own database, N runs on N printed seeds, stops at the first red

`scripts/engine-tests.sh --repeat 20` is the nightly shape, and what to run before
declaring a change to the wake-up, lease or execute path done. Seeds are printed;
the natural-race test's order is a fixed cycle of turn sizes (2 to 6), so the seed
only orders modules. No test here is ever retried or quarantined.

## Flake controls

- `async: false`, own Oban, own Repo pool, `oban_jobs` truncated both ways, per-run
  scripts keyed by run id (concurrent runs never share replies).
- Every wait is a condition with an upper bound (30 s) and prints the journal on
  expiry; `Process.sleep` is used nowhere as synchronisation. The only time in
  these tests is the lease (1 s, on the database's clock) and the scripted model's
  optional `{:delay, ms, _}`.
- The race tests are deliberately not made deterministic, because the point is the
  engine's own interleavings; the deterministic variant of each lives in the gate
  (the held commit; the held stream).
- The sweep helper returns only after the scheduler job has finished, so the gap
  between "sweep inserted" and "job visible" cannot be read as quiet.

## What remains uncaught

- A crash between the commit and the after-commit insert is a chaos scenario, not
  an engine one.
- The dead scheduler sweep after a BEAM halt is not reachable here: the crontab is
  empty and the peer never dies. `SchedulerRescue` is booted but nothing orphans a
  job.
- The `execute`-queue concurrency test covers `apply_edit`; another file mutator
  (`write`, `edit_symbol`) racing is not scripted.
- `:wake_gap` measures from the execute job's completion; a refused-at-request
  invocation has no execute job, so its turn is unevaluable and skipped.
- The scripted model is instant unless told otherwise; a slow call that lets a
  lease expire mid-stream is covered by the stall test only.

## Evidence in this tree

Re-run when this layer was added (the code under test edited, one `mix test` of the
named file, the edit reverted from a backup):

| Mutation | Command | Result |
|---|---|---|
| `notifiers: [Harness.Execution.WakeAfterCommit]` removed from `Invocation` (the parked-run fix) | `--include engine test/engine/parallel_turns_test.exs` | **red 3 of 3 runs** (2 of 3 tests pass each time), each naming the parked run: "waiting on tools with a step to take and no `:step` job ... only the minutely sweep would wake it" |
| the `StepLease` change removed from `Run` | `test/engine/stall_and_lease_test.exs` (the gate shape) | **red 2 of 2 runs**: "the claim took a 299817 ms lease; the host set 1000 (StepLease not applied)" |

Unmutated, the gate is green with the two smoke tests included (the engine-tagged
tests are excluded from it), and the whole layer is 11 passed (`--include engine
test/engine`). Mutations of the edit path, the `:recover` and `:step` crons and the
runaway re-ask were not re-run in this tree.
