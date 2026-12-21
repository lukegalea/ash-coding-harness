# Bench v3 method, the weak-model calibration and the call-level instruments

The bench's per-ticket instrument is noisy: on a 25-ticket set a weak model
flips 4 of 10 cells between two draws of the *same* arm, and a draw's tokens
and wall move about 2x. A verdict from one draw on eleven tickets is one
ticket per effect. This note records the method built to see further and what
each piece measured. Draws are numbered locally to these documents; the
run-key windows a replay reads live in a corpus table you keep beside your
journals (`Harness.Bench.CallLevel.Corpora`, `priv/bench/corpora.example.json`).

## Building a replay ticket

A replay ticket turns a bug this repository really fixed into a task:

- the **fixture** is the fix's *reverse* applied to the current tree (a patch
  under `fixtures/`; the regression tests the fix added are deleted from it, so
  the baseline suite stays green);
- the **prompt** is the symptom, naming entry points, never the cause;
- the **check** is hidden and behavioural: it exercises the behaviour, not the
  diff, so a correct fix written differently passes;
- every real fix must live under a path the agent may edit.

Feature tickets and renames follow the same shape: a hidden behavioural check,
and for renames an alias-aware scan that fails shims, over-reach (renaming a
same-named function elsewhere) and missed docs.

## The proof discipline (no model call)

A ticket is admitted only after it has been run through the real evaluator
and the mission probe: the baseline fails, a reference solution passes, and two
to four hand-written near-misses (a shim left behind, an over-broad change, a
bulk operation that reads through a hiding primary read, ...) each fail for
the intended reason. The mission's verdict and the evaluator's must agree on
every row. The hide check asserts that none of the bench is reachable from the
agent's worktree (check scripts, fixtures, history). A guard test applies every
ticket's fixture to the committed tree on every gate and asserts that every
declared check file exists (`Harness.Bench.FixturesApplyTest`): a formatter
sweep once broke fixtures silently and two tickets ran `env_blocked` in every
arm of every draw until it was added.

## The v3 corpus in this repository, and what was proved here

Fourteen tickets were added to the eleven older ones, for 25: eight replays of
this repository's own fixes (`h7` to `h14`), four harder Ash feature tickets on
`Harness.Note` (`f10` sharing with policies, `f11` revisions, `f12` expiry where a
bulk destroy reads through the hiding primary read, `f13` per-run quotas) and two
renames (`x1` `Induction.Record.digest/1` to `fingerprint/1`, `x2`
`Action.Catalog.fetch/1` to `declaration_for/1`).

**Proved here, with no model call.** Each of the 14 was run through the real
evaluator and the mission probe (`scripts/bench-checks-proof.sh`): the baseline
is not resolved and fails the ticket's own check, the reference is resolved with
the suite green, and the evaluator's and the mission's verdicts agree on every
row. The references for `h7` to `h14` are the fixture reversed. The references
for `f10` to `f13`, `x1` and `x2` were written for this proof and are **kept out
of the repository**: a reference must never sit where an agent can read it. The
22 near-misses of those six tickets were run through the check script alone and
each fails for the intended reason (`f10` `nomig`, `broad`, `anyshare`,
`grantcreate`; `f11` `nomig`, `oldnew`, `samestore`, `norestorestore`; `f12`
`nomig`, `nodupgrade`, `nofilter`, `nilexpired`; `f13` `nomig`, `offbyone`,
`noupsert`, `negative`; `x1` `wrapper`, `overreach`, `docsmissed`; `x2` `shim`,
`docsmissed`, `testsleft`); six of them (the four `nomig` ones, `noupsert` and
`norestorestore`) fail by crash rather than by a `CHECK ... fail` line. The
fixtures of `h7` to `h14` apply to this tree, the hide check passes with them,
and `FixturesApplyTest` guards `h1` to `h14`.

**Not re-run here.** The near-misses of `h7` to `h14` (the private line ran
them; the patches were not kept). The weak-model tier column: one draw,
recorded on the private line.

