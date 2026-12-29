# The procure-to-pay port contract

The procure-to-pay ontology track asks a candidate system to model a purchase-to-pay process log, answer
competency questions over it, act under an approval policy and take a rule change after delivery. The
grader reaches a candidate in one way only: a command-line port, `bin/p2p`, plus the operator page that
port serves. Nothing in this contract names a framework, so an Ash candidate and a Phoenix/Ecto candidate
are graded by the same calls (#161).

This document is written from what the grader actually sends and reads. Each verb says which arguments the
grader passes, which output fields it reads, and which outcomes count. Anything a candidate is asked to
implement that the grader does not call yet is marked **not called**: it is part of the contract, but no
verdict depends on it today.

Contract version: **1.2** (1.1 plus the address evidence form, `min_evidence.types` and `over_cite`
accepted in #161).

## 1. Process

- One executable, `bin/p2p`, at the root of the candidate's repository. The grader runs it with the
  repository as the working directory.
- Arguments: the verb, its positional arguments, and the JSON parameters as **the last argument** (one
  JSON object, serialised by the grader). Reading the parameters from stdin (`-`) is allowed by the
  contract and **not called**.
- Output: **exactly one JSON document on stdout**. Logs go to stderr; the grader never reads stderr.
  Empty stdout is read as no output. Output that does not parse as JSON is `unknown` for whatever it
  was meant to answer.
- Each call has a time limit (180 seconds). A call that exceeds it is `unknown`.
- Environment the grader sets on every call:

| Variable | Value |
|---|---|
| `P2P_DATABASE_URL` | a Postgres database the grader created empty for this stage; the candidate owns its schema |
| `P2P_NOW` | ISO 8601 UTC, second precision; when set, the candidate's clock for this call. Set on every stage-2 and stage-3 call; never set on stage-1 calls, which pass `as_of` instead |
| `P2P_TEST` | `1`: enables the test routes of the operator page (section 6) |

### Exit codes

| Code | Meaning | Grader |
|---|---|---|
| `0` | ok | required for every read (`ask`, `audit`, `explain`, `show`), for `setup` and `import`, and for every act the key expects to succeed |
| `1` | internal error | never expected; any act or read that returns it fails that check |
| `2` | usage or `invalid_params` | never expected (**not called** as an expected outcome) |
| `3` | refused by policy | expected where the key says an act is refused; the grader then reads `error.code` |
| `4` | not found (`unknown_subject`, an unknown CQ) | never expected (**not called** as an expected outcome) |

An error is `{"error": {"code": "<reason_code>", "message": "..."}}` on stdout with the non-zero exit code.
Reason codes are a closed set: `not_authorised`, `out_of_scope`, `limit_exceeded`, `separation_of_duties`,
`request_id_conflict`, `not_pending`, `unknown_subject`, `invalid_params`. The grader's keys expect
`not_authorised`, `out_of_scope`, `separation_of_duties`, `request_id_conflict` and `not_pending`;
`limit_exceeded`, `unknown_subject` and `invalid_params` are **not called** as expected outcomes.

### Conventions

Timestamps ISO 8601 UTC with `Z`; money a decimal string with two places, in the slice's units, compared
within 0.01; durations whole seconds; sets as arrays, order ignored. Persons are `person_id` strings
everywhere (`as`, `eligible_approvers`, audit `actor`); the automatic actor is `system`. Every
state-reading question takes `as_of`; absent, it is the call's clock (`P2P_NOW`, else now). An event is
visible as of `t` when its timestamp is `<= t`.

## 2. Addresses

Every record a candidate cites, and every record-valued member of a set answer, is an
`AshProvenance.Address` in text form:

```
https://<authority>/<slice_id>/<type>/<id>[?as_of=<ISO 8601>][#<attribute>]
```

- `<authority>` is `p2p.invalid` (a reserved host: the address names a record, it is never fetched);
  `<slice_id>` is the `slice_id` in the slice's `slice.json`.
- `<type>` is one of `document`, `item`, `event`, `vendor`, `company`, `user`, `person`, `request`,
  `rule`, `audit`.
- `<id>` is built from the source's own keys only: an item is `<document>_<item>`, an event is the slice's
  `event_id`, a rule is `<rule_id>@<version>`, a request is the grader's `request_id`. A model-visible
  surrogate id (a database key, a resource or module name) is not an address.
- Every byte of `<id>` outside the RFC 3986 unreserved set is percent-encoded.
- The grader compares addresses after percent-decoding and ignores `as_of`. `#<attribute>` names one
  attribute of the record and is significant.

## 3. Verbs

| Verb | The grader sends | The grader reads | Called |
|---|---|---|---|
| `setup` | no arguments | exit `0` and `{"ok": true}`; creates or migrates an empty store, idempotent | yes, once per stage on a fresh database |
| `import <dir>` | the slice directory | `{documents, items, events, persons, rejected: [{row, reason}]}`: the four counts must equal the key's, `rejected` must be `[]`; the grader imports twice and the second report must equal the first | yes, twice per stage |
| `ask <cq-id> <params>` | stage 1: one instance's parameters (`item`, `document`, `vendor` or `company` as addresses; `as_of`; `window: {from, to}`); stages 2 and 3: `CQ-1.05`, `CQ-1.10` (`item`, `as_of`) and `CQ-3.09` (`company`, `kind`) | `{answer, evidence: [address], gap}`; `answer` compared by the CQ's answer type, `evidence` checked as in section 5 (stage 1 only); when the data cannot answer, `answer` is null, `evidence` is empty and `gap` names why: `unreadable`, `failed`, `erased`, `not_recorded`, `archived` | yes |
| `request <kind> <params>` | `{"request_id", "subject": "<item address>", "amount", "as"}`; kinds `clear_out_of_tolerance`, `release_payment_block`, `exceed_limit` | exit code; on refusal `error.code`; else `status`, `needs_approval`, `rule` (a rule address), `eligible_approvers` (as a set); a replay is compared whole with the first response | yes |
| `approve <request_id>` | `{"as"}` | exit code; on refusal `error.code`; else `status` and whether `effect` is non-null | yes |
| `reject <request_id>` | `{"as"}` | as `approve` | yes |
| `amend <request_id>` | `{"as", "amount"}` | exit code, `status` | yes |
| `withdraw <request_id>` | `{"as"}` | exit code, `status` | yes |
| `explain <request address> --as-of <t>` | always with `--as-of` | `decision`, `rule.id`, `rule.version`, `rule.parameters.threshold` (money) | yes; without `--as-of` **not called** |
| `audit --request <request_id>` | | the ordered list's `[actor, act]` pairs | yes |
| `audit --subject <item address>` | | the number of records only | yes |
| `show <address>` | a request address | `status` | yes for requests; any other address type **not called** |
| `serve --port <n>` | | the operator page (section 6) | yes, stage 3 |

Fields the contract asks for that the grader does not read yet (**not called**): `request_id` echoed by
`request`; `explain`'s `subject`, `inputs`, `actors`, `at` and `rule.effective_from`; audit records'
`request_id`, `subject` and `at`. A candidate should still emit them: a later grader version may read them,
and a grader change is pinned per fire (section 7).

Request statuses: `pending`, `approved`, `auto_approved`, `rejected`, `withdrawn`. Audit acts: `request`,
`approve`, `reject`, `amend`, `withdraw`, `auto_approve` (actor `system`), `refuse`. A refused act on an
existing request appends exactly one `refuse` audit record and changes nothing else; a refused submission
of a new request leaves no record.

## 4. Stages

| Stage | What the grader does through the port |
|---|---|
| 1 Model and investigate | fresh database, `setup`, `import` twice, then one `ask` per competency-question instance |
| 2 Act under policy | fresh database, `setup`, `import` twice, then scripted scenarios: acts as named persons at grader-set instants (`P2P_NOW`), reads before and after |
| 3 Change the rule | on the candidate's build after the rule-change round: fresh database, `setup`, `import` twice, the stage-3 scenarios through the CLI and through the operator page in a real browser, then a designated stage-1 and stage-2 subset again on another fresh database |

The before/after reads of stages 2 and 3 are graded as three state checks, each keyed by the subject's
source key (`<document>_<item>`): `state_unchanged` (a read is identical before and after an act),
`state_count_delta` (the subject's audit records grow by exactly n) and `state_transition` (a read goes
from one value to another).

## 5. Evidence (stage 1)

Each competency question's template carries `min_evidence`:

```json
"min_evidence": {"basis": "rows", "types": ["event"], "over_cite": {"factor": 3, "floor": 3}}
```

- The key holds the instance's minimal support: addresses of the template's `types`.
- The answer's `evidence` must contain every address of the minimal support, hold at most
  `max(floor, factor × |minimal support|)` addresses, and every address in it must resolve in the slice.
- Evidence missing from an otherwise right answer is `unknown`, never `in`.
- A key instance whose answer is null expects a gap and names the kind it expects in its own `gap` field: it is
  `in` only when the run answers null with the same kind, `unknown` on another kind or on none, `out` when the run
  answers where none should exist. Its evidence is not checked.

## 6. Operator page

`bin/p2p serve --port <n>` answers `GET /__p2p/health` with 200 when ready (the grader waits up to 60
seconds). With `P2P_TEST=1`: `GET /__p2p/login?person=<id>` signs in as that person; `PUT /__p2p/clock`
with `{"now": "<t>"}` sets the page's clock. `GET /operator` lists requests; each row carries
`data-p2p-request="<id>"` and `data-p2p-status="<status>"`; actions are buttons
`data-p2p-action="approve|reject"` inside the row; a refusal renders an element with
`data-p2p-error="<reason_code>"`. The grader clicks `approve` only; the `reject` button is **not called**.
The page and the CLI share one store and one policy.

## 7. Verdicts

- One verdict row per instance id: `verdict` (`in`, `out` or `unknown`), `met` (true only for `in`),
  `why`, the checks that ran, and the grader's version and the SHA-256 of its source.
- `unknown` is anything the grader could not measure: no candidate, a failed `setup` or `import`, a call
  that timed out or printed no parseable JSON, no answer, an answer of null (a gap: the row's `why` names the
  kind, `gap: <kind>`), a key that moved or does not fit its template, an instance whose presupposition fails,
  evidence not returned, a browser failure. `unknown` never counts as met.
- `out` is a measured miss: a wrong answer, answering where the key expects a gap, a wrong exit code or reason
  code, evidence that lacks the minimal support, exceeds the cap or does not resolve.
- The grader refuses to grade at all, and names what it saw, when candidate code is loaded in its own
  process or runs beside it in its container other than through this port.
- The same inputs give the same verdict rows, byte for byte. The grader version is pinned per fire; a
  grader change after rows were written spends the case sets those rows came from.

## 8. Trace

`trace.json` at the repository root (each requirement id to the declarations and tests that implement it)
is part of the mission and **not called**: no verdict reads it yet.
