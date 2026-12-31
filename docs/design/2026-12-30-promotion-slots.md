# Promotion slots: the judged stage journals every verdict at one seam, a rule may settle the routine slice before the judge is called, and the judge stays the residual route

Status: proposed design — nothing here is built. It proposes the harness's
first promotion slot, `mission.judge.admission`, served by the
[`ash_promotion`](https://github.com/lukegalea/ash_promotion) package (MIT).
The mechanism is borrowed, not invented: the shadow-then-promote convention of
[`AshEvents.Projections.Promotion`](https://github.com/lukegalea/ash_events_projections/blob/main/lib/ash_events/projections/promotion.ex).
Designs propose; a person decides. Nothing auto-adopts.

## The seam

The judged stage's whole admission surface is one delegation,
`harness/lib/harness/mission/done_condition.ex:157-159`:

```elixir
@impl true
def judge(criterion, run, _mission, opts),
  do: Harness.Mission.Judge.verdict(criterion, run, opts)
```

and the exemplar's judge repeats and judge controls call the same
`Harness.Mission.Judge.verdict/3` directly
(`harness/lib/harness/exemplar/runner.ex:197` and `:232-234`). Three call
sites, one function, no journal: what the judge admitted, over which evidence
and under which configuration, lands as a span on each run's trace and is
otherwise not queryable across runs. The gap is already recorded in
[judge-threshold-ab.md](judge-threshold-ab.md) — the admission policy has
never been varied on evidence, because there is no labelled judged-criteria
corpus to vary it against.

The proposal moves all three call sites onto one function,
`Harness.Promotion.Judged.verdict/3`. It builds a packet (`criterion_id`,
`kind`, an evidence summary, `run_id`), calls
`AshPromotion.ask("mission.judge.admission", packet, ...)`, and returns the
result's value as the verdict:

* the slot's current candidate answers — the judge as loaded today by
  `Harness.Mission.Judge.fetch/0`, unchanged;
* a rule candidate, once promoted, settles the routine slice before the model
  is called;
* everything the slot cannot settle takes the residual route, and that route
  is the judge. A `:refused` result takes the judge's existing
  `insufficient/2` path, and the moduledoc's stance stands: a judge that
  cannot answer is not an answer — the criterion waits on a person.

The slot is the harness's own left shift, and it accumulates its own corpus:
every judged criterion becomes a `promotion_seam_rows` row whose result is the
recorded verdict, keyed by run, criterion, epoch and candidate digest — the
labelled-rows prerequisite [judge-threshold-ab.md](judge-threshold-ab.md)
names before the admission policy is varied at all.

## The mechanism borrowed

`AshEvents.Projections.Promotion` is the house's one shadow-then-promote
convention: build a shadow from the live projection, replay until it is not
behind, refuse drift (`{:shadow_behind, ..}`, `{:shadow_drift, ..}`,
`{:differs_from_live, ..}`), then swap shadow and live in one transaction,
with rollback as the symmetric move. The
[`ash_promotion`](https://github.com/lukegalea/ash_promotion) package
generalises that convention to any versioned implementation and keeps its
vocabulary:

* a **slot** is a named implementation point (`mission.judge.admission`) that
  serves one current implementation and changes only by promotion;
* a **candidate** is one versioned implementation of the slot (`:draft`,
  `:shadow`, `:active`, `:retired`, `:released`) — for this slot the kinds are
  `:model` (the judge wrapper above) and `:rule` (a bundle induced over the
  slot's own seam rows);
* a **shadow run** replays the slot's recorded seam rows over the candidate
  and gates on them; a shadow candidate is never served to a caller;
* a **seam row** is one ask and its answer, naming the epoch and the candidate
  digest that produced it — evidence is keyed to hashes, and any change is
  stale rather than silently accepted;
* position is not disposition: whether anyone wants the candidate stays on
  the linked proposal; the slot is a service position;
* promotion is a person's act; drift reopens a proposal, it never promotes.

## Deliberately not adopted

* **A fifth proposal state machine.** Four exist, and
  [ADR 0079](https://github.com/lukegalea/ash_enterprise/blob/main/docs/adr/0079-a-proposal-is-fenced-checked-and-remembered.md)'s
  rule is that no fifth is wanted. The linked proposal stays the want-record
  with its own disposition; the slot reads it, never copies it.
* **Auto-promotion on metrics.** No threshold over the seam journal — fewer
  judge calls, lower latency, any dashboard — promotes anything. The reading
  informs a person; a person promotes.
* **Hot reload as a verdict producer.** The slot records verdicts and routes
  asks; it never produces them. The cold gate stays the only verdict producer
  for code that lands.

## The pre-registered draw

The draw that would ever move the gated arm out of shadow is registered
before its first row exists, in its public-safe shape: arms `judge-only` and
`judge-gated` over the same missions with the same judge; the gated arm
becomes a shadow candidate only if judge calls per ticket fall by at least
30 % with Wilson intervals apart and resolution stays inside the noise band;
a negative result is recorded and the candidate withdrawn. Declining is a
recorded outcome, not a failure to launch, and nothing in the draw promotes:
the candidate waits in shadow with its replay evidence until a person
promotes or withdraws it.

## Pass / fail

* **Pass**: a run with a judged criterion writes a `promotion_seam_rows` row
  for `mission.judge.admission` whose `result` is the verdict the done
  condition recorded, naming criterion, run, epoch and candidate digest.
* **Pass (regression)**: with the slot's row removed, the judge is called
  exactly as before — same verdict entry, `unjudged` when the judge is off,
  `insufficient` when it cannot load. The seam adds a journal, never a
  behaviour.
* **Fail**: any path where a shadow candidate's answer reaches a caller; any
  promotion without a completed shadow run keyed to the candidate's content
  hash and a person's recorded act; any ask answered by a stale candidate.

## Related

* [judge-threshold-ab.md](judge-threshold-ab.md) — the corpus gap this seam
  closes; the arm it queues is the draw above.
* [`AshEvents.Projections.Promotion`](https://github.com/lukegalea/ash_events_projections/blob/main/lib/ash_events/projections/promotion.ex)
  — the convention generalised; its refusal atoms and its symmetric rollback
  are kept as-is.
* [`ash_promotion`](https://github.com/lukegalea/ash_promotion) — the package
  (MIT) holding slot, candidate, shadow run and seam row.
* [ADR 0079](https://github.com/lukegalea/ash_enterprise/blob/main/docs/adr/0079-a-proposal-is-fenced-checked-and-remembered.md)
  — the proposal axes the slot reads instead of adding a state machine.

## Status

Proposed. Nothing is built. The order if it is adopted: this note; the slot's
tables; the seam, with all three call sites cut over together; the propose
path over the slot's own rows; the draw above, recorded either way.
