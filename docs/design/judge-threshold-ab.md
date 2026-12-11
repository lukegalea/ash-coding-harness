# Judge-threshold A/B: what the acceptance judge admits, varied on purpose

Status: queued design — a proposal for the next arm after the clause A/B
(#clause-ab) lands. Designs propose; a person decides. Nothing here runs
until the corpus gap below is closed.

## What is actually tunable

The plan-era names (`recall_k`, `decide_k`, `shortlist_k`, `drop_at`) do not
exist in the vendored cascade. The real admission surface, read from
`vendor/ash_acceptance`:

1. **The band table** (`AshAcceptance.Bands.band/5`): a judged verdict
   (`supports` / `contradicts`) is admitted (`met` / `not_met`) only when the
   table is `certified?`, the verdict cites at least one atom, and no cited
   atom's deterministic decision disagrees (an atom carrying `probabilities`
   with `>= 0.5` on the opposite verdict). Everything else is `:review` — a
   person decides. Admission carries the `band_table_version`, so every
   ledger decision names the policy that admitted it.
2. **`never_admit`** (`Judged.verdict`'s opts): turns admission off for a
   whole pass without touching the table.
3. **The disagreement threshold** (`0.5`) and the shortlist construction are
   vendored constants — tuning them is an upstream change, not a host arm;
   recorded here so nobody mistakes them for configuration.

So the arm's variants are band tables (and `never_admit`), not numbers in a
config file. A variant is `%{table: table, never_admit: boolean()}` with the
table's own `version` string.

## The corpus gap (what must exist first)

m1-ash-bench's criteria are check-script criteria: the observed stage decides
them and the judged stage never runs. A threshold A/B needs runs where the
judged stage ran — criteria without an `observe` key, judged over recorded
evidence atoms — **plus a person's label per criterion** (what the right
verdict was). Neither exists yet. The queue is therefore two things:

1. **Tickets or missions with judged criteria** whose evidence lands in the
   run record (the atoms the cascade shortlists). One ticket is enough for a
   first corpus; three is enough for a draw.
2. **Person labels** for those criteria: `%{criterion_id => :met | :not_met |
   :review}`, recorded beside the run, the way the clause A/B's evidence file
   is recorded. Labels are the yardstick; without them a threshold arm
   measures only self-consistency.

## The arm shape (offline replay, no missions)

The cascade judges recorded evidence, so the arm needs no agent, no model
serve and no wall time: for each recorded run, for each variant, run
`AshAcceptance.AgentRun.Judged.verdict/4` over the run's atoms and record the
decision — verdict, cited ids, band, `band_table_version`, citation_error.

`scripts/judge-threshold-ab.sh <runs-dir> <labels.json>`:

1. Load the labelled corpus (run record + labels per criterion id).
2. For each variant (the baseline: the certified table as shipped;
   `never_admit: true`; and any candidate table a person proposes):
   replay every judged criterion and append one JSON line per decision —
   `{"variant": ..., "criterion": ..., "verdict": ..., "admitted": ...,
   "citation": ..., "stamp": ...}` (the evidence-row discipline from the
   clause A/B).
3. The report reads the decisions and prints, per variant: admitted count,
   agreement with the person's labels (precision and recall of `met`/`not_met`
   admissions against the labels, `:review` counted as not-admitted), and the
   citation-error rate — the same judge-citation dimension the clause A/B
   records.

The kernel then ranks the variants as a JudgePrompts-style closed IR:
`actual` is the person's label, `predicted` is the replayed verdict. Nothing
auto-adopts: a band table is certified by a person, and the ledger carries
`band_table_version` on every admission it ever caused.

## Pass / fail

* **Pass**: a candidate table reaches higher label agreement than the
  shipped baseline at equal or lower citation-error rate, over at least one
  full draw, with every admission traceable to its table version.
* **Fail**: any admitted decision that contradicts its person label becomes a
  counterexample recorded against the table's version — the refutation shape
  upstream Phase S1 will name, mirrored here when it lands.
* Both arms' decisions stay reviewable forever: the replay never mutates run
  records; it only reads them and writes its own evidence file.
