---
name: improvement-loop
description: Use when asked to run an improvement loop over a repository with the Ash coding harness — mine the backlog, propose at most a few changes per cycle, state each one's rule before any run, measure the verdict, record the outcome, and settle when quiet. Triggers: "run the improvement loop", "mine the backlog and propose changes", "start a routine", "settle the loop".
---

# The improvement loop

You drive the loop; the harness does the work; the owner approves the routine and each acceptance.
One **cycle** is observe → select → rule → run → measure → record → settle. The loop **proposes**:
it never approves its own routine or a diff (`harness routine approve` and `harness accept` are a
person's acts). `harness submit` defines and approves the mission in one call; there is no separate
mission-approval step.

The verbs are `bin/harness <verb>` against a runtime the owner started with `bin/harness serve`; the
task file, the loop and the review steps are those of the `drive-harness` skill. Read it first.

## Hard rules

1. **The rule comes first.** Before a run is submitted (or a row of evidence exists), write the
   acceptance rule for the item: what outcome counts, on which observable, with which numbers. A
   rule stated after rows is not a rule. Put it in the task file's prose and copy it into the loop's
   cycle record before submitting; work items have no note field. Never edit it afterwards.
2. **A person approves** the routine (`harness routine approve <title>`) and every `accept` (rule 4
   of `drive-harness`). `harness submit` defines and approves the mission itself in one call, and a
   routine cycle's mission follows the routine. The loop may `submit`, poll, `repair` and
   `work update`; it does not `accept` unless the owner said so in this conversation.
3. **Never route around a refusal.** A refused submit, a refused tool, a parked run are the harness
   working. Report; do not resubmit the same thing in a loop (a run that fails twice on one task is
   a stop and report).
4. **One item, one outcome, one rule.** Split unrelated changes. A rule that cannot be written as
   an observable (a test command, a criterion, a measured number) is not ready: leave the item
   open and say why.
5. **Quiet is a result.** When the stop rule is met, record the settled state and stop; do not
   invent new work to keep the loop busy.

## The cycle

1. **Observe.** `harness backlog --state open` (the backlog across every ticket system);
   `harness work show <item>` for one item's views and refs; `harness routine cycles <title>` for
   the loop's own record when a routine exists. Recheck the standing instruments before adding
   anything: a cycle starts from what the last one recorded.
2. **Select.** At most N items per cycle (default 3; a routine's `--max-per-day` and cadence bound
   the same). Prefer items whose acceptance rule can be written as a failing check now. Claim each:
   `harness work claim <item>`.
3. **Write the rule.** Write the observable, the bar, and the control (what does not count) in the
   task file's prose and copy it into the loop's cycle record; work items have no note field. Then
   write the task file (the `drive-harness` task shape: `title`, `test`, `scope`, and the goal as
   prose). The test command must fail on the starting tree — the harness refuses one that already
   passes.
4. **Run.** One task: `harness submit task.md --repo <path>`, keep the `run_id`, poll `status`
   with growing backoff, read `events --since` between polls. A standing loop is a routine:
   `harness routine add <title> --template <t> --params '<json>' --cadence-seconds <n>
   --max-per-day <n> --max-failures <n>`; the owner activates it with `harness routine approve
   <title>`. A routine only cycles while `active`; a `held` one waits for a person. `harness
   routine hold <title> --reason ..` parks it, `routine stop` stops it.
5. **Measure.** When the run is terminal, read `verdict` (each criterion's verdict and reasons),
   `diff` (files, `outside_scope`, the patch) and the cost (`tool_calls`, `tokens`). Decide:
   accept (only when the owner has allowed it), `repair --note` for a run waiting in `review`
   that is close, `reject --reason` for one that is not. A run that completed is not rejected: give
   the person the reason and `release` it.
6. **Record.** `harness work update <item> --state <state>` (`done` after an accepted fix, back to
   `open` when rejected; work items have no note field, so put the reason in the loop's cycle
   record), and add the cycle's row to the loop's record: item, rule, run id, verdict per
   criterion, files, cost, decision.
7. **Settle.** Stop when K consecutive cycles are quiet (no new defect, no landed change). Record
   the settled state. Reopeners: a new defect, or the upstream moving. A Routine whose cycle
   parked on a stop is marked `held` by the harness: report it, do not re-arm it yourself —
   `harness routine approve` is the owner's.

## What you report per cycle

- the items selected and why each was ready;
- each item's rule as written before its run;
- the run id, how it ended, and the verdict per criterion with the reasons of any not met;
- the files changed and anything unusual in the diff;
- the cost, the decision (accepted / rejected / repaired / left for review), and the loop's state
  (cycle count, quiet streak, settled or open).

Report a run as successful only when the rule you wrote is met, the footprint is inside the scope,
and you read the diff. Do not describe a run as successful because it finished.