**Re-run here since.** The weak-model column now has two draws (above).
DeepSeek on all 14 (rep 16, 2026-12-15, the `harness`
arm): 12/14 resolved. The misses are `f12` (still hard, 0/2) and `h13`, which
flips its tier to `discriminating`: its fix passed the run's own check with a
clean contamination scan, and the evaluator's suite step failed in
`test/lint/suite_hygiene_test.exs` — a miss class the run's done-condition does
not cover, which is the evaluator earning its keep. Four runs edited a test
file their fixture had added (`h8`, `h9`, `h10`, `h12`); the advisory flag
recorded it, and their resolutions stand because the evaluator re-runs the
suite as the run left it and the check scripts are hidden from the agent. The
flag is a column since: `tests_edited` (TSV column 19, every arm, the changed
fixture-added test files or `-`), so a draw can be read for it without parsing
`detail`. The rule is unchanged: binding for a `check: suite` ticket, whose
failing test is the fixture's own, advisory where a hidden check script is the
authority.

**Defects the proof found** (each fixed or recorded):

- A flaky test in the business exemplar: it rejected whichever line the database
  returned first, and when that line was already rejected under the same clause
  nothing changed. It failed on 2 of 6 seeds in the evaluator's worktree and
  passed in the main checkout. Fixed in its own change.
- The proof script did not migrate the test database after applying a variant,
  so a correct reference that adds a migration failed its own new tests in the
  evaluator's suite step ("invalid" tests, exit 2). The agent does that step in a
  real run (it has to, to run its tests); the script now does too.
- The `h7` to `h14` fixtures did not apply as shipped: the private copy's
  context lines named private ids and dates that this tree's comments do not
  carry. The fixtures here are adapted to this tree's wording.
- `f12`'s check requires `expired?` to be usable in a query filter, which its
  prompt does not say. Left as is: the calibration rows were taken on that prompt.
- `f11`'s check uses bare pattern matches before it reports, so a solution that
  crashes early gets no `CHECK` line (the evaluator still reads the exit status
  as a failure).
- The `f12` near-miss `nodupgrade` deletes the *live* notes, not nothing, as the
  private line's table says; it still fails the purge assertion.

## Repeat-draw pooling

`Harness.Bench.Pool` (`priv/bench/pool_draws.exs`) pools N draws of one arm
pair over the same tickets into one paired table: resolution as base-only /
test-only / both / neither cells with the exact two-sided sign test; wall,
calls and tokens as the ratio of pooled sums with a seeded paired percentile
bootstrap; and `--repeat` for one arm against its own earlier draw (the flip
rate of `resolved`, the spread of the totals). Run on one 11-ticket draw it
reproduced that draw's own numbers (9/11 vs 10/11, wall 0.913, calls 0.840,
tokens 0.731) with p = 1.0 and intervals that all contain 1: the per-draw
verdict was a lead, not a result. Three paired draws over 25 tickets are 75
cells per pair; the sign test then needs about 9 discordant cells at 8–1
(p = 0.039).

## A weak model for the bench

A strong model saturates a bench of this size (it solved 13 of 14 newly built
tickets and 9–10 of the original eleven). The same family and size as the
local model runs on OpenRouter with its serving providers pinned
(`config/models.exs`; list price $0.04–0.06 in / $1.25–1.35 out per million
tokens). A calibration draw of the cloud 27B resolved 15 of 25 tickets (60%)
for $2.63. Per-ticket tiers (`missions/m1-ash-bench/tiers.tsv`, read by
`Harness.Bench.Tiers`) classify a ticket `easy` (a weak and a strong model both
solve it every time: the regression set), `discriminating` (they disagree or
one flips between draws) or `hard` (neither solves it). Tiers read two weak
draws and one to three strong draws; a label can be a lucky or unlucky draw.

