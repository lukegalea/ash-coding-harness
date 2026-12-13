# The step lease: long reasoning turns are no longer claimed again at 300 s

Status: fixed on the host side, gated. Nothing in `vendor/` changes.

## What was observed

In one bench draw on the local 27B, 9 steps were asked again exactly 300 s
after the first request: 14 extra claims, 13 finished extra calls, and 4,254 s
of duplicated decode (11.2% of the draw's 37,826 s of model time, over 777
calls and 22 runs). The first call of a claimed-again step is usually the long
one, so the 14 superseded calls that did finish carried 7,204 s and 240,541
output tokens (19% of model time, about 22% of the output tokens) that reached
nothing.

## What the vendor does

Read at the pinned commit and at the upstream head; identical on every point:

- `claim_step` takes one argument, `lease_for` (default 300,000 ms), and
  `AshAgent.Run.Changes.ClaimStep` sets `lease_expires_at = now + lease_for`.
  `Stepper.claim/3` accepts a `lease_for` option, but its only caller,
  `Stepper.step/3`, passes none. There is no runtime callback, no DSL option and
  no per-agent-version field for it.
- The `:recover` trigger (every minute) takes every `running` run whose lease
  has expired, moves it back to `queued` and enqueues a step. The next claim
  takes the next epoch under `optimistic_lock(:lease_epoch)`. Nothing cancels the
  first call: its job and its stream keep running. The result is **a second live
  model call for the same step**.
- Which answer wins: the **last** claim's. `record_step` is filtered on
  `lease_epoch == ^epoch`, so the older worker's write is refused even when its
  call finished long before the later one. A step is journaled exactly once (no
  duplicated step in the census), but the superseded call's tokens never reach
  the budget, and the `model_calls` journal holds both rows, so summing it
  over-counts a run's recorded work.

## The fix

`lease_for` is an ordinary action argument, so the host sets it without touching
the vendor: a resource-level `changes` entry on `Harness.Execution.Run`, scoped
to `action_is(:claim_step)`, replaces it before the action reads it
(`Harness.Execution.StepLease`).

- The cloud models keep the vendor's 300 s: no call in the journal ran past
  163 s.
- The local 27B gets 30 minutes: 32,768 output tokens at the 27 tok/s the
  slowest turn decoded at is 20 minutes. The price is that a worker that dies
  mid-call (a BEAM restart) leaves its run unrecovered for the whole lease
  instead of 5 minutes.
- `HARNESS_STEP_LEASE_MS` overrides it; the test environment keeps the
  vendor's value.

The stall limit (`Harness.AI.GuardedReqLLM`) now runs inside the lease too:
**no attempt may outlive the step's lease**, retries included, because a call
that outlives it would be a second live call for the step. For the local
model the limit also changes meaning: it is 8 minutes of **inactivity** (no
content, thinking or tool-call chunk), up to two attempts, because a model that
thinks for minutes at a time must never be cut while it is still producing. The
longest silence a healthy call has is its prefill (about 45 s for 17k uncached
tokens). Cloud models keep a 60 s limit on the whole attempt, up to three.

## The stall limit is per model

A single 60 s limit is right for one model and wrong for another, so the
registry entry names it (`config/models.exs`) and `Harness.Model.Stall` turns
the selection, the registry and the environment into one policy:

- Cloud entries may carry `stall_limit_ms`, the whole-attempt limit, derived
  from the model's own journal by `scripts/stall-limit.sh`:
  `max(60 s, ceil10s(p99.9 of its completed call durations))`, so no more than
  about 0.1% of its healthy calls outrun it. A model with fewer than 1,000
  completed calls has no stable p99.9 and keeps 60 s (no field). If the journal
  shows the model's calls being cut at its current limit (more than 0.1% of
  first attempts) the p99.9 is censored and understated, so the longest call
  seen to complete is used instead. A larger limit costs `limit - 60 s` more,
  once per genuinely dead stream.
- The local entry may carry `stall_idle_ms`, the inactivity limit, found by the
  entry being local rather than by its key.
- The cloud step lease follows from the limit: room for every attempt,
  `(attempts + 1) * limit + 30 s`, never under 300 s.
- `HARNESS_STREAM_STALL_MS` and `HARNESS_STEP_LEASE_MS` override both.

Values derived on 2026-12-13: `deepseek-v41-flash` 13,074 completed calls, p99.9
83.8 s, limit 90 s; `qwen38-27b` 2,089 calls with 42 cut at 60 s (censored),
longest 137.5 s, limit 140 s; the four entries with no journal rows keep 60 s.

## An instrument defect found on the way

`Telemetry.Writer.apply_usage` picks the row to finalize by caller and attempt
with `finish_reason` still null, newest first. When two rows of one caller
overlap, the first stop event lands on the later-started row, so duration,
usage and first-token time sit on the wrong row (`completed_at` is right: it is
the call's own stop time). With the lease fix there are no overlapping rows of
one caller (a stall retry has its own attempt number), so the writer needs no
change; `scripts/lease-census.py` re-pairs rows by nearest duration for older
journals.

## Census

`scripts/lease-census.sh dump | scripts/lease-census.py` lists every step that
was requested more than once because of the lease: a group is one run and step
whose caller has two rows with the same attempt number (a re-claim restarts at
attempt 1; a stall retry numbers its rows 2 and 3 within one claim and is not
counted). `lease-census.sh retries` prints one line per run: rows, callers,
retries, stalled, truncated and calls over 300 s; `rows - retries` equals the
callers when no step was claimed twice, which is the readout for "the fix
worked". Read-only.

## Not done

An upstream option that reads `lease_for` from the runtime would make this a
first-class setting; it is recorded here, not built.
