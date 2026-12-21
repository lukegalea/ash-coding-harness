# Run readings and evidence: gathered once in the package, kept as rows

Status: built in this change (H1.6). Moves the `ash_agent` pin to the head that carries
`AshAgent.Run.Readings`, `AshAgent.Evidence` and `AshAgent.Span` (see `vendor/PINS.md`). Adds no
dependency.

## What was observed

Three things in the harness are held in a shape a reader cannot use, or are written twice.

| Concept | Harness before | After |
|---|---|---|
| How a run is doing | nothing: `AshAgent.Run.Reading` is a pure function over facts, and no module in the harness gathers the facts | `Harness.Execution.RunReadings`, a thin caller of the package's gatherer |
| What a run was decided on | a `mission.evidence` span on the run's trace: the checks, the tree and a run id inside a map | one `Harness.Execution.Evidence` row for each time the done-condition gathered it |
| The span store | `Harness.Telemetry.Span`, with its own attributes and actions, marked `# GAP` for a package fragment | `Harness.Telemetry.Span` carries `AshAgent.Span` and keeps only its table and indexes |

### Why a gatherer in the package, not in the harness

Another application that runs the same `AshAgent.Run`, `AshAgent.Step` and `AshAgent.Invocation`
fragments already gathers these facts for its own readers: the run, its tree by `root_run_id`, the
last turn of each journal, the calls, and what a person decided that a call waits on. Writing a second
copy here would be the drift a second named user is the reason to prevent, so the gatherer moves up
(`AshAgent.Run.Readings`) and both callers are thin. Nothing in it is specific to an application: it
takes the three resources, an actor and a tenant, and four things that differ between hosts.

| Option | What it is for | The harness |
|---|---|---|
| `:fields` | what the base resource calls its created and last-written timestamps and the owner of a call | `created_on`, `modified_on`; no owner (one owner, calls are read by their grant) |
| `:tasks` | a call that waits on a task a person settles | none: an approval is decided in place (`Harness.Execution.ApprovalAuthority`) |
| `:limits` | seconds before a due step or a lapsed lease is a stall | the defaults; the sweeps are every minute, as in the package's own guidance |
| `:person`, `:child` | the `effect_system` of a call handed on to a person or to a child run | the defaults |

The harness's run carries `AshAgent.Delegation` (the four roles delegate through it), so a reading
follows a run's tree by `root_run_id`: a child is read beside its parent, a pause above reaches it,
and a parent that waits on a stalled child names it. A host whose run does not carry the fragment is
read run by run, and the gatherer says nothing about a tree it cannot see.

### Timestamps

`AshAgent.Run`, `AshAgent.Step` and `AshAgent.Invocation` leave their timestamps to the host's base.
The harness has no base, and its three resources have none. The gatherer needs when a run was
created and last written, so the three resources gain `created_on` and `modified_on`
(`create_timestamp` and `update_timestamp`). Existing rows get the migration's time; a reading of an
old run says it was last written then, which is the most it can say.

### Evidence as a row

The done-condition runs a mission's checks in the run's worktree and stamps what it knows about where
they ran. Until now the only record was a `mission.evidence` span on the run's trace: its `attributes`
held the run id, the tree and the checks. A surface that shows a cell for a criterion has to point
at something. A span is addressable by an id the trace store assigns and found by `trace_id` and a
name; it is telemetry, and a retention rule for traces would remove what a verdict rests on.

`AshAgent.Evidence` is the row: `run_id`, `mission_id`, `checks`, `tree`, `recorded_at`. It is
append-only. A run decided again writes another row, and the newest is the one it was decided on
(`latest_for_run`); the earlier ones stay. `tree` is nil when the worktree had an uncommitted change,
as before: a check over code no tree names is shown as read and never attested to a revision.

What changes in the harness:

- `Harness.Mission.Evidence.record/3` writes a row, and no longer a span. The span carried nothing the
  row does not; keeping both would give two records of one fact.
- `Harness.Mission.Evidence.decided_runs/2` and `Harness.Mission.Explainer` read rows. The
  explainer's `evidence` entries are `AshProvenance.EntityRef` with resource `"mission_evidence"`
  and the row's id, so a reader can follow a verdict to the row it rests on.
- A data move copies each existing `mission.evidence` span into a row, with its recorded time. The
  spans are left where they are.

### The span store

`AshAgent.Span` is the store alone: the attributes, `record` and `for_trace`. The capture (the one
handler over model calls, run steps, Ash actions and Reactor, and the batch writer) stays in the
harness: it has one user, and nothing outside it needs it. The `# GAP` marker on the store goes; the
markers on the capture stay, with the reason reworded.

## The data move

One migration, in one transaction:

1. `evidence` is created (generated from the resource).
2. Every row of `telemetry_spans` named `mission.evidence` becomes an `evidence` row: `run_id` and
   `checks` and `tree` from `attributes`, `recorded_at` from `end_us`, `mission_id` from the run.
   A span whose `run_id` is not a run is skipped and counted in the migration's log line.
3. `created_on` and `modified_on` are added to `runs`, `steps` and `invocations` with the
   migration's time as the default for existing rows.

Nothing is deleted. The migration is reversible by dropping the table and the columns; the spans it
read are untouched.

## What is not adopted

- A decided-at instant from a task: the harness has no task a person settles.
- Moving the capture into the package: one user.
- Deleting the old spans.

## Tests that decide it

Package (`AshAgent.Run.Readings`, `AshAgent.Evidence`, `AshAgent.Span`):

- A run that took a turn lately, one whose lease lapsed, and one with limits given each read as the
  recorded facts say.
- A reader with no right to a run has no entry; one with no right to its calls reads it `:not_known`,
  unless the calls were made for them.
- A child is read beside its parent; a pause above reaches it; a parent that waits on a stalled child
  names it.
- A call's decided instant comes from the task relationship the host names, and only then.
- The number of queries is the same for one run and for five.
- Evidence: a run decided again keeps both rows and the newest is the latest; no update or destroy.

Harness:

- `RunReadings.read/2` reads a harness run as the owner: a finished run reads as it ended, a running run whose
  lease lapsed reads as stalled, a child is read beside its parent, and a reader who is not the owner is refused.
- Recording evidence writes one row for the run, with its mission, its stamped checks and its tree
  (nil over a dirty worktree), and no span.
- `decided_runs/2` finds a run decided on a row, and the explainer's evidence entry names the row.
- After the data move, a span written by the old recorder reads back through `decided_runs/2`.
- The span store still records and reads a trace in order.
