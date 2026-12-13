# Economy: do the two stopping lines cost resolution?

Status: measured once, verdict **keep economy-1**. The switch exists and the
default is unchanged.

## Question

`Harness.Loop.Economy` (economy-1) tells the coder to "Verify once, narrowly:
after your last edit, run the test file (or file:line) that covers your change"
and to "Stop when the task is done: give your answer with what you changed and
how you verified it". Three runs that ended `completed` but unresolved had
obeyed both lines to the letter. A prompt clause is not a mechanism (steering by
clause has been refuted before), but this is the one clause whose reversal was
worth testing once.

## The switch

`config :harness, :economy`, read from `HARNESS_ECONOMY` and ignored under
`MIX_ENV=test`. Unset or `1` is economy-1, byte-identical to before; `2` is
**economy-2**: economy-1 less exactly those two lines, with the label
`economy-2`; any other value raises when the prompt is built. The prompt is built
when the agent versions are seeded, so the variable has to be in an arm's
environment at workspace setup, which `AB_ENV_<variant>` is
(`paired-arms.md`). `economy_test.exs` asserts the application config, sets and
restores it, and never touches the process environment.

## The rule, written before any row of the draw was read

Ten discriminating tickets on one cloud 27B, each under both arms adjacently,
alternating start. With *d* = pairs the test arm resolves and the base does not,
minus the reverse:

- **Adopt candidate** only if *d* >= 2, test-only pairs exceed base-only pairs,
  the paired geometric-mean ratio test/base is at most 1.20 for tokens **and**
  for wall.
- Otherwise **keep economy-1**, whichever clause failed. A candidate is not an
  adoption: flipping the default needs its own confirmation.
- Spend capped at $6.

Stated caveats: ten pairs of one model on one day; two draws of one arm have
flipped 4 of 10 tickets, so a *d* of +2 is inside sampling noise by that
comparator; the cloud 27B is a proxy for the local one; this tests a two-line
clause, not a mechanism.

## Result

- **Resolution:** base 3 of 10, economy-2 3 of 10. One pair each way, two both,
  six neither: difference 0, flip rate 0.20, exact sign test p = 1.0. The rule
  needs *d* >= 2 with the direction favourable; the difference is 0.
- **Cost, over the nine pairs where both arms finished** (one economy-2 run was
  killed by the driver's timeout and left no row): wall 1.23, tokens 1.21, tool
  calls 1.00, economy-2 over base. The analysis module's own figure counts only
  pairs both arms `completed`, which was 3 here, and is too few to read; the sums
  are dominated by one pair (11.1 M tokens against 2.1 M).
- **How runs ended:** the model's own final turn in 4 of 10 base runs and 6 of 10
  economy-2 runs; stopped by a loop guard in 6 of 10 base runs and 3 of 10
  economy-2 runs. No claim is made from counts of 1 to 3.
- **Sanity:** 20 runs, no parked run and no lost wake-up
  (`scripts/wake-census.sh`); spend $2.64.

## Verdict

**Keep economy-1.** Resolution did not move and cost went up by about a fifth.
Nothing here is a reason to remove the two lines, and nothing is a reason to
keep them beyond the default having been there first.
