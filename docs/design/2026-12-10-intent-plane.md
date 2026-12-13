# The intent plane — designs and sequence

The model emits intents; the harness resolves them at the highest
deterministic point possible; what no rule resolves falls to LLM discretion
and is journaled as the corpus ash_induction induces from. Evidence base:
two steering draws (draw 1/draw 2 and their confirmation draw 3) — steering in any
form does not move tool choice; only deterministic routing does (results
below).

## Sequence
S1 Intent record — first-class journal unit written by every resolver and
   every discretion fallback; left-shift-ratio query. V0: plain struct +
   spans/telemetry + journal replay; no new induction Space yet.
S2 Observation intents — referent extractors over declared inputs (ticket
   text, goal, worktree index) compile to exactly one kit query each;
   answers proposed as capped provenance-stamped pre-model notes, never
   enforced. Journal-replay hit-rate measured before code.
S3 Induced coder prompts — the judge_prompts Space reused with a
   coder-clause vocabulary; a clause reaches main only after bench
   evidence over N tickets (self_check_clauses is the seed).
S4 Success-pattern laws — templates mined from completed missions
   (goal → check → edit pattern → envelope), scored by resolve-speed deltas.

Stance: proposals, never enforcement; stale-digest guards are the only
hard gates; each slice is single-lane implementable and bench-measurable.
Per-slice contracts live in the slice docs (`2026-12-11-intent-record.md`,
`2026-12-11-command-catalog.md`). Gating: the first apply_edit draw (draw 4,
below) landed before S1.

---

## Evidence bar — S2 verdict (2026-12-11)

S2's decision rule, measured before the seam shipped: the
journal-replay hit rate over the draw 4/draw 5 corpora (read-only, no fire;
an observation-intent replay) lands in the 10–30% band on the rule's
denominator (early observation calls, read/grep/glob, first 8 steps:
draw 4 0.1667, draw 5 0.1818; reads-only 0.45/0.50). Verdict: the proposal
path ships BEHIND `HARNESS_OBSERVATION_INTENT=1` — extractors, records
(`observation.compile`, compiler_version) and the replay tooling ship
regardless. 10/10 hand-verified predictions against the raw journal.
obs_v1 (paths only) scored 0.0000; the module-reference vocabulary
(obs_v2) is what earned the 10–30% band. A grep/glob-shaped vocabulary
is the next candidate referent kind, and the evidence for it is the
same replay, re-run.

---

## Evidence bar — S3 verdict (2026-12-11)

S3's decision rule, stated before the rows: the induced-clause block
ships default-ON only if resolution is equal-or-better at no material
cost increase AND at least one clause-set ticket flips baseline-fail →
resolve; otherwise it ships behind `HARNESS_CODER_CLAUSES=1` (default
OFF, mechanism kept) or not at all. The draw: draw 7, 11 tickets × 2 arms
(harness = today's default without the block; harness-clauses =
coder-bench-clauses, the replay's top three clauses as the
`<!-- induced:1 -->` block). Data: resolution 9/11 vs 8/11 (the one flip
f5-note-pin; zero regressions; h2/h6 env_blocked in both arms — 9
comparable cells), but **+29% wall / +28% calls / +56% tokens** — the
cost clause fails. Verdict: **the block ships behind
`HARNESS_CODER_CLAUSES=1`, default OFF; the mechanism is kept but the
default is not earned.** The kernel's proposal path earned its keep —
the corpora replay (21 failed bench runs, no model call) produced five
signature-grounded clauses with provenance, and the machinery (fenced
block, byte-identical expiry round trip, `coder_prompt.clause` intent
rows, `expire/2` over recorded draws) is in place for the next proposal.
Small-sample caveat: one draw, 9 comparable cells; a larger draw at
material-neutral cost is what a default-ON flip would take. Draw 1
(draw 6) was voided by an environment-reading test (the bench legitimately
carries the cloud key in its env; asserting its absence poisoned every
workspace suite) — the hermeticity guarantee lives in runtime.exs, never
in environment peeking.
---

## Evidence bar — S4 verdict + the sequence close-out (2026-12-11)

