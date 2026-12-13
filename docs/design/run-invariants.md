# Run invariants: what every full-run test must also hold

Status: built; asserted after every full-run test that registers its run.

## Why

A full-run test drives a run with a scripted model and real commits, and asserts
what its own scenario is about. The parked-run defect (`parked-runs.md`: every
invocation final, nothing enqueued to wake the run) is a state those scenario
asserts never look at, because the scenario ended at its own conclusion. A suite
that passes while a run is parked, holds the wrong lease or has a journal gap has
checked the scenario and not the run.

## The helper

`Harness.RunInvariants` (`test/support/run_invariants.exs`, loaded by
`test_helper.exs`). A test registers its run with `Harness.RunInvariants.track/1`,
which returns the run and registers an `on_exit` that calls `assert!/1` after the
test body, before the test's own cleanup. `violations/1` returns
`[{code, message}]`; it is what the helper's own test exercises. That test (8
cases) drives a real run with the scripted model and the real stepper and
executor, damages its rows by hand the way each historical defect damaged them,
and requires each damage to be named; counter-cases pin that a state that is
legitimately waiting is not reported.

The properties, by code, read from the database the way the production census
scripts read it:

- `:parked`: the run is `queued`, or `waiting` with every invocation final (the
  vendor's own `needs_step`), and no `:step` job for it is `available`,
  `scheduled`, `retryable` or `executing`. Only the minutely sweep would wake it.
  Oban's manual test mode never runs a job, so a job left `available` from before
  the invocations finished still counts; a test that wants the stricter reading
  consumes the job, as a worker would, before asserting (see
  `wake_after_commit_test.exs`).
- `:lease`: a `running` run has a lease, so something recovers it; a run that is
  not `running` holds none.
- `:lease_epoch`: a step was recorded, so the run was claimed at least once per
  model call.
- `:step_seq`: `runs.step_seq` equals the number of `agent_steps` rows and their
  `seq` is exactly `1..step_seq`: nothing lost, doubled or left a gap.
- `:step_count`, `:tool_call_count`: the counters equal what the journal holds
  (assistant steps, and tool calls requested by assistant steps), checked once the
  run is not `running`.
- `:turn`: every tool call of an assistant step has at most one invocation, at
  that step's `step_seq`, with the key `run:<run>:<step_seq>:<call id>`; and once
  the run has taken a later assistant step, one tool-result step per call of the
  turn sits between them.
- `:terminal_open`: a `completed` run has no open invocation.

## Where it is wired

The helper is tracked from the full-run tests that start a run (the guarded model
wrapper, NUL tool calls, sibling edits end to end, the wake-after-commit test, the
mission explainer and mission tests). `test_helper.exs` loads the helper and the
scripted model new full-run tests share.
