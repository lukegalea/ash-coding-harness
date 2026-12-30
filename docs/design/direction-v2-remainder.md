# Direction v2, the remainder: delegation, tool programs, durability

Status: three read-only surveys of this tree (2026-12-15), each with the
cheapest-first options and the questions only the owner can answer. Nothing
here is built. The load-bearing absences were re-checked in the tree by hand
(marked *verified*); the rest is the surveys' reading with its anchors, to be
re-read when a lane starts.

Recommended order: the durability items first (small, independent, each closes
a named crash window), delegation's script-level shape next (it also produces
the aggregation helper), tool programs last and census-first.

## Delegation: a mission that fans out sub-missions

### What exists

- The vendor's mission is flat: `criteria` + `criteria_lock`, four envelope
  meters, `write_scope`, approval over a digest (`vendor/ash_agent/lib/ash_agent/mission.ex`).
  No parent/child mission, no `parent_run_id` on a run (*verified*; the only
  run-level lineage is `correlation_id`/`traceparent`, neither accepted by
  `:start`). `blocked_on` is `:tools | :human | :budget | :limit | :review`
  (*verified*): no `:children`, and `needs_step` wakes a waiting run only on
  `:tools`/`:human` with no open invocation.
- Invocation lineage is the deepest parent/child the vendor has:
  `parent_invocation_id`, `rerun_of_id`, process ids, and the RFC 8693 `act`
  `delegation` map (*verified* `parent_invocation_id`); idempotency keys
  include the parent.
- Verdict aggregation exists and is host-agnostic:
  `AshAgent.Mission.Verdict.fold/1` orders `not_met > insufficient > review >
  met`, `attested` counting as `met` (*verified*).
- The harness side is single-run throughout: `Harness.Mission.DoneCondition`
  reads one run's workspace; a criteria subset is a different `criteria_lock`,
  so a new mission and a new approval; the envelope is per run with no
  roll-up; `Harness.Execution.Identity` gives runs only person principals; no
  tool starts a run. The one launcher hole not to copy:
  `Harness.Exemplar.Missions.start/3` bypasses `Harness.Execution.Runner` and
  so injects no project memory.
- Prior decisions to honour: `steering-while-busy.md` names fan-out as a
  prerequisite for "which run a submission targets"; `parked-runs.md` (any new
  waiting state must keep the post-commit wake and the sweep backstop);
  `run-invariants.md` (`:parked`, `:terminal_open` asserted for every full
  run, children included); `remote-execution-fencing.md` (`RunnerNode` is
  tool-execution fan-out, not mission fan-out).

### Options, cheapest first

**A. Script-level fan-out; the run plane untouched.** A driver defines and
approves N subset missions, starts N runs through `Runner.start` (one
workspace each), polls to settled states, folds the child verdicts with
`Verdict.fold/1` into a report. Zero vendor change; every child is
self-waking; invariants hold per child. *Risk:* no durable parent (the driver
is a process), no model-driven decomposition, no budget roll-up, lineage by
convention (`mission_key` prefix, `origin`) because `correlation_id` is not a
`start` argument.

**B. A sub-mission as a governed tool; no vendor change.** A host action
(`request_mission`: criteria subset, subject, envelope) with an effects
declaration, so the parent model calls it like any tool and the vendor wraps
it as an Invocation: digest, approval under the posture, lineage recorded.
The executor starts the child and the invocation settles through
`complete_external` when the child is final — the pattern
`Harness.ToolCall.Actions.complete_invocation` already uses. The parent waits
on `waiting:tools`, so `needs_step`, `Wake`, `WakeAfterCommit` and the
parked-runs machinery all work as they are. *Two real problems:* the lease
(`Harness.Execution.InvocationLease` derives minute-scale leases; a child
mission runs for tens of minutes, so the tool needs its own bound or
`:reconcile` declares it `outcome_unknown` mid-flight and re-attaches by
lineage through `Target.lookup/4`), and approval (the effect must not approve
a child goal as the owner: pre-declare the decomposition at parent-define
time, or each child lands `awaiting_approval`). *Risk:* a parent parked on
`outcome_unknown` if the lease and re-attach pair is wrong.

**C. First-class child runs (vendor and host).** `parent_run_id`,
`blocked_on: :children`, `needs_step` over child runs, a parent stage that
folds child verdicts, envelope roll-up, cancel/deadline cascade, the
`delegation` chain populated for children. The complete shape; the slowest,
and new waiting states are where this codebase has been bitten before.

Recommendation: A now (it yields the aggregation helper), B as the lane's
target because it reuses governance, lineage and approval the vendor already
models, C only if model-driven decomposition becomes a requirement.

### Open questions

