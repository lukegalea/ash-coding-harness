# Clause A/B: the self-check prompt's three sentences, measured

Status: fire 1 complete (2026-12-12, stamps `ab-a-1797043818` /
`ab-b-1797050019`). The crossover fire was invalidated by run-quality drift
(below) and is superseded by the interleaved design. `check_each` alone was
adopted as the default on 2026-12-12. The interleaved fire (25 tickets, both
variants each) is complete: no measurable difference in outcome or in cost
(below).
Designs propose; a person decides.

## Question

The self-check turn is three sentences
(`Harness.Mission.Catalogue.self_check_prompt/2`) — *check each criterion*,
*keep working or finish*, *judged by checks you cannot run*. Does the full
set earn its place over `check_each` alone? `scripts/clause-ab.sh` runs the
same tickets under two clause subsets and records every judged outcome per
variant, and the induction kernel ranks the variants on that evidence.

## Criterion version note (2027-01-02)

`AC-answer` rose to criterion version 2 when its wording changed to the neutral
"The answer responds completely to the ticket's question." That changes the
criterion's hash and every mission's `criteria_lock`; missions approved before
this change carry the old lock and stored wording and must not be started or
resumed for the answer-check tickets. The observation still keeps the expected
texts for grading and person-readable detail; the agent sees only the neutral
wording and reason. Clause evidence rows carry `criterion_version`; the reader
takes the newest version per case, so version 1 and version 2 rows are never
pooled.

## Design

- Mission mode on (the self-check turn is sent by the done-condition), judge
  off, `coder-bench-wall`, the fourteen mission-arm tickets
  (`f1..f9`, `h1..h5`), one fresh workspace off `main` per arm.
- Evidence: the bench driver is the single writer — each run's final verdict
  is recorded per criterion with its stage, citation, repair count and arm
  stamp. Rows are real criterion ids (`m1-ash-bench/<ticket>/AC-*`), never
  fixtures: the driver refuses to start a fire when its writer is missing,
  and the mission workspace is always fresh.
- The split comes from `Harness.Induction.Split` (salt `clause-ab-1`): 84
  outcomes across the two arms, drawn 4 optimise / 26 calibration / 12 test /
  0 audit. The optimise side is what the kernel ranks on; calibration is the
  held-out measurement; the test side is untouched by the ranking.
- **Known confound:** the arms run sequentially (A then B), so any cost
  difference carries an arm-order effect. The crossover fire (B first) exists
  to separate it; the cost verdict is deferred until both fires are in.

## Result (fire 1)

| variant | optimise | calibration | first-pass met | repair rows |
|---|---|---|---|---|
| all three clauses | 1 | 1 | 42/42 | 0 |
| `check_each` | 1 | 1 | 42/42 | 0 |
| every other subset, and none | 0 | 0 | — | — |

- **Non-inferiority, not superiority.** Both variants are exact on the
  optimise side and on the calibration side; the kernel cannot separate them
  (equal posterior share; `calibrated?` false, so the ranking is advisory).
  Dropping the two sentences costs nothing measurable on these tickets.
- **Ceiling.** All 42 criteria met under both prompts, no repairs. These
  tickets sit below both prompts' ceiling, so this arm cannot support a
  superiority claim; separating the clauses on outcome would need judged
  criteria (the judge is off in mission mode by rule) or harder tickets.
- **Cost (provisional, confounded).** Arm B per ticket: tokens −33%, wall
  −38%, steps −4.6%. Two extra sentences cannot account for a third of the
  tokens; treat this as an arm-order artifact until the crossover fire.

### The crossover fire was invalidated by run-quality drift

The crossover fire (arm order reversed) was stopped after five tickets: every
`check_each` ticket came back `failed / not_met / 3 repairs` at 84-122 steps
and 5-12M tokens, where the *same* arm had met 42/42 under the same code and
tickets two hours earlier. Same checkout, same tickets, same environment;
only the time of day differed.

The endpoint is not down: a canary (three tiny calls through the same
transport) passes in 4-10 s. The collapse is mission-scale, and the same class was
recorded independently at the same moment (model streams stalling; retry after 60 s instead of waiting out the 300 s
step lease). The public line's transport fails a stalled call after its
idle watchdog instead of retrying it, so a stalled step spends its budget.

Consequences, recorded rather than papered over:

* the crossover fire's data (`results6`) is kept and **not cited**; the
  economy claim remains unproven;
* the comparison design needs arm interleaving at ticket granularity (or an
  ABBA sequence repeated within one endpoint-health window) before cost
  numbers mean anything;
* a fire needs a stall census beside its evidence - a stall-retry fix for this is in review
  and is the adoption to watch for;
* the non-inferiority result from fire 1 stands: it is an outcome claim on a
  fire that ran clean, and drift affects both arms equally when it is absent.

## Interleaved arms (the cost design that survives drift)

