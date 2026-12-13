# Layer (d): fault injection with child BEAMs

Siblings: [`contracts.md`](contracts.md), [`lint.md`](lint.md), [`engine.md`](engine.md), [`properties.md`](properties.md), and [`../parked-runs.md`](../parked-runs.md) for the lost wake-up and dead sweep this layer drives. Kill a runner mid-run and show the run resumes to a terminal state. It is a *driver*: it puts the engine into states nothing else reaches and reads them with the run-invariants oracle (`Harness.RunInvariants`).

**Tagged `:chaos`. Never in the gate** (`test/test_helper.exs` excludes it; the gate's test count and time are unchanged).

## What

A child BEAM (`:peer`) boots the real application with the production Oban configuration (queues, minutely cron, the plugin list of `config/config.exs`) against a database that exists for one test and is dropped after it. A `Harness.Faults` kill point halts that BEAM (`:erlang.halt/2` without flushing: no `terminate/2`, no commit that was not already made) at a named code location. A second child boots on the same database and must carry the run to a terminal state **on its own**, through the lease, the `:recover` / `:execute` / `:reconcile` / `:step` sweeps and `SchedulerRescue`, with every `RunInvariants` property intact. The test nudges nothing, with two documented edits of the dead victim's database: its run's `:step` jobs are deleted (so a leftover job cannot decide whether the test has teeth), and for `:mid_execute` the killed invocations' leases are moved into the past (the vendor's invocation lease is a 300 s default with no host option; waiting it out adds five minutes before the part under test).

| module | tests | what it proves |
|---|---|---|
| `FaultsTest` | 6 (no database, no child) | each kill point fires at its own location, once, on the `nth` arrival, and nowhere else |
| `KillMidSchedulerTest` | 2 | a BEAM killed inside a cron-started scheduler job leaves rows the next BEAM cancels within the rescue bound, and every orphaned sweep runs again |
| `KillAtCommitTest` | 5, one per kill point of a 3-call tool turn | the run completes, the killed model call is journaled once, three invocations succeeded, the invariants hold, in bounded time |
| `SlowToolTest` | 2 (no kill) | what `Oban.Lifeline` does to a tool call that is still running: a window above the tool leaves it alone, a window below it reruns the job and the second run is a no-op |

## The kill points (`Harness.Faults`)

A kill point is a code location, not a timer. `arm/2` attaches a telemetry handler to the event the location emits; the handler halts the VM on the `nth` arrival. Nothing is armed unless a child arms it; an unarmed point costs one `:telemetry` lookup. Four use events the engine already emits; `:after_invocation_commit_before_wake` is one line in `WakeAfterCommit.notify/1`, and `:after_model_chunk` is emitted by the stub model's stream.

| point | state it leaves | how the run gets out |
|---|---|---|
| `:after_model_chunk` | run `running`, lease held, nothing of the turn journaled | the lease expires, `:recover` re-queues, a new step calls the model again |
| `:after_record_step_before_enqueue` | the assistant message is committed, the transaction recording the three invocations rolls back | lease expiry, then a new step |
| `:mid_execute` | three invocations `executing`, their `:execute` jobs `executing`, run `waiting` | lease expiry, `:reconcile` requeues the invocations, `Oban.Lifeline` frees the orphaned jobs |
| `:after_invocation_commit_before_wake` | every invocation final, run `waiting`, no `:step` job | the minutely `:step` sweep |
| `:inside_scheduler_job` | the trigger's scheduler job `executing`, no `:step` job | `SchedulerRescue` cancels the orphan, the next tick's sweep wakes the run |

Child timings are shortened (peer lease 3 s, `SchedulerRescue` 2 s, `Oban.Lifeline` 5 s, step lease 8 s); none changes what is tested. `KillMidSchedulerTest` gives its successors a Lifeline window of an hour instead: the orphans are already older than both windows when the successor leads, so a window inside the bound would race `SchedulerRescue` and `discard` the rows instead of cancelling them (the first run of this port saw exactly that, 2 of 2). In production the windows are minutes against an hour.

## The finding the suite made: a kill during a tool call parked the run

