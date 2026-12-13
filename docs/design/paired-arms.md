# Paired arms: an A/B that survives the endpoint

Status: built and tested; the analysis is pure. The driver was proven in the
private line's fires; this tree has the pure analysis under test and the driver
syntax-checked only.

## Why pairs

Sequential arms confound the arm effect with whatever the endpoint does between
them. Two draws of the *same* arm flipped 4 of 10 discriminating tickets (a flip
rate of 0.40), with tokens differing by 2.1 times and wall by 2.2 times; a
crossover fire of the clause A/B was voided by endpoint drift (`clause-ab.md`).
An arm comparison needs its two arms to see the same weather, so each ticket runs
under **both** arms, adjacently.

## The driver

`scripts/bench-ab.sh` gains two things, both off unless asked for.

**Arm variants.** An arm token is `<arm>[~<variant>]`: the base arm with extra
environment for that arm only, declared as `AB_ENV_<variant>="KEY=VAL ..."`. The
environment reaches the arm's workspace setup, its canary and its run, so
`HARNESS_REASONING_CAP`, `HARNESS_MODEL_KEY` or the action catalog can differ per
arm. A variant declared empty is the unchanged arm, which is how an arm is
compared with itself (the instrument's noise floor). Refused up front: a variant
that is not `[a-z0-9]+`, one on a non-harness arm, one that sets a name ending in
`KEY`, `TOKEN`, `SECRET` or `PASSWORD` (a variant carries no secret; the cloud key
stays in the container environment; `HARNESS_MODEL_KEY` alone is allowed, since it
names a registry entry), and one without its `AB_ENV_` declaration.

**Interleaving.** `AB_INTERLEAVE=1` with exactly two distinct harness-family arm
tokens runs each ticket under both arms adjacently, the first ticket A then B,
the second B then A, each arm from its own fresh workspace reset per ticket. A
three-call canary (`priv/bench/canary.exs`) runs under the arm's own environment
before every run and aborts the fire when the endpoint cannot answer a short
prompt, so a pair is only written when both arms saw a healthy endpoint; a stall
census is appended after every run. Rows gain two columns: `pair`
(`<rep>.<ticket>`) and `order` (the arm's place in its pair).

## The analysis

`Harness.Bench.Pool.pairs/4` (`priv/bench/pool_draws.exs --pairs`) compares the
arms pair by pair, with no pooling of sums across tickets of different size. A
pair enters when both arms are present and neither is `env_blocked`.

- **Resolution:** the discordant pairs, the exact two-sided sign test, the point
  difference `test - base`, and the **flip rate** (discordant pairs over pairs; for
  two identical arms this is the noise floor an A/B has to beat).
- **Wall, calls, tokens**, over the pairs both arms completed: the paired
  log-ratio per pair, summarised as the geometric-mean ratio with a seeded
  percentile-bootstrap interval, the ratio of sums, the median ratio, and the
  dispersion `sd_log` (`exp(sd_log)` is the factor by which two runs of one pair
  typically disagree). `mde` is the smallest effect the instrument can see at 80%
  power and two-sided 5% over this many pairs (a normal approximation).
- **The position effect:** the geometric mean of `second / first`, whichever arm
  ran first. Alternating the starting arm cancels it from the comparison; it is
  reported so a large one is visible.
- **The arm effect by order:** the arm ratio among pairs where the base ran first
  and where it ran second. They agree when adjacency did its job.

Every table prints its caveat: the pairs are not independent samples (pairs of one
ticket across draws share the ticket and the model), the intervals spread over the
pairs drawn and not over tickets not drawn, and a small p on few discordant pairs,
or a wide interval, is a lead, not a verdict.

## Adoption rules, written before any row is read

`Pairs.adopt_rule/2` reads an analysis with `base` the unchanged arm and `test` the
changed one, and returns `{:adopt | :keep, reasons}`, naming every clause that
failed.

- `:cap` (a reasoning cap or an output-token cap): adopt only if paired resolution
  is not worse (the sign test does not reject equality, `p > 0.05`, and the test
  arm resolves at most one pair fewer) **and** paired wall drops by at least 20%
  with the interval excluding no change (geometric-mean ratio `<= 0.80`, bootstrap
  upper bound below 1).
- `:nothink` (thinking switched off): an adopt candidate only if paired wall drops
  by at least 35% (ratio `<= 0.65`, upper bound below 1) and resolution is not
  worse by more than one pair. The sign test is reported and not decisive.

`priv/bench/cap_readout.exs` reads the census files an interleaved fire appends and
prints, per arm, output and reasoning tokens per call, the share of calls that hit
the cap and the retries after it.

## Relation to the clause A/B driver

`scripts/clause-ab-interleaved.sh` stays what it is: clause variants of the
self-check prompt on the mission arm, with its own TSV. This driver is for any two
bench arms on the bench's own resolution check and TSV.
