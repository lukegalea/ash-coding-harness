# Competency-question sets

A competency question (CQ) is a question in business words that a model built
from raw data must answer, with evidence. This directory holds the record a CQ
is written as, how a set of them is locked, and what a run records so its
grading can be checked later. Nothing here names a resource of the app under
test: a CQ is written against the source data's vocabulary, and its expected
answer comes from an oracle over that data, never from the model.

| File | What |
|---|---|
| `cq.schema.json` | One CQ template: one line of a `<split>.jsonl` file. |
| `run_record.schema.json` | What a draw pinned: template hash, realised text, key file hash, oracle version. |
| `cq_lib.exs` | Validation, the lock and run-record admission (`Harness.Bench.Cq.*`). |
| `cq.exs` | The command line over `cq_lib.exs`. |
| `smoke/` | The smoke task's dev CQs (an invented tool-library loans domain) and their lock. |

## A template

A template is a pattern with `{slot}` placeholders; the slot values are drawn at
grade time from a seed, so the realised question differs per run. Fields:
`id`, `version`, `split` (`dev`, `held_out`, `canary`), `text`, `slots`,
`archetype` (what the answer needs), `answer_type` (`count`, `set`, `ranked`,
`table`, `ratio`, `duration`, `label`, `gap`), `normalise`, `tolerance`
(required for `ratio` and `duration`, absent for `count`, `set` and `label`),
`rule` (how the key is computed, in words a reviewer can check),
`min_evidence` (see Evidence below), `presuppositions` (checks a draw's key must pass first), and
`expected_gap` (for a question designed to be unanswerable: the gap kind a
correct answer names, from `ash_provenance`'s `unreadable`, `failed`, `erased`,
`not_recorded`, `archived`). An optional `retired` says why it no longer counts.
The schema is closed: a field it does not know is refused.

The expected answer is never in a template. It is in a key file per draw.

## Evidence

Evidence is cited as addresses, in answers and in keys alike: one
`AshProvenance.Address` in text form per cited item,

```
https://<authority>/<slice_id>/<type>/<id>[?as_of=<ISO 8601>][#<attribute>]
```

The `<id>` is built from the source's own keys (for example `<document>_<item>`
for an item), never from a surrogate id the app under test made up and showed
the model: a surrogate is not an address. A composite id is `k=v` pairs joined
with `;`; its canonical text has the pairs sorted by key, so the same record
cited with its pairs in another order is one record, and digests are taken over
canonical texts. A `set` or `ranked` answer whose
members are records lists their addresses, so set comparison and evidence use
one form. Overlay refs, resource names and module names are never evidence, so
a candidate built on any stack is graded the same way.

`min_evidence` says what an answer must cite:

```json
"min_evidence": {"basis": "rows", "types": ["item", "event"], "over_cite": {"factor": 3, "floor": 3}}
```

* `basis`: `rows` (every qualifying record, the minimal support), `aggregate`
  (the qualifying set, of which the key may give only a digest) or `none` (a
  gap: nothing to cite).
* `types`: the address types that count as support. At least one unless the
  basis is `none`. It replaced `streams`, which named the fixture's own landing
  streams; there is no alias.
* `over_cite` (optional): `factor` and `floor`, both required and positive
  integers. Evidence may hold at most `max(floor, factor × |minimal support|)`
  addresses, must contain the minimal support, and every address must resolve
  in the slice, name a record the run's reads returned, and be of one of the
  `types`: the cap replaces the precision threshold, so an unread or off-type
  citation is refused outright. With a key that gives only an aggregate's
  digest, a cited set inside the cap that does not hash to it is `unknown`
  (containment cannot be read from a digest) unless it is no larger than the
  support, which is `out`. Absent means no cap. The rule sits in the template so a
  reviewer can see it; the grader (`../grader`) applies it.

## Acceptance roots

A CQ set lives in an acceptance root: a directory with `root.json`, one
`<split>.jsonl` per split it may hold, and its lock at
`priv/acceptance/acceptance.lock.json` (the path `AshAcceptance.Lock` uses).

```json
{"format": 1, "task": "smoke", "item": "cq/smoke", "visibility": "public"}
```

A `public` root holds `dev.jsonl` only. A `sealed` root, kept outside this
repository, holds `held_out.jsonl` and `canary.jsonl` only. Any other `.jsonl`
file is refused rather than skipped, and so is a record in another split's
file. A task is graded from its public root and, where it has one, its sealed
root; an id declared in both is refused.

## The lock

Each template is locked as an `ash_acceptance` agent-run criterion: id
`<item>/<cq id>`, the text as its wording, one `probe` observation with check
id `cq-<cq id>`, and every other field under `"cq"`.
`AshAcceptance.AgentRun.Criterion.hash/1` covers the whole criterion, so the
lock protects the metadata (rule, tolerance, normalisation) as well as the
wording. The rules are `AshAcceptance.Lock`'s: an edit at the same version is
refused, a lower version is refused, a deleted template must be retired first,
and a retired id is never reused. Retiring needs no new version.

So any change to a locked template, `min_evidence` included, bumps its
`version`, and the lock is rewritten with `cq.exs lock` in the same change. A
schema change that every template must follow (as `types` replacing `streams`
did) bumps every template it touches.

`mix ash_acceptance.lock` reads spec modules only, so CQ sets are locked with
`cq.exs lock`.

## Run records and the report

The lock protects a template, not its key: a `probe` criterion holds no
expected answer. So each CQ asked in a run gets a record, written at draw time,
that pins the template's locked version and hash, the draw (seed, slot values,
SHA-256 of the realised text), the key file's SHA-256 and the oracle version.

Before a report reads a record it admits it: a record whose template changed,
whose realised text does not match its slots, whose key file changed or is
gone, whose key path leaves the key root, or whose template is unknown or
retired is refused, with why. A refused record is listed as refused, never
dropped. A report is never built over a root whose lock is not current.

## Commands

Run from `harness/`:

```bash
mix run --no-start priv/bench/ontology/cq/cq.exs validate priv/bench/ontology/cq/smoke
mix run --no-start priv/bench/ontology/cq/cq.exs lock priv/bench/ontology/cq/smoke --check
mix run --no-start priv/bench/ontology/cq/cq.exs lock priv/bench/ontology/cq/smoke
mix run --no-start priv/bench/ontology/cq/cq.exs admit --key-root KEYS --root priv/bench/ontology/cq/smoke RECORDS.jsonl
```

Each exits non-zero on any problem. The tests are in `test/harness/bench/cq/`;
the grader's own tests (`../grader/test/cq_grader/template_test.exs`) also
validate every shipped template against the schema and check its lock.
