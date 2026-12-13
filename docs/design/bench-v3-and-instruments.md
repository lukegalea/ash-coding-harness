# Bench v3, the weak-model calibration and the call-level instruments

The bench's per-ticket instrument is noisy: on a 25-ticket set a weak model
flips 4 of 10 cells between two draws of the *same* arm, and a draw's tokens
and wall move 2.1x and 2.2x. Every verdict in `2026-12-10-intent-plane.md`
was one draw on eleven tickets, which is one ticket per effect. This note
records what was built to see further, and what each piece measured. Draw ids
(`dsNN`, `dsw1`, `dswa`, `dsdc1`) are the labels of recorded draws; the run-key
windows they cover are in `Harness.Bench.CallLevel.Corpora`.

## Bench v3: fourteen more tickets (25 in all)

The eleven original tickets (f5–f9, h1–h6) are unchanged so old draws stay
comparable. The new ones are eight replays of this repository's own bugs, four
harder Ash feature tickets and two renames. A replay's fixture is the fix's
*reverse* applied to current main (`fixtures/hN.patch`; the regression tests
the fix added are deleted from the fixture, so the baseline suite is green),
the prompt is the symptom, the check is hidden and behavioural, and every
real fix lives under an unprotected path.

| Ticket | Symptom the prompt describes |
|---|---|
| `h7-seq-owner` | intent records of one run are numbered from 1 again mid-run, or carry a nil `seq` |
| `h8-route-failure-class` | the left-shift ratio reads too low: a routed `apply_edit` that failed afterwards is recorded as a discretion fallback |
| `h9-edit-input-wrapper` | the steering note never fires in real runs: it reads bare arguments, real runs journal them wrapped |
| `h10-success-facts` | a mined template reads `text` ~95%: its distribution is over every `apply_edit` call, a fifth of them rejected |
| `h11-clause-dedupe` | an induced clause the instructions already carry is proposed anyway; an unknown clause id raises `KeyError` |
| `h12-setup-error` | a run that dies in `setup_all` reports no cause and a tail of compiler warnings |
| `h13-stale-cited-digest` | a memory record citing a plain file never goes stale |
| `h14-hermetic-test-env` | `mix test` is red whenever the environment names a cloud model-registry entry |
| `f10-note-share` | notes can be shared with a grantee who reads exactly their shared notes |
| `f11-note-revisions` | a note keeps a revision history and can be restored |
| `f12-note-expiry` | notes expire: hidden from the primary read, a bulk `:purge` |
| `f13-note-quota` | a per-run note quota with upsert and a remaining-count calculation |
| `x1-record-fingerprint` | rename `Induction.Record.digest/1` to `fingerprint/1` across alias styles, docs and a test name |
| `x2-catalog-declaration` | rename `Action.Catalog.fetch/1` to `declaration_for/1`, qualified, piped and local calls |

Each ticket was proven without a model call before it was admitted: the
baseline fails its check, a reference solution passes, and 2–4 near-miss
solutions (a shim left behind, an over-broad rename, a bulk operation that
reads through a hiding primary read, ...) each fail for the intended reason.
Mission and evaluator verdicts agree on every row (28 parity rows, 0
failures); the hide check (471 assertions) shows nothing of the bench is
reachable from the agent's worktree. `Harness.Bench.FixturesApplyTest` applies
every ticket's fixture against the committed tree on every gate and asserts
that every check file exists: it would have failed the day a formatter sweep
silently broke three fixtures (two tickets then ran `env_blocked` in every
draw until they were regenerated).

## Repeat-draw pooling

`Harness.Bench.Pool` (`priv/bench/pool_draws.exs`) pools N draws of one arm
pair over the same tickets into one paired table: resolution as base-only /
test-only / both / neither cells with the exact two-sided sign test, wall,
calls and tokens as the ratio of pooled sums with a seeded paired percentile
bootstrap, and a repeat mode (`--repeat`) that measures one arm against its
own earlier draw (the flip rate of `resolved`, the spread of the totals).
Run on ds121 it gives back that draw's own numbers (9/11 vs 10/11, wall 0.913,
calls 0.840, tokens 0.731) with p = 1.0 and intervals that all contain 1:
the per-draw verdict was a lead, not a result. Three paired draws over 25
tickets are 75 cells per pair; the sign test then needs about 9 discordant
cells at 8–1 (p = 0.039).

## A weak model for the bench (dsw1, dswa)

Bench v3 did not discriminate on DeepSeek v4.1 flash (it solved 13 of the 14
new tickets and 9–10 of the old eleven). The same family and size as the local
model, `qwen38-27b`, runs on OpenRouter with the serving providers pinned
(`config/models.exs`; list price $0.04–0.06 in / $1.25–1.35 out per million
tokens). One calibration draw, **dsw1**: 15 of 25 resolved (60%) for $2.63.
It solves 8 of the 14 new tickets (h8–h11, h13, h14, x1, x2) and none of the
hard Ash feature tickets (f10–f13); on the old eleven it solves 7. Tiers
(`missions/m1-ash-bench/tiers.tsv`, read by `Harness.Bench.Tiers`):
13 easy (the regression set), 10 discriminating, 2 hard.