**Second weak draw (rep 17, 2026-12-18, the `harness` arm, cloud 27B).** The
25 tickets that carry a tier plus `c1`: 17 resolved. Against draw 15, eight
tickets changed outcome, which is the flip rate the single draw had hidden
(8 of 25 tiered tickets, 0.32; the earlier same-arm repeat measured 0.40):
`f6` and `h4` went from solved to unsolved (`h4` passed its ticket check and
failed the suite in `test/lint/suite_hygiene_test.exs`, the same miss class as
`h13`), `h5` too; `f7`, `f9`, `f13`, `h3` and `h12` went from failed to
solved. Two tickets move tier on that evidence: `f6` and `h4` from `easy` to
`discriminating`, so the regression set is now ten tickets (`h1`, `h2`, `h6`,
`h8` to `h11`, `h14`, `x1`, `x2`), the discriminating set thirteen and the
hard set two (`f5`, `f12`). Every ticket the 27B failed in draw 15 and DeepSeek
solves stays `discriminating` whether or not the 27B solved it this time:
the second draw does not remove the disagreement, it shows that for `f7`,
`f9`, `f13`, `h3` and `h12` it is a coin the 27B sometimes wins.

Casualties of the wall cap, not model readings: `f10` ran 45 minutes and its
last call failed with the provider's 400 (the prompt reached 262,145 tokens,
one over the model's 262,144-token window, after 175 model calls); `f11`,
`f5` and `h7` ran to the cap as well. The `f10` row reads `crashed` with zero
steps because the driver killed the run before it counted; the model-call
journal shows the 175 calls. `h12` resolved with a `PROBED` contamination
flag (one read of `mission/workspace_ops.ex`, advisory); it counts as solved.
`c1`, the two-defect ticket written for the fan-out measurement, is not tiered:
the 27B did not solve it in this one draw (check failed, 63 calls); DeepSeek
solved it once through this driver (rep 24, below).

**Third strong draw (rep 24, 2026-12-21, `main` 669ae22, the `harness` arm,
DeepSeek).** 26 tickets including `c1`: 21 resolved.
Five did not resolve: `f7` (the check failed on an
`Ash.run_action` error), `f13` (the check failed on the quota's public
calculations; contamination `PROBED`, advisory), `h5` (the check failed on
the Oban test config, plus three lint and engine suite failures), `h4`
(its check passed, the suite failed in `test/lint/suite_hygiene_test.exs`
again) and `h7` (the check returned nil for the sequence it asserts). `f5` and
`f12`, which DeepSeek had failed twice, resolved. The hard set is now empty:
both tickets move to `discriminating` (DeepSeek 1 of 3, the 27B 0 of 2),
leaving ten easy and fifteen discriminating. `h11`'s row reads `failed` with
`resolved` true (check and suite passed); it counts as solved and stays `easy`.
Tiers still rest on few draws: three strong, two weak. The program census
(`priv/bench/census_programs.exs`) on the larger corpus still finds no
candidate (best edit-bearing gram `edit -> shell -> read`, support 30).