An `:execute` job a hard BEAM stop left `executing` is unique over its record (AshOban's workers are `unique: [period: :infinity, states: :incomplete]`), so no sweep could enqueue that tool call again and the run waited until its deadline. `Oban.Lifeline` puts such a job back to `available` (or `discarded` once its attempts are spent, which frees the key). It was not running: the old `config :harness, Oban, ...` block that named a lifeline and a pruner was a key nothing read. The block is deleted; `config/config.exs` now has `{Oban.Lifeline, rescue_after: {1, :hour}}` and `{Oban.Pruner, max_age: {7, :days}}` in the `:oban` plugin list the application reads.

### Why one hour

`Oban.Lifeline` judges by time alone: any job `executing` longer than `rescue_after` is rescued whether or not its process is alive. So the setting is a claim about the longest job the harness legitimately runs.

| job | longest | source |
|---|---|---|
| `shell` and `run` tools | 1810 s | the kit clamps the model's `timeout` to 1800 s and runs `timeout -k 10 <s>` |
| `test` tool | 960 s | `timeout -k 60 900` |
| edits | 120 s + ms | the path ledger's wait |
| MCP, daemon, memory | about 120 s | the client's `receive_timeout` |
| step | the step lease: 1800 s local, `max(300 s, 4 x limit + 30 s)` cloud | `Harness.Model.Stall` |

`ToolCeilingTest` (gate) derives the 1810 from the tools themselves and requires `rescue_after` to be at least 1.5 x (ceiling + 300 s overhead) and 1.5 x the longest step lease, so a change to a tool cap or a registry stall limit fails the gate.

If a live job is rescued anyway: Lifeline sets it `available` and the live worker is not told; a queue runs `:execute` a second time on the same invocation. Its claim takes an `executing` row over only when the lease has expired and the tool is repeatable (reads and searches: yes; `shell`, `run`, `test`, `diagnostics`: no, pinned by `AshAgentTest`), so the second run of a long tool is a no-op. `SlowToolTest` shows both sides with a real `test` call. Residual risk: a command that leaves a background child holding its output pipe can outlive its `timeout` past an hour; being non-repeatable, its rescue is a no-op, and the cost is a parked job until the deadline.

`Oban.Pruner` is there because `oban_jobs` takes thousands of rows a day from the minutely sweeps alone and nothing deleted one; 7 days keeps a `discarded` job readable for a post-mortem.

## How to run

```
scripts/chaos.sh                                   # the whole suite
scripts/chaos.sh --repeat 5 --only-tag point:mid_execute test/chaos/kill_at_commit_test.exs
cd harness && MIX_ENV=test mix test --only chaos   # the same without the script
```

It needs Postgres reachable as `Harness.Repo` is in the test environment (it creates and drops its own `harness_chaos_*` databases). Each child BEAM is about 150 MB; at most four run at once. Every wait is a telemetry event or a monitor with an upper bound computed from the configuration (lease + three cron ticks + two peer leases + 30 s); there is no retry and no sleep as a synchronisation, and a timeout prints the database, the child's log and the journal. The honest source of variance is the cron tick: a recovery that waits for a sweep takes 0 to 60 s more or less.

## Evidence in this checkout

- The whole suite, once: 14 of 15 passed; the failure was the race above, fixed by the Lifeline window. After the fix `KillMidSchedulerTest` passed (2 of 2; rescue in 0.9 s against a 24 s bound). The other modules were not re-run after that change, and none was repeated, so there is no flake rate for this checkout.
- Recoveries seen in the whole run: `:mid_execute` 12.6 s, `:after_invocation_commit_before_wake` 28.7 s, `:after_record_step_before_enqueue` 36.7 s.
- Mutations run here: `SchedulerRescue` removed from the plugin list turns both `KillMidSchedulerTest` tests red (rows still `executing` at the bound); `Oban.Lifeline` removed turns the `:mid_execute` scenario red (`{:timeout, :waiting}` after 224 s).
- Not re-run here: mutations of the `:recover` and `:step` cron triggers, of the step lease, and of the kill-point hook.

## What it does not catch

- A lost wake-up in a live system: the real-engine layer keeps the sweeps off for that.
- A stalled model stream without a crash: `:after_model_chunk` kills the whole BEAM, not just the stream.
- A database, network or clock fault; two live BEAMs contending for one run; a kill while a mission is mid-flight; the executor's `outcome_unknown` and approval paths; a longer run than the one 3-call turn.
- A kill of a long tool call (a `mix test` dying with its BEAM): the scenario kills a `glob`, which is repeatable; `SlowToolTest` covers a live long call instead.
- Known, not fixed: a BEAM stopped after the model's answer is journaled and before it is counted leaves `step_count` and `tool_call_count` low (the stepper writes the message and the counts in separate transactions). The `:after_record_step_before_enqueue` test asserts that defect and prints `CHAOS KNOWN_DEFECT ...` so it cannot be mistaken for health.