S4's decision rule, stated before the rows (committed before the draw
existed): the seed-row path ships default-ON only if the patterns arm's
resolution is equal-or-better AND a material speed/cost improvement shows
(median wall of resolved tickets ≥10% lower, or materially fewer
calls/tokens); ELSE, at equal-or-better resolution with no materially
worse axis, it ships behind `HARNESS_SUCCESS_PATTERNS=1` (default OFF);
ELSE the mechanism is kept but nothing flips.

S4's draw (draw 8, 11 tickets × 2 arms — the seed-row path rides only
`harness-patterns`; leakcheck 0): the seeded arm resolved **7/11 vs the
baseline's 9/11** (2 regressions — f5-note-pin, f7-note-bulk, both
known-flaky check failures on a surface that writes nothing model-facing —
0 wins), with no material speed difference (both-resolved median wall
88 s vs 90 s, inside the ±10% band). Verdict per the rule stated before
the rows: **not earned — the seed-row path ships behind
`HARNESS_SUCCESS_PATTERNS=1`, default OFF; the mechanism is kept.** The
prior is real (9 `success_pattern.seed` rows in the surface, one per
seeded run) and the expiry checks stand (acceptance draw, nothing
expires). A template set is recorded for the next proposal; earning a
default means a draw where the prior demonstrably helps — which for a
row that cannot steer a run was never the claim; the claim is a cheap,
honest review surface, and it is one.

### The S0–S4 sequence (close-out)

| Slice | Mechanism | Verdict mechanism | Outcome |
|---|---|---|---|
| S1 Intent.Record | one journal unit per deterministic decision / explicit discretion fallback; the `(decision_point, run_id, seq)` surface; journal replay projects past corpora | standing left-shift ratio (deterministic vs discretion), no fire needed | the plane's one surface, every later slice writes rows into it |
| S2 Observation intents | referent extractors over DECLARED inputs compile to kit queries; answers proposed as capped pre-model notes | journal-replay hit rate over draw 4/draw 5, rule stated before replay (10–30% band) | replay hit the band (0.17/0.18; reads-only 0.45/0.50); ships behind `HARNESS_OBSERVATION_INTENT=1`; extractors + `observation.compile` rows ship regardless |
| S3 Induced coder prompts | failure-history clauses as a fenced block in the coder instructions; accepted only by an A/B draw | pre-stated rule over an 11-ticket × 2-arm draw (draw 7); draw 6 voided by an environment-reading test — the hermeticity lesson | 9/11 vs 8/11 at +29% wall / +56% tokens: cost clause fails; ships behind `HARNESS_CODER_CLAUSES=1` default OFF; mechanism kept |
| S4 Success-pattern laws | templates mined from completed resolved runs (goal shape, check profile, mechanism distribution, envelope quartiles, provenance); the prior rides ONE Intent-surface row — never prompt text, never a meter | pre-stated rule over draw 8 (11 × 2 arms); expiry = pure checks over recorded draws for both S3's clauses and S4's templates | worse resolution at neutral speed (7/11 vs 9/11, 2 regressions > 0 wins; medians 88s vs 90s): NOT earned — ships behind `HARNESS_SUCCESS_PATTERNS=1` default OFF; the row surface is real (9 seed rows in draw 8) and both expiry checks stand |