Sequential arms confound the cost delta with whatever the endpoint does
between them, and the crossover showed how large that effect can be.
`scripts/clause-ab-interleaved.sh` pairs the variants per ticket: each ticket
runs under both variants, adjacently, from a fresh workspace off `main`, with
the starting arm alternating by ticket (first ticket: A then B; second: B then
A; ...). A three-call canary (`priv/bench/canary.exs`) runs before every
ticket and aborts the fire when the endpoint cannot answer a short prompt, so
a pair is only written when both arms saw one healthy endpoint. After every
run, a stall census (`priv/bench/stall_census.exs`) appends the run's
model-call counts to `census.jsonl` beside the evidence: a failure that is a
stall reads differently from a failure that is an answer. The paired readout
is `priv/bench/clause_ab_paired.exs`; the ranking report is unchanged.

## Result (interleaved fire, 2026-12-13)

Model: `deepseek/deepseek-v4.1-flash-1017` through OpenRouter. 25 tickets of
`m1-ash-bench`, each run under variant A (all three clauses) and variant B
(`check_each`) back to back, the starting arm alternating. A canary passed
before every ticket and a stall census followed every run: no call ran past
120 s, and the only failed calls were three 60-second timeouts in one arm
(below). Judge off; the done-condition is deterministic.

**Outcome: tied.** Resolved A 23/25, B 24/25. Every recorded self-check case
(A 66, B 72) was met on the first pass with zero repairs, so the evidence
cannot rank the variants on outcome. (The report's calibration scores,
0.9524 for B against 0.9286 for A, count a run that never reached the judge
as a missed case; they measure the failed runs, not the prompts.)

**Cost: indistinguishable.** B over A, paired per ticket, with bootstrap 95%
intervals over tickets:

| Measure | Point | 95% interval |
|---|---|---|
| tokens, per-ticket median | 1.163 | 0.766 to 1.384 |
| tokens, pooled | 0.895 | 0.755 to 1.085 |
| tokens, geometric mean | 1.003 | 0.851 to 1.172 |
| wall time, per-ticket median | 1.042 | 0.914 to 1.094 |

B used fewer tokens on 11 of 25 tickets (sign test p = 0.69). Steps (median
1.02) and tool calls (median 1.02) are level. The per-ticket variance is far
larger than any arm effect: the ratio ran from 0.35 (`h2`, where A failed) to 1.98 (`l3`). The first
partial readouts moved the median between 0.93 and 1.23 as pairs arrived;
none of them was a finding.

**Three pairs are not clean**, kept in the tallies above and reported here:

- `h2-exit-code`, A failed: the loop guard (`no_progress_reading`) ended the
  run after one final answer.
- `h5-oban-test-race`, A failed: the same guard, after 42 tool calls and no
  final answer. The self-check turn never ran, so the clause text cannot have
  mattered; the two arms were identical until the failure.
- `h6-guard-journal-shape`, B failed: the same guard, in a run that also had
  three 60-second provider timeouts. The endpoint degraded for that arm only.

Excluding all three, the 22 remaining pairs read tokens median 1.174, pooled
0.960. The conclusion does not change.

**What the fire did and did not do.**

- It started on one base and ended on another: private-line snapshots
  landed on `main` while it ran, and each ticket's workspace is cut from
  `main` at its start. Both arms of a pair share a base; cross-ticket
  comparisons mix bases.
- It stopped once at ticket 10 when the provider account ran out of credits
  (the canary refused the fire; nothing was written). It resumed with
  `f7-note-bulk` re-run as a full pair.
- Two instrument defects surfaced and were fixed during it: the census read
  whole `model_calls` rows (pool timeout) and counted a stall in microseconds
  against a millisecond threshold.

**Reading.** The shorter prompt does not change resolve rate and does not
change cost at this sample size. Nothing here argues against the default
adopted on 2026-12-12 and nothing here is evidence for a saving. A cost claim
would need a much larger sample than 25 tickets, because the per-ticket noise
dominates; the observed interval is wide enough to hold a ±15% effect either
way. The `no_progress_reading` guard ended 3 of 50 runs; whether it is too
tight on investigation-heavy tickets is a separate question.

## Adopted: `check_each` alone is the default

Adopted by the owner on 2026-12-12. `Harness.Mission.SelfCheck` defaults to
`[:check_each]`; the full prompt stays expressible by naming all three
clauses, and bench arms pass their subset explicitly, as this A/B already
did. The basis is the outcome tie; the interleaved fire (above) found no
cost difference either way, and nothing about this adoption depends on one.

## What it took to measure honestly

Three defects made every recent fire measure nothing (all fixed, PRs #18,
#19, #20, plus bench-clone hygiene):

1. **Stale mission worktrees** ran agents against old code; the old
   done-condition recorded evidence through the ambient environment, filling
   the files with fixture verdicts (`SYNTHETIC-1`).
2. **Mission mode was silently absent** in the re-created launchers: every
   run took the vendor's no-mission path and completed with no verdict, so
   the two arms were identical.
3. **The driver's evidence writer was unreachable** (an alias that does not
   exist), so every ticket raised after its mission completed and was rescued
   as a crash row; the verdicts were lost. The driver now refuses to start a
   fire when the writer is missing.

## Next

- Done: the interleaved fire (above). No outcome or cost difference.
- A judged arm (judge on, judged outcomes per variant) if a superiority
  claim is wanted; the judge-threshold arm still waits on a labelled corpus.
