# Ontology fixture

A small Ash application, built by hand, for the ontology benchmark: raw rows landed
under the source's own keys, and a model projected from them that questions are asked
of. It is its own Mix project with its own database, and it is built and loaded in its
own VM. The harness never compiles or loads it: code that answers questions over a
model runs where that model's resources are loaded, and the harness reads only what
that code writes.

## The types

| Domain | Type | What it holds |
|---|---|---|
| `Fixture.Landing` | `SourceRecord` | one landed row, keyed by `(source, stream, external_id, region)`, with its raw `payload` |
| `Fixture.Library` | `Tool` | a tool a lending library holds, projected from a `tools` row |
| `Fixture.Library` | `Loan` | one loan of one tool, projected from a `loans` row |

`Fixture.Security` holds the grant model (business units, roles, privileges and who
holds them). It is not a question domain.

Every modelled row keeps the landed rows it came from in `origins`, a list of maps in
`AshMdm.OriginRef` keys. `source_record_id` is the landed row's identity written as one
string, `source=<s>;stream=<t>;external_id=<e>;region=<r>` (`SourceRecord.source_key`),
so a citation can be checked against the source rows without reading the model.

## What every type obeys

- It uses the fixture's base (`Fixture.Resource`, on `AshPlatform.Resource`): the
  tenant boundary and the grant union come with it. No `forbid_if`; a type nobody holds
  a grant on is unreachable.
- Every action declares its effects (`AshAgent.Effects`). `AshAgent.Run.Toolset.build/3`
  drops a target with no declaration without an error, so a missing one would look like
  a type nobody can ask about. `Fixture.Asker.lint/4` turns that drop into a finding.
- Attributes a question may need are `public?`. `Tool.service_note` is not, on purpose:
  the tests check that a read tool never shows it and refuses to filter, sort or
  aggregate on it.
- Migrations come from `mix ash.codegen`, never by hand.

## Grants are rows

`Fixture.Grants.provision_asker/1` is the grading step's: as the `grading` system actor,
it gives the `asker` role a `:read` privilege at `:global` depth on every question type
that is not a landing type, and nothing on a landing type. The builder of a model writes
no grant for the asker. `Fixture.Grants.asker/1` makes a person holding that role and
attaches their actor context, which every policy check then reads without a query.

The types come from configuration (`:question_domains`, `:landing_domains`), so
`Fixture.Types`, `Fixture.Grants` and `Fixture.Asker` name no type of the model; a test
holds them to that.

## Running it

From this directory, inside the harness's devenv shell, with `PGPORT` naming a running
PostgreSQL (16 or later):

```sh
mix deps.get
FIXTURE_DATABASE=fixture_test mix test
```

`FIXTURE_DATABASE` names the database (default `fixture_dev`, or `fixture_test` under
`MIX_ENV=test`); `mix test` creates and migrates it. Dependencies and build output go to
`../../../../_build/fixture/` (the harness's own ignored `_build/`), so the harness's
formatter, whose inputs include `priv/**`, never reaches them.

The fixture depends on the harness's vendored `ash_agent` checkout
(`vendor/ash_agent`, at the SHA in `vendor/PINS.md`), so `bin/setup-vendors.sh` must have
run first. `ash_ai` brings `ash_json_api`, which brings Phoenix as a library; the fixture
starts no endpoint.

Set `FIXTURE_PROBE_LOG=<file>` and the read-path tests append what they observed to that
file, one JSON line per observation.

## What the tests show

`test/fixture/fixture_test.exs`: three question types, one of them landing; an effects
declaration on every action; every modelled row citing a landed row by its source key;
the same seed landing the same rows; no harness module loaded in this VM.

`test/fixture/asker_read_path_test.exs`, the asker's read path through
`AshAgent.Run.Toolset` and the `ash_ai` read tools, each answer checked against the same
question answered directly:

- filter (also across a relationship), sort, count, and the `sum`, `max` and `avg`
  aggregates;
- a person with no role is offered nothing; after provisioning the asker is offered a
  read of each modelled type and none of the landing type, and a direct read of the
  landing type is `Forbidden`;
- refusals: a tool that was not offered, arguments that are not an object, an unknown
  result type, and a write, which is governed and never runs inside the loop;
- the lint names a type whose read has no effects declaration, a type with no read, an
  empty toolset and an unexpected offered type, and never passes any of them;
- `Toolset.run_read/3` re-runs a read outside the loop and returns the loop's text; run
  as a person without the grant, it is an error, never an empty answer.

`test/fixture/evidence_cap_test.exs`: 10,000 rows re-read through `run_read/3`, page by
page, give the same source-key digest as the set read directly.

Two things the tests pin down that a grader has to allow for:

- The base paginates reads (50 rows by default, at most 250 a page). A read asked for
  10,000 rows returns 250 and says there is more, so an evidence re-run pages.
- `avg` over a decimal comes back as a JSON number, not a decimal string, and an
  aggregate over a field that is not public comes back as a generic "unexpected error"
  rather than saying the field is not public.