**All seven decided 2026-12-15 — the owner adopted the recommendations as written** (the
table presented in session; wording below kept for the record):

1. ~~Who approves a child mission?~~ **Pre-approved decomposition at parent-define
   time**; a child's write scope is the parent's unchanged, so it can never exceed the
   approval. Landed: `Harness.Mission.Delegation.fanout/4`.
2. ~~One workspace per child, or shared?~~ **One per child** (the caller supplies each
   child's subject); shared only once the writer lease exists.
3. ~~Envelope?~~ **The parent bounds the sum by construction**: the children's meters are
   a partition of the parent's, in proportion to weights the decomposition declares
   (equal by default; amended 2026-12-17 after the first real run, below), the floor of
   each share to each child and the remainder to the first; the wall deadline is the
   parent's, children concurrent inside it.
4. ~~Repair semantics?~~ **Repair in the child** (the done-condition's loop), then one
   bounded respawn, then parent failure. Landed: `Delegation.respawn/3` / `settle/3` —
   a child whose run ended (`completed`/`failed`/`cancelled`) with `not_met` or
   `insufficient` is started once more on the same mission and workspace; a child
   parked (`waiting`, on a limit, a review or a person) is not respawned, since a
   respawn would spend a second copy of its envelope share and break the partition.
5. ~~Model-driven fan-out a requirement?~~ **No.** A now (landed), B as the target, C
   deferred.
6. ~~Steering interaction?~~ **Deferred**: fan-out stays person-less; submissions target
   the parent run.
7. ~~Sandboxing?~~ **Only model-initiated children, later** (`eval` first, graduate by
   evidence); approved decompositions run normal mode in their own workspaces.

## Tool programs: named, parameterized compositions invoked as one unit

### What exists

- Greenfield: no tool program in tree or docs (*verified*: zero mentions).
- Two precedents for the shape. `apply_edit` is one model-facing tool whose
  pure resolver `Harness.Edit.Route.pick/1` picks a mechanism, journaled once
  with `mechanism`/`normalized` and teaching errors, under the path ledger's
  per-file lock — composition of *edit mechanisms*. The command catalog
  (`Harness.Action.Catalog`: typed verbs, `kind: :observation | :effect`,
  `lane`, `idempotent`; the decide chain `fetch → normalize → validate →
  authorize → compose`, compose pure) composes *shell tokens into one
  command* and writes an intent row per call.
- One chokepoint for every tool: `Harness.ToolCall.Actions.dispatch/4`
  (lease ceiling, workspace, `Executor.execute/3`, the full result journaled
  and the model's view capped, the intent record, late completion).
- Loop integration a program must hit: `Harness.Loop.ToolClasses` derives the
  edit class from the effects `kind`, and every guard consumer reads that one
  list (`AgentRuntime.guard_options`, `RerunProgress`,
  `Memory.Checkpoint`, `Telemetry.Scorecard`) — a tool declared edit-class
  joins them all; the vendor's guards count by class and have a documented
  blind spot for a tool that writes files without being edit-class.
  `ResultShape.failed?/2` reads the `{"ok": false}` envelope; result handles
  resolve within the run only.
- Governance the vendor enforces already: unique `invocation_key`
  (`run:<run>:<step>:<call>`), `args_digest` over canonical JSON, per-action
  `approval: :four_eyes` in the effects DSL (unused here under
  `:small_team`), the claim/lease fence, `idempotent?` rows carrying the
  invocation key as the outside idempotency key, and the `:turn` invariant
  (at most one invocation per tool call of an assistant step).
- Admission doctrine: every model-facing addition earned its default by a
  pre-stated rule over a recorded draw (`2026-12-10-intent-plane.md`); the
  corpora table lives beside the journals on the host that ran the draws.

### Options, cheapest first

**1. Programs as catalog verbs (shell-declarable members only).** Members are
existing catalog verbs; `compose/2` expands them; `Harness.Action.Run`
loops the kit-shell discipline over them in one call. No new tool or
invocation shape; the whole decide chain already exists. *Risk:* members are
shell-only, so the valuable members (edit → format → test through the facade
and `kit_test`) are out of reach; the guards see one non-edit `run`, exactly
their blind spot; one lease must cover the chain.

**2. A first-class program tool (`tool :program, :kit_program`) over a pure
registry.** Members are model-facing tool names with argument templates;
`dispatch` expands and runs them through `Kit.execute/3` as `apply_edit` runs
its mechanisms, threading fresh digests, under the ledger lock per edited
file, one journal row per member under ONE invocation for the model's call,
one intent row at a new decision point. The effects declaration derives from
the members (`kind` = strongest member kind, `idempotent?` = conjunction).
*Risk:* a derived declaration can drift from its members (it needs the
`ToolClasses`-style pinning test); approval becomes per-program, so a program
could smuggle an effect a lone call would be refused — per-member authorize
at execution time is mandatory; member rows must not count as model calls
(the ratio's denominator was pinned as "every tool call the model makes").

**3. Census-first admission on top of 1 or 2.** Nothing hand-declared until a
replay census over recorded journals shows repeated, parameterizable
sequences with real support; then the catalog's rule (replay census → one
confirming draw → rule-first verdict), flag-gated until earned. *Risk:* the
census needs the journals, which live on the bench host — this host now holds
the rep 16 journals, so the census is runnable here for the first time.

Recommendation: 3 first (the census is now possible and costs no model
calls), then 2 if the census shows support for sequences that include the
edit facade, else 1.

**Census (2026-12-16, `priv/bench/census_programs.exs`, 305 runs / 12,983 calls from the
recorded bench journals on the host that drew them): no candidate.** The repeated
sequences are generic exploration — `read -> read` (support 247), `read -> shell` (225),
`shell -> read` (222), `grep -> read` (203)… whose argument values differ per run, so
there is no fixed intent to parameterize. The best edit-bearing sequence
(`edit -> shell -> shell`, support 32 of 305) resolves to heterogeneous one-off commands
(`git status`, `mix format …`, `git diff …`) — not one repeated composition. The facade's
immediate successor is a test in only 5 of 152 facade-bearing runs. Per decisions 4 and 5
the verdict is: nothing hand-declared, nothing drawn — the census reruns as the corpus
grows (the script is the instrument; this result is the baseline it must beat).

### Open questions

1. Member calls on the ONE program invocation, or their own invocation rows
   under `parent_invocation_id`? — **One invocation per program call** (the
   `:turn` invariant stands); members are journal entries, not governed calls.
2. One journal row per program, or per member? — **One per program**, member
   results step-tagged inside the payload; `tool_call_count` and the ratio's
   denominator keep counting model-facing calls only.
3. Catalog verbs (shell-only) or a tool-level program (full surface), or 1
   before 2? — **The census decides**: catalog verbs if the frequent sequences
   are shell-shaped, a tool-level program (`tool :program, :kit_program`) if
   they include the edit facade.
4. Hand-declared starter set, or strictly census-first? — **Strictly
   census-first**; the rep 16 journals on this host make it runnable at zero
   model cost.
5. The evidence bar, and does the default-ON flip require it? — **The catalog's
   rule, stated before the draw** (equal-or-better resolution, no cost axis
   worse than +10%, at least one ticket improves), and the same rule gates the
   flip.
6. Digests inside a program? — **Threaded forward; stale declaration digests
   refused**: a digest from before the program's own earlier member ran is
   stale by construction; Rebase stays cross-call.

### The ONT-237 read-only trial (2026-12-29, ash_agent `bf18e9e4`)

`harness/priv/bench/program_trial.exs` runs two fixed programs (no model) over
the harness's own tool surface — `glob`, `grep`, `read` dispatched through the
run loop's own `Harness.ToolCall.Actions.dispatch/4`, against a real submitted
run's workspace. The whole adapter is one module: `call_tool` maps to dispatch
and JSON-decodes the body, `gate/2` allows. Full results:

- **locate** (grep → project the hit paths) ran end to end: preflight ok, wall
  141 ms, one journaled call.
- **survey** (glob → map read over each file → filter on content → return the
  paths) ran end to end after three findings below: two reads + a filter,
  wall ~80 ms.
- **Typing is the adoption cost.** Without `:actions`, every harness tool is an
  unknown output (`unknown_outputs: ["grep"]`) and every tool counts as a
  **write** (`writes: ["grep"]`) — the preflight is maximally conservative. A
  real adoption declares each kit tool's backing action so programs type-check
  and the journal knows what is effectful.
- **The journal did not engage**: the replay pass re-ran every tool (the
  replay wall is just cache warmth). Either the vendor journal's tables are
  not migrated in the harness database or the option wiring is incomplete —
  resolved before any adoption, since resume-by-rerun is the durability story.
- **Compiler finding**: a `return` that dereferences a *tool* step's nested
  output fails with `Reactor.Error.Invalid.MissingResultError` on a synthetic
  step (`:s3`) when a `map` step precedes it — the same reference works with
  no intervening `map` (locate), and referencing the map's own output works
  (survey). Reproducer and shapes in the trial script; filed upstream.
- **One doc sharpness**: JSON literals in `inputs` are literals — a model that
  FEEL-quotes an input value (`"word": "\"defmodule\""`) filters against the
  quoted string and silently matches nothing. The program brief must say so.

The replacement decision stays open until the fresh census lands; the trial
says the seam is small (one Host module) but the typing and journal gaps are
the real work, not the adapter.

## Durability: what a crash can still lose

### What exists

- The run is rows and a trigger, not a process: one model call per step with
  no transaction open, journaled as it arrives under the fence; budget held
  under its own lock and released by the next lease of the same run after a
  crash (`vendor/ash_agent/lib/ash_agent/run/budget.ex`).
- Two clocks per tool call: the step lease (`Harness.Execution.StepLease`;
  local 30 min, cloud 300 s) and the invocation lease derived from the tool's
  own timeout (`Harness.Execution.InvocationLease`), the second because the
  vendor's flat 300 s declared live 20-minute shell calls `outcome_unknown`.
- The wake path: `Harness.Execution.WakeAfterCommit` (the post-commit wake
  that defeated Oban's lost wake-up on multi-call turns) and
  `Harness.Oban.SchedulerRescue` (scheduler jobs orphaned by a hard stop).
  Lifeline and the Pruner are wired; `ToolCeilingTest` derives Lifeline's
  3600 s window from the tools.
- Park and resume: `:tools`, `:budget` (`extend`), `:limit`, `:review`
  (`decide`); `Harness.Execution.DeadlineReaper` fails parked runs past
  deadline through `reap_deadline` (`waiting → failed`, from any `blocked_on`
  — *verified*); a call whose lease expired while in flight settles itself
  through `complete_external`.
- The chaos layer: five kill points (`after_model_chunk`,
  `after_record_step_before_enqueue`, `mid_execute`,
  `after_invocation_commit_before_wake`, `inside_scheduler_job`; *verified*),
  each proving a successor BEAM reaches a terminal state alone; measured
  recoveries 12.6 s, 28.7 s, 36.7 s; mutations of SchedulerRescue and Lifeline
  proven red. `Harness.RunInvariants` is the oracle.
- Replay classes: 20 read/search tools declare `idempotent?: true` (a crash
  requeues them); 14 do not (edits, writes, shell, tests, `ash_reload`), so a
  crash on those parks the invocation `outcome_unknown` for a person.
- A third provider fault is now re-asked where it happens: a reply finished
  `tool_calls` with no tool call in the stream (`GuardedReqLLM`), which before
  spent the run's repair budget and failed a run whose work was done.

### Uncovered windows

1. No kill point in the approval apply, the resolution request, or
   `complete_external`.
2. A killed long *non-repeatable* tool (a `kit_test`): untested; `SlowToolTest`
   covers a live long tool only.
3. Mission mid-flight: envelope meters, done-condition, `decide`/review.
4. A partially journaled turn (the kill is at the first chunk today).
5. `DeadlineReaper` liveness: a host GenServer nothing monitors; a dead reaper
   leaves parked runs unfailed past deadline with no invariant watching.
6. Split brain (two live BEAMs on one run): the fence is the defence; nothing
   drives it.
7. Sweep latency as a standing cost (0–60 s per sweep-only recovery): only
   `wake-census.sh` sees it.
8. Not re-run for this checkout: mutations of the `:recover`/`:step` triggers,
   the step lease and the fault hook; no recorded flake rate for the chaos
   lane.

### Options, cheapest first

- (a) Grow `Harness.Faults` into windows 1, 3 and 4 — the driver, oracle and
  child harness exist; each point is a hook and one test. Bound the growth:
  each child is a BEAM.
- (b) A reaper heartbeat (telemetry, or a cron-driven reap): makes window 5
  visible.
- (c) Re-audit the 14 undeclared tools for safe re-run classes (`run_tests`
  and `kit_diagnostics` write build artefacts only): each true declaration
  turns a person-park into an auto-requeue. `ash_reload` must stay undeclared.
- (d) Keep the `:wake_gap` engine tests and the wake census after every draw as
  the latency tripwire.
- (e) The upstream asks, per the recorded precedent (propose there, build
  nothing here until a person decides): per-call `lease_for`, and declared
  per-target idempotency keys.
- (f) A durable-workflow engine (the `ash_agent` issue is open): it would add
  durable timers, child workflows, replay-drift detection and deploy pinning.
  It solves none of the eight windows by itself, and duplicates what the
  invocation row already gives. The decision is the vendored package's.

Recommendation: (a), (b) and (c) now; (d) standing; (e) filed upstream as one
bundle; (f) unchanged.

### Open questions

1. ~~Should `reap_deadline` exempt a run parked on `:review`?~~ **Decided
   2026-12-15: yes** — landed (the reaper skips `waiting:review`; a person's
   slow review does not fail the run at the deadline).
2. ~~Are `run_tests` and `kit_diagnostics` safe to declare `idempotent?: true`?~~
   **Decided 2026-12-15 by audit: `kit_write` declared; everything else stays
   undeclared.** The audit (all 14, implementation-read) found exactly one
   re-runnable tool: `kit_write` is refused or converging on a same-args
   re-run — an existing file is overwritten only against a matching digest,
   a fresh create whose first attempt landed is refused `exists_read_first`,
   and the write is temp-file + rename. `kit_diagnostics` is the nearest
   miss: its own effect is `_build` alone, but a crash mid-call orphans the
   first compile for up to 15 minutes and the requeued second compile can
   poison the build cache — hold it until the executor reaps orphaned shell
   children or a build lock exists. Everything else repeats state a later
   call cannot regenerate (re-inserted symbols, second commits,
   `git clean -f` deletions, daemon purge windows).
3. ~~Should the kill-at-commit scenarios graduate from the gate-excluded
   `:chaos` tag to a nightly lane, with a recorded flake rate first?~~
   **Decided 2026-12-15: yes** — `.github/workflows/chaos.yml` runs
   `scripts/chaos.sh --repeat 3` nightly against Postgres and keeps each
   night's log as an artifact with the flake rate in the run summary. The
   gate stays per-PR; the lane's own history is the flake record. (First
   evidence of the flakiness the lane will quantify: 2026-12-15, the
   kill-at-commit suite ran 11/12 then 12/12 on the same tree, the one
   failure leaving no failure detail in the captured log.)
4. One upstream bundle for the two asks, or separate issues?

### First real-ticket fan-out (h11, two children, DeepSeek)

The driver (`scripts/fanout-ticket.sh`) first returned in under a minute with both children
"settled": `waiting` on `tools` is the engine mid-step, not a run parked on a person, and the
driver's process hosts the workers, so it killed them (`Fanout.settled?/2` now reads
`blocked_on`). With that fixed, and each workspace's base set to its one hidden-history
commit (the `main` base no longer exists there, so the footprint read "unknown"):

| child | criteria | outcome |
| --- | --- | --- |
| `suite-scope` | AC-suite, AC-scope | `completed`, both met (15 of 30 tool calls) |
| `answer-check` | AC-answer/AC-check | parked `waiting` on its tool-call limit at 30/30, no verdict (twice) |

Folded: `insufficient 1/2`. The split is the finding: both children need the whole fix in
their own workspace, so partitioning the criteria does not partition the work, and the
even meter split (30 each of the parent's 60) starves the child that carries the heavier
criteria while the other leaves half its share unspent. A weighted split, or children
sized by their criteria's cost, is the owner's call (decision 3 stands as written).

### Weighted split, h11 rerun

Weights are now declared with the decomposition (`Delegation.fanout/4` `:weights`, child key
to positive integer; the driver declares `answer-check` 2, `suite-scope` 1, so the parent's
60 tool calls divide 40/20). One run on the same ticket and model: both children parked on
their tool-call limit, `answer-check` at 40/40 (its workspace carried a fix and an added
test, no verdict yet) and `suite-scope` at 20/20, folded `insufficient 0/2`; the even-split
run before it had `suite-scope` complete at 15 of 30. So the child that finishes in 15–20
calls on one draw and the one that needs more than 40 on another are inside the model's
own variance (a single agent solved this ticket in 13 and in 29 calls), and a split of a
60-call parent cannot cover two children that each do the whole fix. The weights are
mechanism; the level is not settled: either the parent's declared envelope is sized for the
fan-out (n children, each a ticket's worth) or the criteria split must also split the work.

### Manufactured test: `c1-test-output-pair` (two independent parts, DeepSeek)

The corpus census found no ticket with a solo baseline under about 45% and two or more
write-disjoint parts, so one was made: `c1-test-output-pair` applies the `h3` and `h12` fixtures
together (two files in two modules, no shared interface) behind one prompt and one check that runs
both tickets' steps unchanged. Draws go through the mission driver (`scripts/fanout-ticket.sh
<ticket> solo`; `scripts/fanout-parts.sh` for the fan-out), so every arm has the same mission,
workspace, done-condition and model.

| arm | envelope | draws | solved | tool calls per draw | prompt tokens per draw |
| --- | --- | --- | --- | --- | --- |
| solo | 60 | 5 | 2/5 | 50, 50, 60\*, 60\*, 60\* | 1.5M, 1.6M, 2.0M\*, 2.1M\*, 2.7M\* |
| solo | 120 | 3 | 3/3 | 55, 55, 69 | 1.9M, 2.0M, 3.0M |
| parts fan-out (two children at 60 each, integrated check) | 2 x 60 | 3 | 3/3 | 106, 107, 89 | 3.0M, 3.7M, 2.4M |

\* parked on the tool-call limit with no verdict.

- The solo baseline at the ticket's own 60 is 40%, under the gate, and every failure is the
  envelope: a run that has done the work parks at call 60. At 120 the same model solves 3 of 3 in
  55 to 69 calls. So the baseline is a property of ticket and envelope together.
- The parts fan-out solved all three draws: each part runs as its own mission (its own fixture,
  prompt, check and 60-call envelope), the children's diffs apply cleanly to a third workspace
  carrying both defects, and the composite's check and the full suite (1,299 to 1,300 tests) pass
  there. One draw's `h3` child parked on its limit with no verdict of its own and the integrated
  tree still passed: the parent's verdict is the integrated check, not the fold of the children.
- Against a solo run given the same total envelope the fan-out is not better and costs more: about
  1.7x the tool calls (mean 101 against 60) and 1.3x the prompt tokens (mean 3.0M against 2.3M).
  What it buys is a per-agent envelope: each agent stays under 60 calls and its own context stays
  small. Wall time was not measured.
- Not tested: a hard ticket (neither arm failed on capability), a weaker model, and fan-out where
  the parts share files. Draws are few: 5, 3 and 3.

### Context census (is there a window to protect?)

`priv/bench/context_census.exs` reads the provider's own `input_tokens` from every journaled
run-loop model call (10,123 calls, 325 runs, all DeepSeek; local-model calls carry no usage). The
tool-traffic estimate used earlier (journal bytes / 4) was about 3x too low: it leaves out the
fixed prompt and tool schemas (7.3k tokens at call 1) and the model's own turns.

| | input tokens |
| --- | --- |
| per call | p50 35k, p90 90k, max 275k |
| per-run peak | p50 50k, p90 110k, max 275k |
| growth (runs of 40+ calls) | 7k at call 1, 25k at 10, 43k at 20, 60k at 30, 72k at 40 |
| runs peaking above | 32k: 82%, 64k: 33%, 100k: 12%, 128k: 8% |
| peak by outcome | met (121 runs) p50 62k; not met (6 runs) p50 175k, 101 calls |

- The declared windows are 262k to 1M tokens, so no run came near a hard window (the largest is
  about 26% of the 1M window). The case for protecting context is cost and focus, not capacity,
  unless a serve runs a much smaller window than its registry entry.
- What a call carries is mostly exploration: weighting each tool result by the calls it stays in
  context for, `read`/`grep`/`glob`/`ash_describe`/`memory_search` are 66% (edits 11%, other
  23%). Of the tokens `read` returned, 25% were in files later edited, 16% re-read a file not
  edited, and 59% were first reads of files never edited. These are upper bounds on what a
  digest could drop: orientation reads still inform the edit.
- The six unmet runs are long (101 calls at the median) and large, which confounds size with
  difficulty; nothing here shows context size causing a failure.

### Context replay (can a rule shrink the context without dropping what the run needs?)

`priv/bench/context_replay.exs` replays candidate rules over the same 325 runs: each `read`,
`grep` or `glob` result above 100 tokens (5,072 of them; tokens = bytes / 4) would be swapped
for a 100-token handle. A result is "needed" when the run later edits a file it showed or reads
that file again (an upper bound: a re-read of a different range counts). A needed result costs one
extra call, priced at that call's input plus the result. `cost_net` re-prices with the corpus's
94% cache-read share (cached = 0.1 of uncached) and charges a mid-prefix eviction the rewrite of
everything after it. Percentages are of all input tokens (cost for `cost_net`), all runs.

| rule | saved | net of recovery | cost_net | results dropped | needed later |
| --- | --- | --- | --- | --- | --- |
| oracle: drop exactly the never-needed results (not achievable) | 10.4% | 10.4% | 9.1% | 3,727 | 0 |
| result > 1k tokens, at arrival | 10.8% | 6.8% | 5.4% | 1,157 | 46% |
| result > 2k tokens, at arrival | 4.8% | 3.7% | 2.7% | 332 | 59% |
| result > 1k and context > 32k | 1.2% | 0.5% | 0.6% | 199 | 22% |
| result > 1k and context > 64k | 0.4% | 0.1% | 0.1% | 72 | 18% |
| age > 5 calls, file untouched | 10.0% | 3.9% | -31.7% | 3,323 | 15% |
| age > 10 calls, file untouched | 6.9% | 2.8% | -49.0% | 2,594 | 11% |
| age > 10, untouched, folded every 20 calls | 3.9% | 1.8% | -14.1% | 1,627 | 6% |

- **Ceiling.** Even a rule that knew the future saves about 9% of input cost. The 66% of carried
  result tokens that are exploration is mostly small results and reads whose file is edited or
  re-read, so there is little to drop.
- **Nothing saves tokens without dropping needed reads.** The size rules save the most and have
  the most misses (46% to 59% of what they drop is needed again, hitting 73% and 45% of
  runs); the context-gated rules miss less (18% to 22%, hitting 10% and 3% of runs) but drop
  few results and save at most 1.2%. The age rules miss least (6% to 15%).
- **Mid-prefix eviction loses money under prefix caching.** Replacing an old result changes the
  prompt from that point on, so everything after it is re-sent uncached: every age rule has a
  negative `cost_net` at the 0.1 cache ratio, even folded every 20 calls. They are positive
  only if the serve has no prefix cache (the "net of recovery" column).
- **What this leaves.** Only rules that act at arrival are cache-safe, and the best of them
  recovers about 5% of cost while forcing a re-fetch of nearly half of what it drops. This
  corpus (one cloud model, 94% cached input) does not justify a live policy or an exploration
  child on cost grounds. The case would need to come from solve rate (an exploration child
  that keeps a long run focused) or from a serve with no prefix cache or a small window; this
  replay measures neither.

### The 262k window (does a smaller window change the context decision?)

The earlier census was DeepSeek only (1M windows). Rep 17 gave the first usage data for the cloud
27B, whose window is 262,144 tokens (`context_census.exs`, 26 runs, 1,590 calls): input per call
p50 90k, p90 190k, max 262k; per-run peak p50 96k, p90 214k; 38% of runs peak above 128k and
3 of 26 above 235k (90% of the window). One run reached it: `f10`'s last call failed with the
provider's 400 at 262,145 tokens, after 175 calls.

- **Exploration eviction cannot protect the window.** `context_replay.exs` over the 27B runs
  alone: the oracle (drop exactly the results never needed again) lowers the largest peak only
  from 262k to 249k, and every rule leaves the same three runs above 235k. Rules that act only
  once the context passes 128k, 160k or 200k drop 2 to 55 results and save at most 1.3%, net
  negative after recovery.
- **What fills it is replayed reasoning.** `replayed_reasoning.exs` splits the messages sent
  at each run's peak call: in the four largest 27B runs (214k to 262k tokens), `thinking` parts of
  earlier assistant turns are 42% to 50% of the input (91k to 130k tokens), against 20k to 37k
  tokens of text parts (tool results and replies). The same split on DeepSeek's three largest runs
  is 53% to 63%. The vendored stepper replays earlier turns' reasoning and strips it only when the
  prompt fingerprint changed (`ash_agent` `run/stepper.ex`, `strip_reasoning`).
- **Decision.** An exploration child or digest stays unjustified on cost and on capacity. The
  lever for a small window is the replay of old reasoning. Dropping every earlier turn's
  reasoning on every call keeps the prefix stable (one cold call, then cache reads as before),
  but whether a model or provider needs earlier reasoning to keep a tool-call loop coherent is
  unverified here, and the stepper has no switch for it (the strip is conditioned on the
  fingerprint only). The host already has the hook for it (`c:AshAgent.Runtime.prepare_messages/2`), so no upstream
  change is needed: `HARNESS_REASONING_REPLAY=drop` (`config :harness, :reasoning_replay`) strips it on
  every call, off by default. The next step is a 27B A/B on the
  long tickets (`f10`, `f11`, `f5`) for solve rate and peak context. Until then the 27B is
  exposed to the window on long tickets; a run guard that stops or compacts at 90% of the window
  is the minimum.

**The A/B (rep 18, cloud 27B, `f10`/`f11`/`f5`, one interleaved pair each, `run_peaks.exs`).**
The option does what it is for and breaks something else.

| ticket | arm | model calls | peak input | end |
|---|---|---|---|---|
| f10 | keep | 143 | 231k | deadline |
| f10 | drop | 16 | 29k | `no_progress_reading` kill |
| f11 | keep | 147 | 259k | deadline |
| f11 | drop | 96 | 113k | deadline |
| f5 | keep | 106 | 220k | completed, check failed |
| f5 | drop | 71 | 37k | `no_progress_reading` kill |

- **Context:** with the replay dropped the input at call 60 is 32k to 72k, against 141k to 182k kept;
  no drop run came near the window (peak 113k at most). The three kept runs peaked at 220k to 259k.
- **Behaviour:** none of the six runs resolved, and two of the three drop runs were stopped by the
  `no_progress_reading` guard (reads with no edit), after 16 and 71 calls; no kept run was. The model
  without its earlier reasoning re-reads what it has already concluded about. One draw per arm cannot
  size that, but it is the direction a solve-rate loss would take, and the guard kills the run.
- **Decision:** `HARNESS_REASONING_REPLAY=drop` stays off and is not a default lever on its own. What
  is untested is a middle path that keeps the latest few turns' reasoning and drops the rest, or drops
  it only above a share of the window, which would leave the short runs untouched. A second rep of
  this pair adds little (two of three guard kills is already the finding); the middle path needs a
  keep-last-N option and its own pair.

**The middle path (rep 19, `keep:8`, `f10`/`f5`, one interleaved pair each).**

| ticket | arm | model calls | peak input | input at call 60 | end |
|---|---|---|---|---|---|
| f10 | keep all | 179 | 259k | 144k | deadline |
| f10 | `keep:8` | 203 | 187k | 67k | completed, check failed |
| f5 | `keep:8` | 115 | 121k | 56k | completed, check failed |
| f5 | keep all | 173 | 251k | 107k | wall cap |

- **The loop holds:** no `no_progress_reading` kill in either `keep:8` run (the full drop had two in three),
  and both finished on their own while both keep-all runs hit a cap. Peak input is 28% to 52% lower.
- **Solve rate is not shown:** all four runs failed their check, as every earlier 27B draw of these two
  tickets did bar one. A pair on tickets the 27B fails every time cannot show a regression or a gain.
- **Decision:** `keep:N` stays off by default. The gate for turning it on for the 27B is an interleaved
  pair on tickets the 27B solves some of the time (`f7`, `f9`, `f13`, `h3`, `h12`, which flipped between
  draws 15 and 17): if it resolves as often as keeping everything, it earns the 27B's registry default;
  if not, the window guard (stop or compact at 90%) is the answer instead.

**The gate pair (rep 20, `keep:8` against keep-all, the five tickets the 27B sometimes solves).**

| ticket | keep all | `keep:8` | calls (keep all / `keep:8`) | peak input (keep all / `keep:8`) |
|---|---|---|---|---|
| f13 | deadline | completed, check failed | 158 / 191 | 204k / 184k |
| f7 | resolved | resolved | 80 / 122 | 185k / 109k |
| f9 | check failed | resolved | 79 / 101 | 100k / 83k |
| h12 | resolved | resolved | 33 / 63 | 81k / 98k |
| h3 | resolved | check failed | 22 / 28 | 32k / 51k |

- **Solve rate:** 3 of 5 each (keep all: f7, h12, h3; `keep:8`: f7, f9, h12), with f9 and h3 swapping
  sides, which one draw per arm cannot tell from the 27B's own flip noise. No loop-guard kill in either arm.
- **Cost:** `keep:8` used more calls on every ticket, 505 against 372 in total (+36%), and its peak
  was lower only on the long runs (f7, f13, f9); on the short ones it was higher.
- **Decision:** `keep:N` does not earn the 27B's registry default: it ties on solve rate, costs a third
  more calls, and helps only the runs that were already long. It stays an opt-in for long tickets or
  small windows. What protects a long 27B run from the 262k window is the run guard that stops or
  compacts at 90% of the window, which the harness does not have yet.

**The window guard (built).** `Harness.AgentRuntime.prepare_messages/2` now checks the prompt against
90% of the window (`config :harness, :loop, window_guard: 0.9`; `false` turns it off). The package's
token estimate reads 1.26 to 1.3 times low against the provider's own count from 100k input up (400
recent 27B calls), so the guard scales it by 1.3. Past the line the call is made without part of the
conversation: all but the latest four turns' reasoning, then all of it; if it still does not fit the
run fails as `context_window` before the call, not on the provider's 400 after it. The journal is
untouched, so the cut holds call to call after the first (one cache break, at the line). Events:
`[:harness, :loop, :window_guard]` with `action` `:partly_stripped`, `:stripped` or `:failed`.


**Window guard, live check (rep 22).** `f10` on the 27B with `HARNESS_CONTEXT_WINDOW=120000`, so the guard
line sat near 108k input. Every earlier turn's reasoning was sent up to call 140 (139 parts, input 109k);
between calls 140 and 150 the input crossed the line and the guard cut it to 5 to 7 parts (input 59k),
and that held through call 180 (input 77k to 87k, never above the line again). The run ended on its own
(`completed`), so the last-resort `context_window` failure was exercised only by unit tests. The check
failed, as in every earlier `f10` draw; this says nothing about solve rate. The smaller window also lowers
the fold and nudge thresholds, so the run shows that the guard cuts and holds, not how a real 262k run
goes: the one unforced run (rep 21) peaked at 210k, under the line. The cache cost of the single cut is
unmeasured.

**The window is per model.** `Harness.AgentRuntime.context_window/0` takes `HARNESS_CONTEXT_WINDOW`
when set, else the active registry model's own window (`Harness.Model.Registry.context/1`, from the
catalogue), else 262144. The fold, the nudge and the guard all read it, so a 1M-token model is no longer
cut at the 27B's 236k.