**Sequence verdict:** the intent plane holds its
doctrine end to end — the kernel proposes from the harness's own
journal, declarations decide (a pre-stated rule over a recorded draw, or a
replay when no fire is needed), and nothing model-facing shipped without
bench evidence. Two of four slices earned their proposal path (S2's
replay band, S1's standing ratio); two earned the mechanism but not the
default (S3 — the cost clause failed; S4 — worse resolution on a
non-model-facing prior), each shipping behind an
explicitly-named flag with the expiry check in place for the next
proposal. The evidence bar's lessons are in the tree: purity makes
replay measurement exact (S2, S4 mine with no fire); assertions about the
bench environment read this app's config, never the process environment
(S3's draw 6); prompt text must earn its place in a draw, and a prior that
cannot steer costs one row (S4).

### The command catalog rides the plane (2026-12-11)

The command catalog landed (verdicts for it are in the results below) and lands on this plane in full: the census's verb
set is declared (args, effect class, exit semantics, idempotency, policy
lane), the model declares `{verb, params}`, the pure composer builds the
invocation, ShellGuard still fences it, execution keeps the kit shell's
discipline, and the decision writes ONE Intent-surface row —
`action.catalog`, a tool-call point like `apply_edit.route` (mechanism =
the verb, subject = the composed command; a refused declaration records
`:error`, the teaching metric's input). Policy became types on the same
terms: force-push is unrepresentable in `git.push`'s
shape (no force field, refspec grammar admits a branch name only) and the
reserved lane routes to the person gate; destructive git ops are
effect-class verbs the mission's write scope gates. Raw `shell` stays the
journaled discretion fallback — the census's gap metric — and the
replay census (186/314 = 59.2% of draw 4/draw 5/draw 7 shell calls
declarable, 11 of 91 malformed heads legalized) is the method
once more: the kernel's next proposal (migrate verbs, a scoped find/rm,
an env-carrying mix form) is already sitting in the recorded failure
history, admission only by measurement. Sequence state: S0–S4 closed as
above; the catalog's draws and verdict are in the results below.

---

## Results: the bench draws behind the verdicts

Every draw below is the 11-ticket set (f5–f9, h1–h6) unless stated, DeepSeek
v4.1 flash through OpenRouter, judge off, a 45-minute wall cap per ticket,
one draw per arm. A one-ticket swing is inside rerun noise: the per-ticket
instrument flips 4 of 10 cells between two draws of the same arm
(`bench-v3-and-instruments.md`), so each verdict below was written as a rule
before the rows were read and is reported with its draw's caveat. Draws are
identified by labels in a runtime corpus file (`Harness.Bench.CallLevel.Corpora`).

### Steering does not move tool choice (draw 1, draw 2, draw 3)

Static prompt steering produced no structured-edit use in 897 edit/write
calls; a dynamic one-line steering note (`Harness.Loop.EditPolicy`) looked
strongly better in draw 2 (10/11 vs 8/11 resolved, -44% wall, -26% calls, -39%
tokens) and did not reproduce in its confirmation draw 3 (9/11 vs 10/11, +19%
wall): the note's win was noise, and the flag defaults OFF
(`HARNESS_EDIT_POLICY=1` opts in). Forcing the structured edit tools made
edits worse per call (draw 2: edit error rate 11.8% -> 51.5%).

### The intent-level edit: `apply_edit` vs the four-tool zoo (draw 4, draw 5)

One model-facing edit tool; `Harness.Edit.Route.pick/1` chooses the mechanism
(symbol / heading / pointer / text) from the one selector the model names.

| Draw | Arm | Resolved | Wall | Steps | Calls | Tokens |
|---|---|---|---|---|---|---|
| draw 4 | four-tool zoo | 9/11 | 2422 s | 439 | 570 | 19.5 M |
| draw 4 | apply_edit | 9/11 | 2043 s | 374 | 497 | 19.4 M |
| draw 5 | apply_edit (default) | 9/11 | 1713 s | 307 | 435 | 11.4 M |
| draw 5 | four-tool zoo | 8/11 | 1842 s | 343 | 468 | 13.9 M |

Equal-or-better resolution at lower cost in both draws (draw 4: -16% wall, -12%
calls, -15% steps; draw 5: -7% wall, -7% calls, -10% steps, -18% tokens). The
router's distribution over the journals: draw 4 73 calls, 60 text (82%), 7
symbol (9%), 6 contract violations that came back as teaching errors and were
each followed by a correct call; draw 5 54 calls, 40 text (74%), 4 symbol
(7%), 10 errored (19%). `apply_edit` is the default coder edit tool.

### The command catalog (draw 9, draw 10, the local-model draw)

Replay census, no model call (a catalog census replay over draw 4, draw 5
and draw 7; 314 journaled shell calls): the catalog can declare 186 (59.2%);
with the `mix.migrate` and `fs.rm` verbs added, 205 (65.3%; 70.0% of the 293
calls that are not a bare `cd`). 91 of the 314 were refused by the shell
fence; the catalog legalises 11 of them as typed verbs.

The rule, written before the rows: ship `run` default-ON iff the catalog
arm's resolution is equal-or-better AND no cost axis (wall, calls, tokens)
rises past the +/-10% band AND at least one ticket improves wall or calls.

| Draw | Arm | Resolved | Wall | Calls | Tokens |
|---|---|---|---|---|---|
| draw 9 (9 comparable cells) | shell | 7/9 | 1667 s | 396 | 10.8 M |
| draw 9 | catalog | 6/9 | 1209 s (-27%) | 314 (-21%) | 7.7 M (-29%) |
| draw 10 (11 cells) | shell | 9/11 | 1523 s | 431 | 10.61 M |
| draw 10 | catalog | **10/11** | 1391 s (-9%) | 362 (-16%) | 7.75 M (-27%) |

draw 9's resolution clause failed (6 < 7; the catalog lacked the `mix.migrate`
verb one ticket needed), so it stayed behind a flag; after the gap verbs were
added and two flaky tests were fixed at the root (the intent-record counter's
owner process; a per-VM unique key), draw 10 passed all three clauses and the
catalog became the default (`HARNESS_ACTION_CATALOG=0` keeps raw `shell`).

On the local 27B model (the local-model draw; the rule was again written first:
resolution >= shell and no cost axis worse than +10%):

| Arm | Resolved | Wall | Steps | Calls | Tokens |
|---|---|---|---|---|---|
| catalog ON | 5/11 | 17,782 s | 343 | 544 | 17.97 M |
| catalog OFF (raw shell) | 5/11 | 18,869 s | 421 | 619 | 21.71 M |

A tie on resolution with a cost edge (-6% wall, -12% calls, -17% tokens): the
catalog does no harm to the local model and is cheaper; it does not raise its
resolution rate. The raw shell was refused on 44 of 104 calls (42%), the
catalog on 9 of 64 (14%), every refusal followed by a correct retry, and
the left-shift ratio (below) rose from 0.0668 to 0.2100.

### The left-shift ratio, standing numbers

an intent-ratio replay over the existing journals: draw 2 0.000 (392 calls),
draw 4 0.145 (482), draw 5 0.114 (420); on the local-model draw 0.2100 (113 of
538) with the catalog on and 0.0668 (41 of 614) with it off.

### Why `apply_edit` failed 17% of the time, and the fix (draw 11)

A replay census of 558 `apply_edit` calls (96 failed, 17.2%) found the
failures were mostly plumbing, not the model: 20 explicit deletions
(`new_text: ""`) were destroyed by the string cast (an empty string became
`nil`, then "needs new_text"), 4 were a replacement sent under another field
name, and 16 of 21 stale-digest refusals were sibling edits of one file
in one model turn. The cast now keeps `""`, the router accepts the two
unambiguous renamed-replacement shapes and records them in `normalized`,
and the teaching errors name the missing selector; the stale refusal still
refuses, now carrying the file's fresh digest. 26% of the failures (4.5% of
all calls) are proven fixed by replay (`test/fixtures/apply_edit_replay.json`
holds masked recordings of 50 route-level rejections). One draw (draw 11): 9/11 resolved,
the `old_text`-without-`new_text` class at 0 of 51 calls (it was 40 of
558), one explicit deletion applied live; the overall failure rate was
11/51 = 21.6%, not lower, because the remaining failures were mostly the
stale sibling cluster.

### Sibling edits of one file: a path lock and a rebase rule (draw 17)

The calls of one model turn run concurrently, so the digest guard leaked
(2 groups of the replayed journals reported two `ok` results from one input
digest: a lost update). `Harness.Edit.PathLedger` serialises the read-check-
write of one file per workspace and records each applied edit;
`Harness.Edit.Rebase.decide/5` applies a stale call to the file as it
stands, under the same lock, only if its digest is the `before` of an edit
this run applied to this path in this same step and nothing else touched the
file since; every other stale call is refused as before, and the result of a
rebased call names the siblings it followed (`rebased_over`). Replay of masked recordings of the
15 sibling groups (45 calls, 26 stale refusals): all 45 apply. Draw 17:
9/11 resolved, 0 of 28 `apply_edit` calls refused as stale (draw 11:
7 of 51), 0 lost updates (the journals before: 2 groups); the rebase itself
fired 0 times because the model sent no sibling edits in that draw, so the
live rate of the new path is untested.