**Fourth strong draw, seven tickets (rep 25, 2026-12-21, `main` e7cb2ac).** The
five that did not resolve in rep 24 plus `f5` and `f12`: five resolved. `f7`,
`h4`, `h7`, `f12` and `f13` resolved; `f5` failed again (the fourth pin of a run
must be an invalid error naming the limit) and `h5` failed its suite on
`test/engine/stall_and_lease_test.exs` with its own check passing (that test is
a known timing flake in CI, so the miss may not be the model's). Tickets that
flip between identical strong draws: `f7`, `h4`, `h7`, `f13`, `f12`, `h5`; so
the strong model's own flip rate on this corpus is not small, and a tier is a
reading of few draws. No tier moves. This draw ran on a `main` that had taken
the execution-fragment merges (#128-#133) and a newer `ash_agent` pin, so
a difference from rep 24 is not attributable to the model alone.

The rule for calling the weak-model instrument useful, written before the
result: on the discriminating set, `harness` against `harness-shell` must
either differ on at least one ticket in each direction, or exceed the per-draw
noise from repeats. Result on 10 discriminating tickets (catalog on vs off):
resolved 4/10 vs 1/10; paired cells base-only 0, test-only 3, both 1, neither 6
(sign test p = 0.25, its floor at three discordant cells); ratios `test/base`
on the cells both completed: wall 2.09 [0.55, 9.08], calls 0.97 [0.64, 2.35],
tokens 1.53 [0.42, 9.01]. The same arm drawn twice flipped 4 of 10 tickets
(flip rate 0.40), tokens 2.1x, wall 2.2x. Verdict: **not useful at this n**:
one draw of ten tickets on a 27B whose own flip rate is 40% cannot tell a
catalog effect from a rerun. It shows a direction (every discordant cell
favours the catalog), a lead and not a result; about 5–6 paired draws of the
discriminating set (about $16–19) would be needed. The cloud 27B is a proxy of
the local one only in ordering: on the original eleven the local model resolves
5 and the cloud 27B 8, 7 of 11 cells agree, and the local arm loses time to a
45-minute cap on three tickets.

## Call-level instruments

Because per-ticket resolution is that noisy, `Harness.Bench.CallLevel` (with
`Interval`, `Journal`, `Corpora`, `Refusals`, `Report`; `scripts/call-level.sh`,
`priv/bench/call_level.exs`) reads the same journals at the unit of a tool call
(n in the hundreds). Pure Elixir over journal dumps; no model call.
Instruments: (a) refusal and error rate per call, per interface family (edit:
`apply_edit` and the four-tool zoo; exec: `run` and `shell`); (b) wasted calls
(errors retried on the same intent in a later step); (c) calls and result
tokens per successful mutation; (d) the left-shift ratio; (e) the stall share
and wall split; (f) result tokens per resolved ticket. Every proportion
carries a Wilson interval and a **cluster bootstrap over runs** (a run is one
ticket in one context, so its calls are not independent). An independent
Python reimplementation agrees on all 160 compared fields across 10 arms. The
false-alarm rate is measured by comparing arms that ran the *same* interface
pairwise (`--noise`): `apply_edit` edit metrics 0 of 28 pairs flagged; the raw
shell's refusal rate 8 of 36 (22%), which is why a shell-family difference
needs its interval, not its point estimate.

What the interval-bearing re-read says of the earlier per-ticket verdicts:

* `apply_edit` vs the zoo (two draws pooled, 22 runs each): left-shift +13.1
  pts (by construction), tool calls per run 46.6 -> 41.0 (-12%), but the edit
  error rate is 8.2% -> 15.4% per call (+7.2 pts, C[-0.9, +16.1]) and 16 of the
  20 `apply_edit` errors were retried: the interface is a few points worse per
  call; the win is in fewer calls overall.
* The catalog vs the raw shell: the refusal rate falls only for weak models —
  local 27B 40.4% -> 14.1% (-26.3 pts, C[-39.6, -11.3]), cloud 27B 33.7% ->
  16.1% — and rises slightly for the strong model (21.1% -> 25.3%, n.s.);
  calls per executed command fall 1.73 -> 1.16 (local) and 1.51 -> 1.19
  (cloud 27B); exec-family calls per run fall 7.4 -> 4.0 on the strong model
  pooled; left-shift rises 11.2% -> 20.2%, 6.7% -> 19.3% and 10.8% -> 31.8%.
* The steering note: pooled over its two draws every call-level difference
  contains zero; the first draw's run-level win appears at the call level and
  vanishes in the second, as the per-ticket verdict said.

The refusal census over every journaled `run` call (610 calls, 8 draws; 89
refused, 14.6%) found 29 refusals that are a near-miss name of a real argument
(`fs.grep` `path` for `paths`, `fs.ls` `paths` for `path`, `git.log` `limit`
for `count`). Verbs now declare explicit aliases (`Catalog.normalize/2` runs
before validation, so a renamed value meets every type, range, path rule and
policy gate as if sent canonically): replayed through the layer, 24 of the 88
`run_contract` refusals (27%) succeed first try.

How slices are judged from here: a mechanism *after* the model's decision
(tolerance, routing, validation, error text, a verb that only legalises a
refused shape) is decided by the call-level instruments with a pre-registered
rule and one per-ticket regression draw; a change to *what the model is told
or shown* (instructions, clauses, notes, toolsets, the model) is decided by
per-ticket resolution on the discriminating set over repeated draws.

The infrastructure defects these draws exposed (stalled model streams, the
tamper check, `setup_all` failures) are in `infrastructure-fixes.md`.
