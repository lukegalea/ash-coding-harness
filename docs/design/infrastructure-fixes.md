# Infrastructure fixes found by the bench draws

Three defects the benchmark draws exposed in the harness itself. The
measurements are from the draws and journals in `bench-v3-and-instruments.md`
and `2026-12-10-intent-plane.md`.

## Stalled model streams (stall retry in `GuardedReqLLM`)

In draw 11, 16 model streams never finished and the run only moved on when the
vendor's 300 s step lease expired (about 4,800 s of a 6,653 s wall). A census
of the journal (`scripts/model-call-census.sh`, 12,486 `model_calls` rows,
12-06 to 12-12; not `priv/bench/stall_census.exs`, which classifies one bench
invocation's calls) found: no completed call ever ran 5 minutes (the slowest
took 163 s; since 12-10 the slowest 62 s, p99 23 s); 37 calls never finished
and every one was followed by the same request 300.1–304.7 s later, which
finished in a median 1.8 s. The 47 completed calls over 60 s were all long
reasoning generations. `Harness.AI.GuardedReqLLM` now drains each attempt
itself; every attempt but the last carries a `total_timeout` of the stall
limit, a timed-out attempt closes its `model_calls` row `stalled`, and the
request is made again, up to three attempts. The default is 60 s for the
cloud provider (it trips 47 of 12,449 healthy calls, 0.38%, and 1 of 6,384
since 12-10; two limited attempts spend 120 s and leave the last 180 s of
the lease, more than the slowest call ever journaled) and none for the local
model. The retry sits inside one `stream_text/3`, before the tool loop has a
chunk, so a step is still journaled exactly once (tested against the real
stepper: one step, three `model_calls` rows). Replay estimate on draw 11: of
4,817 s waited on stalls, 3,857 s would not have been. In the weak-model
draws 42 calls hit the limit and were asked again (2.0%).

## The tamper check read a vendor worktree's `.gitignore` as hiding

`Harness.Mission.Checks.tampered/1` listed every untracked `.gitignore`
below the worktree. In a prepped bench worktree a vendored extension that is
its own `git worktree` carries one, so an *untouched* baseline read as tampered
and a mission arm's footprint criterion was `not_met`. The exemption is now
limited to the subtrees the harness's own setup fills; a `.gitignore` anywhere
an agent works, or a changed tracked one, is still the finding.

## A failure in `setup_all` was invisible

`Harness.Tools.TestReport` reported a run that dies in `setup_all` with no
cause and a tail of compiler warnings. It now carries a `setup_error` and
filters the warning noise from the tail.
