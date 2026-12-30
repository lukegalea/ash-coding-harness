# Verdict primitives: what a check declares about the world it touches decides whether its verdict can be reused, replayed and mutated

A proposal. Nothing here is built. It proposes adopting the verification primitives of the
[Blood language](https://github.com/anomalyco/blood) (its README and its `pkg/verify` README) into this harness, on top of the declaration
ash_enterprise's effects extension already carries
([ADR 0057](https://github.com/lukegalea/ash_enterprise/blob/main/docs/adr/0057-actions-declare-their-effects.md))
and the execution contexts
([ADR 0080](https://github.com/lukegalea/ash_enterprise/blob/main/docs/adr/0080-what-if-is-a-scenario-on-the-simulation-twin.md)).
The declaration that names the resources and the failures is drafted as
[ADR 0101](https://github.com/lukegalea/ash_enterprise/blob/main/docs/adr/0101-actions-declare-the-resources-they-need-and-the-failures-they-raise.md)
(proposed); that ADR decides, and this note consumes it.

## The one design move

Blood is fast and safe for coding agents for one reason: a function declares the outside world it touches.

```blood
fn fetch_report(id: u64) needs { std.sys.Fs, std.sys.Clock } fails { NotFound, Io } -> Report
```

- `needs` names the outside resources the function reaches, from a closed set.
- `fails` names the errors it may raise.
- `provide` substitutes the world in a test (`provide { std.sys.Clock.Fixed } { … }`), so a test is deterministic
  without monkey-patching.
- A verdict is cacheable only because the declaration closed the input cone (Blood's `pkg/verify` README,
  "Allocation contract & caching": the verdict cache is keyed by the transitive cone digest and is defined only
  for `needs {}` tests). No declaration, no sound reuse.
- A surviving mutant (`pkg/verify` `break_gate`) names a guarantee nothing checked — a decorative test.

Everything below is that one move, carried into a harness whose units are missions and checks instead of
functions and tests.

## What the harness gains from a declared `needs`/`fails`

The harness's checks and missions would sit on the same declaration the effects extension already carries for
actions. With `needs:` (a closed set: clock, random, http, llm, fs, tasks) and `fails:` (exception modules) on the
effects declaration, each of these follows:

1. **Introspection shows the world.** `ash_agent_tools`' `describe_action/2` reports the declaration's
   `effects` — including `needs` and `fails` — so an agent reads what a target touches before it calls it, the way
   `blood map --sig` works. A `read_only?` action that needs `:fs` is a contradiction the compiler refuses.
2. **Counterexample records with replay tokens.** A failing property records property, seed, shrunk input,
   shrink steps, observed/expected, and a replay token; `mix harness.replay <token>` reproduces the failure and
   exits nonzero when it no longer reproduces. The record is evidence an agent can read and act on, not a log
   line.
3. **A mutant-criteria gate as the decorative-criterion detector.** Run the mission's acceptance criteria over
   every mutant of the code under test (not over the test suite). A mutant that satisfies every criterion
   survived — some criterion is decorative for that change class. Blood's `ReachTracker.expect` catches the
   vacuous pass; the mutant sweep catches the vacuous criterion.
4. **A provided-world simulation of a mission's checks.** With a scoped `provide` seam — a provider map keyed by
   the same needs vocabulary, process-scoped, never widening liveness — a mission's deterministic checks can run
   at a fixed clock (`as_of`) with a fixed random stream; an unmet need outside `:live` refuses with a typed
   `NotProvided` instead of touching the real resource. This is ADR 0080's "a stub the process declares, or a
   typed refusal", made uniform by the declaration.
5. **A check with no needs and declared inputs is cacheable in principle.** Its verdict depends on its declared
   inputs alone, so `(check_id, inputs_digest)` keys a reusable verdict — see below.

## Verdict cache: proposed, not built

The only sound route is a check that declares `needs: []` and `inputs: [paths]`, keyed by
`(check_id, inputs_digest)`. A heuristic warm re-test — reuse a verdict because the files look unchanged — was
tried and failed on held-out data (it missed non-`.ex` compile inputs and process-held state), and the idea was
shelved. So this note proposes the declared-only route and builds nothing: the mutant-criteria gate (3 above) is
the instrument that would measure whether a declaration is complete — mutate a declared input and the verdict
must change; mutate an undeclared path and it must not. Whether to build the cache is a separate decision.

## Related

- Blood: the repo README and the [`pkg/verify` README](https://github.com/anomalyco/blood/tree/main/pkg/verify) (model checking with `Model`/`Proof`/`Witness`,
  `verify.breaks` mutation gate, allocation contract and caching).
- [ADR 0057](https://github.com/lukegalea/ash_enterprise/blob/main/docs/adr/0057-actions-declare-their-effects.md):
  every exposed action declares its effects — the record `needs`/`fails` extend.

- [ADR 0080](https://github.com/lukegalea/ash_enterprise/blob/main/docs/adr/0080-what-if-is-a-scenario-on-the-simulation-twin.md):
  four execution contexts, set by machinery, never widened; outside `:live` a declared stub or a typed refusal —
  the seam `provide` plugs into.
- [ADR 0101](https://github.com/lukegalea/ash_enterprise/blob/main/docs/adr/0101-actions-declare-the-resources-they-need-and-the-failures-they-raise.md):
  the declaration itself — proposed; its acceptance gates the engines above.

## Provided worlds: the spike's answer

The question this note left open: do the harness's mission checks run through `AshAgent.Invocation` (so a
scoped `provide` reaches them), or directly through `System.cmd` in the worktree (so it does not)?
Answered by reading `harness/lib/harness/mission/checks.ex` and
`harness/lib/harness/mission/done_condition.ex`: **the checks run directly** — `Checks.run/2` executes its
check scripts with `System.cmd("/bin/sh", ["-c", …])` in the worktree, and the done-condition calls
`Checks.run/2` — no invocation seam anywhere in the path. Outcome **(B)**:

- `Provide.with/2` in `ash_agent` would NOT reach mission checks. A deterministic simulation of a mission's
  checks at a fixed clock (`Harness.Mission.Simulate.run(mission, as_of: dt)`) is not a small wrapper; it
  needs the checks to run somewhere the clock is a declared need.
- The prerequisite for any simulation or cache here is a **`Harness.Mission.Checks` declaration**: each
  check declares `needs: []` (a shell check touches no provider outside the worktree) and
  `inputs: [paths]` (the worktree files its verdict reads). Only then is the check's verdict a function of
  declared inputs — simulatable, and cacheable by `(check_id, inputs_digest)` in principle.
- Built in this wave: nothing further. The declaration is the next move when the mission arm adopts it.

## Status

Proposed. The first engine, if the ADR is accepted, is the counterexample record; the introspection surface and
the pin move follow it; the verdict cache waits on a decision.
