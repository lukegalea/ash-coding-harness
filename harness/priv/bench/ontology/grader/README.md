# Competency-question grader

Grades one competency-question (CQ) draw: the asker's run record (an
`AshAcceptance.AgentRun`, as JSON) against the draw's key file, under its
template (`../cq/cq.schema.json`). It is its own Mix project. It is built and
tested apart from the harness and from the app under test, and it never loads,
imports or names a module of that app.

```elixir
{:ok, row} =
  CqGrader.grade(template, {key_bytes, key_sha256}, agent_run_json, slice: slice_addresses)

row["verdict"] #=> "in" | "out" | "unknown"
```

`slice_addresses` is every record address of the slice the key was computed
over. The oracle writes it once per slice; each key pins it by digest
(`slice.sha256`), so a citation is never resolved against another slice.

| Module | What |
|---|---|
| `CqGrader` | `grade/4`: the isolation check, then the layers below, then one row |
| `CqGrader.Isolation` | refuses to grade when a module that is not the grader's own is loaded |
| `CqGrader.Key` | reads a key file, checks the hash the run record pinned, and refuses a malformed key or one that does not fit its template |
| `CqGrader.Compare` | the answer against the key, per answer type, `normalise` and `tolerance` |
| `CqGrader.Evidence` | the answer's citations, scored at addresses against the key's qualifying set, under the template's `over_cite` cap or the thresholds |
| `CqGrader.Address` | a citation read as an `AshProvenance.Address`, and the record it names |
| `CqGrader.Slice` | the slice's record addresses, checked against the digest the key pinned |
| `CqGrader.CqLib` | the CQ set library beside the templates (`../cq/cq_lib.exs`) |

**Three guarantees, each tested:**

1. **Isolation is checked, not assumed.** `grade/4` returns
   `{:error, {:isolation, modules}}` and grades nothing when a loaded module is
   neither the runtime's, Elixir's, the grader's build, nor in-memory code
   compiled from one of the grader's own source files. A module compiled from a
   string, or read from another build's beam file, is foreign whatever it is
   called.
2. **What was not measured is `unknown`, never `in`.** That covers a template
   that does not validate against `cq.schema.json`, no run, a run that did not
   complete, no answer, no key, a key whose bytes moved, a malformed
   key or one that does not fit its template, a draw that fails a presupposition,
   evidence the run did not record or whose re-read was capped or failed, and
   evidence cited with no slice, or a slice other than the one the key pinned.
   One failed run is measured: when its answer is not a gap, is not empty and
   cites nothing, and its `evidence` check says `uncited`, the answer is compared
   and the evidence is `out`. A missing citation fails on `min_evidence`; it is
   not an unmeasured draw.
3. **Evidence is graded at addresses on source keys, never at the app's type
   names.** A citation is one `AshProvenance.Address`,
   `https://<authority>/<slice_id>/<type>/<id>[?as_of=...][#<attribute>]`, and
   counts as the record it names; a composite id's pairs are sorted by key, so
   one record has one text whatever order its pairs were cited in. What counts is the answer's own `refs`, and
   only those the run's reads returned. A citation the reads did not return
   counts against precision. The run's `refs` (what an answer may cite) are not
   scored themselves.

Every cited address must resolve in the slice: a citation that is not an
address (the old `source=...;stream=...` form included), is outside the slice,
or names no record of it (a surrogate id is one) makes the evidence `out`.

With `min_evidence.over_cite` in the template, evidence holds at most
`max(floor, factor × |minimal support|)` addresses, contains the minimal
support, and cites only records the run's reads returned, of the template's
`types`; that cap is the over-citing rule, so `:min_precision` is not applied.
With a digest-only aggregate key, a set inside the cap that does not hash to the
digest is `unknown` (containment is not measured), or `out` when it is no larger
than the support.
Without it there is no cap, and the thresholds (`:min_recall`,
`:min_precision`) hold; they default to 1.0 until they are calibrated.

```sh
mix deps.get
mix format --check-formatted
mix compile --warnings-as-errors
mix test
```

The `grader` job in `.github/workflows/gate.yml` runs these steps.
