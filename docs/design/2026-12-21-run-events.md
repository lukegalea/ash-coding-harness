# Run events: what a run does is published as it happens, on named topics

Status: built in this change (H1.2). Adds one direct dependency, `phoenix_pubsub`, which is already
in `mix.lock` (it comes in under `phoenix`), so the dependency tree does not grow.

## What was observed

Nothing in the harness says what a run is doing. A run's progress is rows (`runs`, `steps`,
`tool_calls`, and since the execution-fragments change `objections` and `checkpoints`), and the
only message sent after a write is `Harness.Execution.WakeAfterCommit`, which wakes a run's own step
job. A tool that wants to follow a run (a terminal, a board, a test that waits for a call) polls the
tables. Polling a hot journal (16 execute workers) is wasteful and always a step behind.

## The dependency

Two ways to publish in-process:

| | `phoenix_pubsub` | `Registry` with duplicate keys |
|---|---|---|
| Subscribe and broadcast by topic string | built in | written here (a dispatch function, a pattern for prefixes) |
| One node | yes (local adapter, itself a `Registry`) | yes |
| More than one node | a cluster adapter, no change to callers | not without more code |
| Already in the tree | yes, under `phoenix` | part of OTP |
| Cost of an unused topic | none | none |

`phoenix_pubsub` is chosen: the subscribe/broadcast API is the one every Elixir process that reads
a run's events will already know, the local adapter is the same `Registry` underneath, and the day
a second node follows runs it is a configuration change. It is declared as a direct dependency
(`{:phoenix_pubsub, "~> 2.1"}`) and started in the application's supervision tree as
`Harness.PubSub`.

## The scheme

Topics are strings, `harness:` first, then the kind of thing, then its id.

| Topic | Carries | Published when |
|---|---|---|
| `harness:runs` | `run` events of every run | a run's status changes |
| `harness:run:<run_id>` | every event of one run | see below |
| `harness:mission:<mission_id>` | `run` and `step` events of the runs of one mission | the run has a mission |
| `harness:workspace:<workspace_id>` | `workspace` events and the `tool_call`, `objection` and `checkpoint` events that name it | the row names a workspace |

Event kinds, each a `%Harness.Events.Event{}`:

| Kind | Source | Data (small facts only) |
|---|---|---|
| `run` | the run's status changed | `status`, `previous`, `step_count` |
| `step` | a step was recorded | `step_seq`, `step_count`, `tool_call_count` |
| `tool_call` | a journal row was written | `seq`, `tool`, `status`, `exit_code`, `duration_ms`, `paths` |
| `objection` | an objection was raised or resolved | `id`, `gate`, `severity`, `status`, `path` |
| `checkpoint` | a checkpoint was written | `seq`, `kind` |
| `workspace` | a workspace changed status | `status`, `path` |

An event holds ids and small facts, never a tool's arguments or result: those are `sensitive?` on
the row, and a subscriber that wants them reads the row by id (`tool_call.id`). Every event carries
`id` (the row), `run_id`, `at` and, where the row names them, `mission_id` and `workspace_id`.

A mission and a workspace topic carry only what the row itself names. A journal row names its run
and workspace, not its mission; looking the mission up for every call would put a read in the hot
path, so `harness:mission:<id>` carries the run's own events and a board that wants calls
subscribes to the run.

## Delivery

- **After commit.** The publisher is an `Ash.Notifier`; Ash holds an action's notifications until
  the outermost transaction has committed, so an event is never sent for a write that rolled back.
- **At most once, not durable.** A subscriber that was not there, or whose mailbox was lost with the
  process, misses the event. The rows are the record: a subscriber that joins late reads them (the
  journal and checkpoints are numbered per run, so "everything after `seq` n" is a query) and then
  follows the topic.
- **Boundaries only.** A run's status change, a recorded step and a written call are published.
  Model-call spans, a step's lease renewals, claims and every token are not: that is a hot loop,
  and a board needs the boundaries.
- A write made inside a caller's own transaction publishes nothing (Ash holds its notifications and,
  with no outer action to hand them to, drops them). The journal writes its row in a transaction of
  its own (it numbers the call under a lock) and sends the notification after that commits, so a
  call journaled by a governed run is published; one journaled inside someone else's transaction is not.
- A publishing failure never fails the write it follows (`Harness.Events.broadcast/2` rescues and
  logs at debug).

## Where the scheme is documented

Here. The scheme names the harness's own resources (a run, a step, a mission) and its journal; the
`ash_agent` package has no notifier and no resource of its own to publish from, so a scheme written
there would describe a host. When a second host publishes the same topics the scheme moves up to
the package's usage rules, with this note as its source.

## What is not adopted

- A subscriber API beyond `Harness.Events.subscribe/1` and the topic functions.
- Per-token or per-model-call events.
- Replay of missed events from the bus.

## Tests that decide it

- A call journaled for a run reaches a subscriber to the run, with its `seq` and no arguments or result.
- A run's first row and status change reach `harness:runs`, the run's topic and its mission's
  topic; a run taking a turn publishes a `step` with the counts, and the turn that ends it a `run`
  event as well.
- A write inside a transaction that rolls back publishes nothing.
- A workspace's lifecycle steps are published to the run that has it.
- An objection raised for a call is published, and so is its resolution.
- A subscriber to another run receives none of it.
