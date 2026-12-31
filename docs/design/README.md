# Designs

Gap designs from the hiness review — proposals only. Each names the seam it
would change, the mechanism it borrows, what is deliberately not adopted, and
its pass/fail tests. None is built; nothing here auto-adopts, and adoption is
always a person's recorded act.

| Design | Gap | Status |
|---|---|---|
| [workspace-lease](workspace-lease.md) | two writers can hold one worktree | needs a caller before it is built |
| [steering-while-busy](steering-while-busy.md) | no seam for user input mid-turn | decision fixed ahead of a session host |
| [remote-execution-fencing](remote-execution-fencing.md) | MCP calls carry no identity or replay protection | blocked until a remote executor exists |
| [compaction-summary](compaction-summary.md) | fold truncates old tool results; nothing summarises | pure core can precede any flag |
| [clause-ab](clause-ab.md) | do the three self-check sentences earn their place over `check_each` alone | fire 1: non-inferiority (42/42 both, 0 repairs); cost pending the crossover fire |
| [judge-threshold-ab](judge-threshold-ab.md) | the acceptance judge's admission policy has never been varied on evidence | queued: needs a labelled judged-criteria corpus |
| [compaction-seam](compaction-seam.md) | where the summarisation writer runs and where the summary lives | decided: prepare_messages + a host record; slice three gated on the writer flag |

## Built

Designs that have a built mechanism, with the evidence that decided it.

| Design | Question | Status |
|---|---|---|
| [2026-12-10-intent-plane](2026-12-10-intent-plane.md) | the model emits intents; the harness resolves them deterministically | built; the bench draws that decided each slice are in the doc |
| [2026-12-11-intent-record](2026-12-11-intent-record.md) | one journal unit for every resolver and discretion fallback | built (S1); standing left-shift ratio |
| [2026-12-11-command-catalog](2026-12-11-command-catalog.md) | shell takes raw strings through a post-hoc fence | built; default on after the confirming draw |
| [infrastructure-fixes](infrastructure-fixes.md) | stalled model streams, a tamper check that read a vendor `.gitignore` as hiding, invisible `setup_all` failures | fixed; measurements in the doc |
| [bench-v3-and-instruments](bench-v3-and-instruments.md) | one draw on eleven tickets is one ticket per effect | built: 25 tickets, repeat-draw pooling, a weak-model tier, call-level instruments |
| [2026-12-21-execution-fragments](2026-12-21-execution-fragments.md) | the harness keeps its own workspace and tool-call shapes, computes checkpoints and drops objections | built: the four `ash_agent` execution fragments, a migration with the data move |
| [2026-12-21-run-events](2026-12-21-run-events.md) | nothing publishes what a run does; readers poll the tables | built: `phoenix_pubsub`, a notifier, topics per run, mission, workspace and all runs |
| [2026-12-21-run-readings-and-evidence](2026-12-21-run-readings-and-evidence.md) | how a run is doing is gathered nowhere, and what a verdict rests on is a span | built: the package's gatherer, evidence as a row, the span store as a fragment |
| [2026-12-21-edit-set](2026-12-21-edit-set.md) | what a run changed lives only in process memory | built: digests, paths and workspace on the journal row, `Harness.Edit.Set`, footprint on the edit actions |

## Proposed

Designs with no built mechanism yet.

| Design | Question | Status |
|---|---|---|
| [2026-12-23-work-repo-governance](2026-12-23-work-repo-governance.md) | agents spend their time on git, environment setup, ticket tool surfaces and who may decide; three packages (`ash_repo`, `ash_work`, `ash_governance`) declare them | proposed; a throwaway spike decides whether the sync core fits |
| [2026-12-29-verdict-primitives](2026-12-29-verdict-primitives.md) | what a check declares about the world it touches decides whether its verdict can be reused, replayed and mutated | proposed; ADR 0101 decides the declaration, the first engine is the counterexample record |
| [2026-12-30-promotion-slots](2026-12-30-promotion-slots.md) | every judged criterion reaches one model judge through a single delegation; the recording-only seam journals each verdict while the judge always decides, and a rule can only be proposed after a trial run and a person's recorded approval | recording-only seam built (#294); no rule answers, no promote/rollback/replay path is active |
