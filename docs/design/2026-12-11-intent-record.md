# S1: the intent record and the left-shift ratio

The intent plane's first slice (docs/design/2026-12-10-intent-plane.md): the
record every resolver and every discretion fallback writes, and the standing
query that reads it.

## The record

One journal unit per deterministic decision (and per explicit discretion
fallback), written at an *existing* decision point — S1 adds no new
runtime hook:

    %Harness.Intent.Record{
      run_id:         # the run the decision belongs to
      seq:            # 1-based, per (run_id, decision_point)
      decision_point: # apply_edit.route | edit_policy.note | self_check.clause | discretion.fallback
      mechanism:      # what deterministic point decided; nil for a fallback
      kind:           # :effect | :observation
      subject:        # what the decision names (a path, criteria ids, ...)
      outcome:        # :ok | :error — the decision's result, not the digest's input
      digest:         # the decision's content digest (below)
    }

The digest is `Harness.Induction.Record.digest/1` over
`%{decision_point, mechanism, kind, subject}` — the volatile fields
(`run_id`, `seq`, `outcome`) are excluded, per the convention: two
evaluations of one decision agree in digest.

## ONE QUERY SURFACE (join key)

Every writer emits the *same* line shape — the record's canonical
journal-shaped JSON line (string keys), built by `Record.line/1` and
parsed back by `Record.from_line/1`. The router's mechanism rows, the
EditPolicy note rows, the self-check clause rows, the fallback rows, and
any future clause-evidence rows (`Harness.Induction.JudgePrompts.Evidence`
reads journal-shaped JSONL into the same shape) are therefore **rows in one
surface, not two**: the join key is `(decision_point, run_id, seq)` — the
decision-point id plus the run plus the decision's sequence within the run
at that point. `Record.from_tool_call/1` projects the *existing* journal
(`tool_calls` rows — the mechanism tag already rides in the journaled
apply_edit result) into the same rows, so past corpora replay
without a fire.

## The denominator, pinned early

The left-shift ratio is

    (intents resolved at a deterministic point) / (all tool calls)

**Every tool call the model makes is the denominator.** Tool calls are the
unit the journals already count (the draws are comparable on it), so the
ratio is computable over every existing corpus, unchanged.

Rejected alternatives:

* **Turns** — a turn mixes decisions with prose; a turn count varies with
  the model's chattiness, not with how much work it did. Draws are not
  comparable on turns (different ticket mixes drove different conversation
  shapes), and no existing journal can reproduce a turn denominator
  retroactively.
* **Discretion fallbacks** — that denominator is circular: it grows
  precisely where left-shift is failing, so the ratio would be pinned near
  a constant and stop measuring anything. It also double-counts nothing
  but retries: one fallback + one retry is two units where one decision
  was made.

The numerator counts the tool-call-unit points only (`apply_edit.route`
resolved, `discretion.fallback` resolved by nothing); the record's other
points (`self_check.clause`, `edit_policy.note`) decide no tool call and
appear per-point in the query but not in the overall sum. Every apply_edit
call yields exactly one tool-unit row — routed or fallback — so numerator
+ fallback rows reconcile against the journal's apply_edit count by hand.

## Writers (existing points only)

* `apply_edit` results journal:
  routed → `apply_edit.route` with the mechanism; a route rejection is the
  one place a decision falls to the model explicitly today — the model
  re-decides and retries — so it writes `discretion.fallback` (mechanism
  nil). No new fallback hooks anywhere else.
* `Harness.Loop.EditPolicy` note append (default OFF; the writer is
  correct whenever it is on).
* `Harness.Mission.DoneCondition.self_check_prompt/2` — the clause
  application point; same line shape so the join holds.

## The standing query

`Harness.Intent.Ratio.query(records, total_tool_calls)` — per
decision_point `%{deterministic, total, ratio}` and the overall
`%{deterministic, total, ratio}` against the pinned denominator. The test
computes its expected numbers from a fixture by hand. Replay is read-only
over the draw 2, draw 4 and draw 5 journals on a
host with the journal database (an intent-ratio replay); no bench fire — S1 adds no
model-facing behavior.

## First standing numbers (S1 landed 2026-12-11)

Replay, read-only, over the existing journals (an intent-ratio replay,
PGDATABASE harness_dev on a host that has the journal database; runs keyed by agent_key):

| Corpus | Arm | Tool calls | Left-shift ratio |
|---|---|---|---|
| draw 2 | nudge, pre-apply_edit | 392 | 0.000 |
| draw 4 | apply_edit arm | 482 | 0.145 |
| draw 5 | apply_edit default | 420 | 0.114 |

Hand-verified: 10 sampled draw 5 rows against the raw journal (7 text, 2
symbol → `apply_edit.route`; 1 `apply_edit_route:` rejection →
`discretion.fallback`); totals reconcile (draw 5 54 = 48 + 6; draw 4 76 =
70 + 6).
