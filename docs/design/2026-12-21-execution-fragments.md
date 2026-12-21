# The four execution fragments replace the harness's own journal shapes

Status: built in this change (H1.1). Needs no new dependency of its own; moves the `ash_agent` pin
from `f5b4dde` to `7ecc10c`, the first head that carries the fragments (and brings `scoped_env`, a
pure-Elixir git dependency, into `mix.lock`).

## What was observed

`ash_agent` now ships four Spark fragments for what an agent run leaves behind in a
workspace: `AshAgent.Workspace`, `AshAgent.ToolCall`, `AshAgent.Checkpoint` and
`AshAgent.Objection`. The harness predates them and keeps its own versions of two and
computes the other two:

| Concept | Harness before | Fragment |
|---|---|---|
| Workspace | `Harness.Mission.Workspace`: path, key, lease, base, db_name, status (text), created_at | adds `mission_id`, `run_id`, `branch`, `store_name`, `failure`, `ready_at`, `torn_down_at`, status as an atom |
| Tool call | `Harness.ToolCall`: run_id, seq (always nil), tool, args (text), result, exit_code, duration_ms | `seq` unique per run, `workspace_id`, `status`, `paths`, `args` as a map, `digest_before`, `digest_after` |
| Checkpoint | a `Harness.Memory.Record` of kind `checkpoint`, the seven fields rendered into one `claim` text | one row per checkpoint, the seven fields as columns, a `kind`, numbered per run |
| Objection | `Harness.Loop.Objections` returns a decision; nothing keeps it | a row with gate, severity, path, reason, markers and what became of it |

Two copies of one shape drift. A second reader of any of them (a surface that lists what a run
did, a replay of a journal) has to learn both.

## The decision

Adopt the fragments. Keep what the rest of the harness reaches by name.

- **`Harness.Mission.Workspace` and `Harness.ToolCall` keep their module names and their
  tables** (`workspaces`, `tool_calls`). A run's `subject_type` is the string
  `Harness.Mission.Workspace`, and every tool is addressed as `Harness.ToolCall.<action>` in
  invocations, catalogues and the model-facing declarations. Renaming either would be a data move
  for no reader's benefit. Each now carries its fragment and keeps its own extra attributes and its
  tool actions.
- **`Harness.Checkpoint` (`checkpoints`) and `Harness.Objection` (`objections`) are new
  resources**, one table each, on `Harness.Repo`.
- The memory record of a checkpoint stays: it is what retrieval searches. The row is written next
  to it and carries the fields as data.

## Column compatibility

The bench and replay readers read `tool_calls` by column. What changes, and what does not:

| Column | Before | After | Reader impact |
|---|---|---|---|
| `tool_calls.args` | text, the JSON as sent | `jsonb` object | readers that decode the text get a map; the call-level dump casts to text so its JSONL keeps "raw JSON text" |
| `tool_calls.seq` | nil | 1.. per run, unique with `run_id` | a call can be ordered by `seq`; `recorded_at` stays |
| `tool_calls.recorded_at` | `utc_datetime` (seconds) | `utc_datetime_usec` | ordering within one second becomes possible; the dump's `ts` is unchanged in shape |
| `tool_calls.run_id` | nullable | not null | see the data move |
| `workspaces.status` | text | text (atom values) | the raw `INSERT INTO workspaces (id, path, status)` in the test support still works |
| `workspaces.created_at` | `utc_datetime` | renamed `inserted_at` | no reader outside the resource |
| `workspaces.db_name` | text | renamed `store_name` | the same fact as the fragment's `store_name` |
| `Harness.Mission.Workspace` action `tear_down` | removes the worktree, daemon and database | the fragment's `tear_down` only records; the removal is the action `remove` | no caller outside the resource |

Replay reads both shapes: a dump line written before this change carries `args` as text, a fixture
carries it as text, and a row read after it is an object. The call-level journal, the intent record,
the call-level instruments and the context census decode either.

## The data move

The migration moves rows in place, in one transaction per table:

1. `tool_calls.seq` is backfilled with `row_number()` per run ordered by `recorded_at`, then the
   physical order, so every existing call has a place.
2. `args` is cast to `jsonb` where it is JSON. Text that is not a JSON object is kept under one
   key (`{"raw": <text>}`), never dropped.
3. `status` is `ok` for exit code 0 and `error` otherwise.
4. Rows with no `run_id` cannot satisfy the fragment's key. They are copied to
   `tool_calls_unattributed` and then removed from `tool_calls`; nothing is deleted outright.
5. Existing checkpoint memory records are read back into `checkpoints` rows by parsing the labelled
   claim text. The parse is lossy in one place (a list is cut at ten entries when it is rendered);
   the row records what the claim held, and the memory record is untouched.
6. Workspaces: `created_at` and `db_name` are renamed in place. `ready_at` and `torn_down_at` of an
   existing row stay empty: when it happened was never recorded, and an invented time would read as
   a fact.

The harness is not a deployed host: its only databases are development and bench databases. The
migration still runs against a populated one and has a test that does.

A rollback restores the old shapes, the unattributed rows included; the checkpoint rows are
dropped (the memory records they were read from are untouched).

## Numbering a call

`seq` is one past the run's last call. The calls of one model turn are written by separate jobs, so
`Harness.ToolCall.Journal.record/2` takes a transaction-scoped advisory lock keyed on the run, reads
the top number and inserts under it; the `unique_seq` identity stays as the backstop. A call with no
run (a direct call outside a governed run) is not journaled: it has no run to be numbered within.

## Objections as rows

`Harness.Loop.Objections` stays a pure set of gates. A new `Harness.Loop.Objections.record/3` writes
a decision that is a `:nudge` or a `:block` as an `Harness.Objection` row, keyed to the call it was
about. The tool dispatch records a refusal it makes itself (a path outside the mission's scope, a
timeout above a tool's ceiling) as a `:block`, and journals the call with `status: :refused`. No
gate in `Harness.Loop.Objections` is wired into the loop by this change: they were pure functions
before and are still; `record/3` is how a caller keeps what one decided. Heeding and
overriding are the fragment's actions; who may override a block is the harness's one rule, the
owner.

## What is not adopted

- The fragments' relationships (the harness resources reference each other by id, as before).
- Encryption of `args` and `result`. The harness has no erasure scope.
- A second place for the tool actions. They stay on `Harness.ToolCall`.

## Tests that decide it

- The existing replay and call-level journal tests stay green unchanged (they are the gate for
  column compatibility).
- A migration test builds the old shapes with rows in a scratch database, runs the move, reads the
  new ones, and rolls it back.
- `Objections.record/3` writes one row per nudge or block and none for an allow.
- A checkpoint written for a run has a row with its seven fields and the memory record next to it.
