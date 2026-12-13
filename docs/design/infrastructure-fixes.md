# Infrastructure fixes found by the bench draws

Three defects the benchmark draws exposed in the harness itself. The
measurements are from the draws and journals in `bench-v3-and-instruments.md`
and `2026-12-10-intent-plane.md`; exact journal counts and date windows are
left out on purpose, the findings are stated as orders of magnitude.

## Stalled model streams (stall retry in `GuardedReqLLM`)

In draw 11, 16 model streams never finished and the run only moved on when the
vendor's 300 s step lease expired (about 4,800 s of a 6,653 s wall). A census
of the model-call journal (`scripts/model-call-census.sh`, several thousand
`model_calls` rows; not `priv/bench/stall_census.exs`, which classifies one
bench invocation's calls) found: no completed call ever ran 5 minutes (the
slowest took under three minutes, and in the recent draws about a minute);
the few dozen calls that never finished were each followed by the same request
about 300 s later, which finished in a median of under two seconds. The
completed calls over 60 s were all long reasoning generations.
`Harness.AI.GuardedReqLLM` now drains each attempt itself; every attempt but
the last carries a `total_timeout` of the stall limit, a timed-out attempt
closes its `model_calls` row `stalled`, and the request is made again, up to
three attempts. The default is 60 s for the cloud provider (it trips well
under 1% of healthy calls, and about one in several thousand of the recent
ones; two limited attempts spend 120 s and leave the last 180 s of the lease,
more than the slowest call ever journaled) and none for the local model. The
retry sits inside one `stream_text/3`, before the tool loop has a chunk, so a
step is still journaled exactly once (tested against the real stepper: one
step, three `model_calls` rows). Replay estimate on draw 11: of 4,817 s waited
on stalls, 3,857 s would not have been. In the weak-model draws about 2% of
calls hit the limit and were asked again.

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
