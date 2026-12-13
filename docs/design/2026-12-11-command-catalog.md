# The command catalog — intent-level shell and the general contract

## Evidence
Census over the post-12-10 bench corpora (~4.8k tool calls): shell = 1,080
calls, dominated by ~6 verbs (git status/diff/log/clean 217, mix
format/ash.codegen/run 152, cd+ls 68, grep 16). A small typed catalog
plausibly covers 70–80%. Today shell is a raw string through ShellGuard —
a post-hoc fence: no schema, no allowed-values knowledge, no semantic
composition; "what worked" lives in memory prose the model ignores. Tell: `grep -rn` inside shell ×16 despite kit_grep existing.

## The general contract (every model-facing surface)
(a) typed declaration — verb → args (types, allowed values) → effect
class (observation|effect) → exit semantics → idempotency;
(b) the model declares {verb, params}, never a string;
(c) a pure composer builds the invocation; validation errors teach the
contract (the apply_edit pattern: 6/6 self-corrected);
(d) execution through the native path; an S1 Intent record at
decision_point action.catalog;
(e) admission only by measurement (replay census → one 22-run draw →
rule-first verdict; expiry on refutation).

Surface status: reads/greps/globs intent-level (S2); edits;
Ash actions already intent-level by construction (the proof); shell →
this slice; MCP folds in (schemas are catalog entries); test scoping →
measured and declined — 97% of test calls are already one file, a safe
`changed` scope costs wall; git effects → policy as type constraints ("never force-push"
becomes unrepresentable, not forbidden).
Raw shell stays as the journaled discretion fallback — never chase 100%;
open-ended composition is the fallback's legitimate home, and every
out-of-catalog call is a catalog-gap signal induction mines for the next
verb. Metrics: catalog coverage per surface, fallback-rate trend,
S1's left-shift ratio.

Doctrine: models observe; declarations decide; the kernel proposes and never
decides. Evidence base: the replay censuses and draws in
`docs/design/intent-plane.md`.