The rule for calling the instrument useful, written before the result: on the
discriminating set, `harness` against `harness-shell` on the weak model must
either differ on at least one ticket in each direction, or exceed the
per-draw noise from repeats. **dswa** (10 tickets, catalog on vs off):
resolved 4/10 vs 1/10; paired cells base-only 0, test-only 3, both 1,
neither 6 (sign test p = 0.25, its floor at three discordant cells); ratios
`test/base` on the cells both completed: wall 2.09 [0.55, 9.08], calls 0.97
[0.64, 2.35], tokens 1.53 [0.42, 9.01]. The same arm drawn twice (dsw1 and
the A/B's own arm): resolved 2/10 then 4/10, **4 of 10 tickets flip**
(flip rate 0.40), tokens 2.1x, wall 2.2x. Verdict: **not useful at this n**:
one draw of ten tickets on a 27B whose own flip rate is 40% cannot tell a
catalog effect from a rerun. It shows a direction (every discordant cell
favours the catalog), a lead and not a result; about 5–6 paired draws of the
discriminating set (about $16–19) would be needed. The cloud 27B is a
faithful proxy of the local one only in ordering: on the old eleven the local
model resolves 5 and the cloud 27B 8, with 7 of 11 cells agreeing, the same
tickets failing in both (f5, f7, f9) and the local arm losing time to a
45-minute cap on three tickets.

## Call-level instruments

Because per-ticket resolution is that noisy, `Harness.Bench.CallLevel`
(with `Interval`, `Journal`, `Corpora`, `Refusals`, `Report`;
`scripts/call-level.sh`, `priv/bench/call_level.exs`) reads the same journals
at the unit of a tool call (n in the hundreds). Pure Elixir over journal
dumps; no model call. Instruments: (a) refusal and error rate per call, per
interface family (edit: `apply_edit` and the four-tool zoo; exec: `run` and
`shell`); (b) wasted calls (errors retried on the same intent in a later
step); (c) calls and result tokens per successful mutation; (d) the left-shift
ratio; (e) the stall share and wall split; (f) result tokens per resolved
ticket. Every proportion carries a Wilson interval and a **cluster bootstrap
over runs** (a run is one ticket in one context, so its calls are not
independent). An independent Python reimplementation agrees on all 160
compared fields across 10 arms. The false-alarm rate is measured by comparing
arms that ran the *same* interface pairwise (`--noise`): `apply_edit` edit
metrics 0 of 28 pairs flagged; the raw shell's refusal rate 8 of 36 (22%),
which is why a shell-family difference needs its interval, not its point
estimate.

What the interval-bearing re-read says of the earlier per-ticket verdicts:

* `apply_edit` vs the zoo (ds95 + ds100, 22 runs each): left-shift +13.1 pts
  (by construction), tool calls per run 46.6 -> 41.0 (-12%), but the edit
  error rate is 8.2% -> 15.4% per call (+7.2 pts, C[-0.9, +16.1]) and 16 of
  the 20 `apply_edit` errors were retried: the interface is a few points
  worse per call; the win is in fewer calls overall.
* The catalog vs the raw shell: the refusal rate falls only for weak models —
  local 27B 40.4% -> 14.1% (-26.3 pts, C[-39.6, -11.3]), cloud 27B 33.7% ->
  16.1% — and rises slightly for DeepSeek (21.1% -> 25.3%, n.s.); calls per
  executed command fall 1.73 -> 1.16 (local) and 1.51 -> 1.19 (cloud 27B);
  exec-family calls per run fall 7.4 -> 4.0 on DeepSeek pooled; left-shift
  rises 11.2% -> 20.2%, 6.7% -> 19.3% and 10.8% -> 31.8%.
* The steering note: pooled over ds81 and ds90 every call-level difference
  contains zero; the first draw's run-level win appears at the call level and
  vanishes in the second, as the per-ticket verdict said.

The refusal census over every journaled `run` call (610 calls, 8 draws; 89
refused, 14.6%) found 29 refusals that are a near-miss name of a real
argument (`fs.grep` `path` for `paths`, `fs.ls` `paths` for `path`, `git.log`
`limit` for `count`). Verbs now declare explicit aliases
(`Catalog.normalize/2` runs before validation, so a renamed value meets every
type, range, path rule and policy gate as if sent canonically): replayed
through the layer, 24 of the 88 `run_contract` refusals (27%) succeed first
try.

How slices are judged from here: a mechanism *after* the model's decision
(tolerance, routing, validation, error text, a verb that only legalises a
refused shape) is decided by the call-level instruments with a pre-registered
rule and one per-ticket regression draw; a change to *what the model is told
or shown* (instructions, clauses, notes, toolsets, the model) is decided by
per-ticket resolution on the discriminating set over repeated draws.

The infrastructure defects these draws exposed (stalled model streams, the
tamper check, `setup_all` failures) are in `infrastructure-fixes.md`.
