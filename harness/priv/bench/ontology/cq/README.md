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
`min_evidence`, `presuppositions` (checks a draw's key must pass first), and
`expected_gap` (for a question designed to be unanswerable: the gap kind a
correct answer names, from `ash_provenance`'s `unreadable`, `failed`, `erased`,
`not_recorded`, `archived`). An optional `retired` says why it no longer counts.
The schema is closed: a field it does not know is refused.

The expected answer is never in a template. It is in a key file per draw.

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

Each exits non-zero on any problem. The tests are in `test/harness/bench/cq/`.
