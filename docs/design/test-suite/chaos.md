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
| `KillMidMissionTest` | 1 | a mission run killed after its done-condition decided the verdict and before the terminal write relaunches and lands the verdict (`completed`, `met`, invariants intact) |
| `SlowToolTest` | 2 (no kill) | what `Oban.Lifeline` does to a tool call that is still running: a window above the tool leaves it alone, a window below it reruns the job and the second run is a no-op |

## The kill points (`Harness.Faults`)

A kill point is a code location, not a timer. `arm/2` attaches a telemetry handler to the event the location emits; the handler halts the VM on the `nth` arrival. Nothing is armed unless a child arms it; an unarmed point costs one `:telemetry` lookup. Four use events the engine already emits; `:after_invocation_commit_before_wake` is one line in `WakeAfterCommit.notify/1`, and `:after_model_chunk` is emitted by the stub model's stream.

| point | state it leaves | how the run gets out |
|---|---|---|
| `:after_model_chunk` | run `running`, lease held, nothing of the turn journaled | the lease expires, `:recover` re-queues, a new step calls the model again |
| `:after_record_step_before_enqueue` | the assistant message is committed with its counts, the transaction requesting the three invocations rolls back | lease expiry, then a new step re-requests the turn's tool calls |
| `:mid_execute` | three invocations `executing`, their `:execute` jobs `executing`, run `waiting` | lease expiry, `:reconcile` requeues the invocations, `Oban.Lifeline` frees the orphaned jobs |
| `:after_invocation_commit_before_wake` | every invocation final, run `waiting`, no `:step` job | the minutely `:step` sweep |
| `:inside_scheduler_job` | the trigger's scheduler job `executing`, no `:step` job | `SchedulerRescue` cancels the orphan, the next tick's sweep wakes the run |
| `:after_mission_verdict` | the done-condition decided the mission's verdict; the run is `running` on its lease and the terminal write is not committed | lease expiry, the `:step` sweep, the step re-evaluates the done-condition and writes the verdict |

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

`ToolCeilingTest` (gate) derives the 1810 from the tools themselves and requires `rescue_after` to be at least 1.5 x (ceiling + 300 s overhead) and 1.5 x the longest step lease, so a change to a tool cap or a registry stall limit fails the gate. It also requires `rescue_after` to be strictly above the largest invocation lease plus its margin (below).

If a live job is rescued anyway: Lifeline sets it `available` and the live worker is not told; a queue runs `:execute` a second time on the same invocation. Its claim takes an `executing` row over only when the lease has expired and the tool is repeatable (reads and searches: yes; `shell`, `run`, `test`, `diagnostics`: no, pinned by `AshAgentTest`), so the second run of a long tool is a no-op. `SlowToolTest` shows both sides with a real `test` call. Residual risk: a command that leaves a background child holding its output pipe can outlive its `timeout` past an hour; being non-repeatable, its rescue is a no-op, and the cost is a parked job until the deadline.

### The invocation lease follows the call

Lifeline is the second clock a tool call runs against. The first is the **invocation lease**: the vendor's claim takes a lease of 300 s and nothing renews it while the tool runs, and the minutely `:reconcile` sweep reads an `executing` row whose lease has passed as the work of a dead worker. A tool that may be repeated (a read, a search) is queued again; any other is marked `outcome_unknown` and waits for a person, whether or not its process is still working. `shell` and `run` may run for 1810 s and `test` for 960 s, so a live call that outlived five minutes was declared unknown while it ran, the run waited on a resolution nobody was there to give, and the call's own completion was refused by the lease fence when it arrived (the host's late-completion path closes the row afterwards only when the call ended cleanly). `Harness.Engine.InvocationLeaseTest` shows both halves on the real engine (its control is the expired-lease case; the vendor's 300 s lease is what the first test fails against).

There is no universal lease. `Harness.Execution.InvocationLease` is a change on the invocation's `:claim` that sets the lease from **that call**'s own tool and arguments (the vendor's `:execute` claims without a claim option, and its verifier requires the trigger to run it, so the host sets the lease where the claim writes it):

| the call | its lease |
|---|---|
| `shell`, `run` | the requested `timeout` (default 600 s), clamped to the tool's 1800 s ceiling, plus the 10 s of its `timeout -k`, plus the margin |
| `test`, `diagnostics`, `ash_edit` | the tool's own cap (900 s, 900 s, 900 s) plus its grace (60 s, 10 s, 30 s), plus the margin |
| every other tool | by its declared kind: `read`, `search` 120 s; `edit` 300 s (the path ledger's 120 s wait and a format check); anything else 300 s; plus the margin |

The margin is 60 s (`config :harness, Harness.Execution.InvocationLease, margin_ms:`): the claim, the workspace lookup before the tool starts and the journal commit after it. The largest lease is therefore 1870 s, well inside Lifeline's 3600 s.

A `timeout` above the tool's ceiling is **refused**, not clamped: the call returns a tool failure that says what the ceiling is (the tool's timeout is at most 1800 s), what to send instead (1800 s or less, or no `timeout` for the default of 600 s) and what to do when the work needs longer (split it into steps that each fit). The model may ask for any time up to the ceiling. The lease of a call that is refused is the ceiling's, because the claim comes before the dispatch.

`ToolCeilingTest` holds the table to the tools: the lease derived for each long tool must equal the seconds that tool really starts its `timeout` for, plus the margin; and `rescue_after` must stay strictly above `Harness.Execution.InvocationLease.max_lease_ms/0` plus the margin, so a longer tool or a longer margin fails the gate until Lifeline's window is derived again. A worker that dies mid-call now leaves its non-repeatable call unreconciled for the call's own bound instead of five minutes; that is the price of not declaring a live call unknown.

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
- A kill of a long tool call (a `mix test` dying with its BEAM): the scenario kills a `glob`, which is repeatable; `SlowToolTest` covers a live long call instead. The scenario time-travels the invocation leases (`expire_invocation_leases!`), so the per-call lease does not lengthen it.
- Found here, fixed in the vendored stepper (2026-12-14, counted with the ash_agent pin bump to `c883537`): a BEAM stopped after the model's answer was journaled and before the turn was counted left `step_count` and `tool_call_count` low, because the stepper wrote the message and the counts in separate transactions and recounted at the end of a turn. The stepper now writes the counts in the transaction that journals the turn and no longer recounts, so `:after_record_step_before_enqueue` asserts the clean shape (completed, counters equal to the journal) like every other point. With the earlier pin (`30e9862`) the scenario is red on exactly that assertion.
