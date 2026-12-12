# Compaction seam: where the writer runs, and where the summary lives

Status: decision note for `compaction-summary.md`'s open questions 1 and 2
(with answers to 3–7 where the tree settles them). Designs propose; a person
decides. This note decides the seam; the writer itself is still slice three,
flag off.

## What the tree fixes (read, not assumed)

* **The conversation is two vendor tables.** `AshAgent.Run.Journal.messages/2`
  reconstructs the ReqLLM conversation from `runs.input` plus the
  `agent_steps` rows (seq, role, parts, tool_calls, prompt_fingerprint) —
  append-only by construction: every message the model or a tool produced
  lands as a step row.
* **Step rows are written only by the vendor's fenced path.** `record_step`
  is the stepper's internal, CAS-guarded on `lease_epoch` + `step_seq`
  (`stepper.ex:840`, `:975`). There is no host affordance that appends a row;
  a host insert would race the ToolLoop's own step writes and consume a
  `step_seq`.
* **`prepare_messages/2` sees the exact conversation** the model is about to
  get (the stepper calls it after journal reconstruction, `:374`, `:406`) —
  and a callback that raises, or returns a non-conversation, **fails the run
  permanently** (`prepare_messages_raised`, `:418`). The vendor does not
  require purity; it requires never-raising and a valid shape.
* **`around_step/2` wraps the whole claimed step** — after it, the step has
  already loaded its own conversation; before it, there is nothing to plan
  over that the step would then use.
* **The transport is overridable by module** (`Harness.AgentRuntime.req_llm/0`,
  the mission route tests script the model through it), and
  `Harness.AI.GuardedReqLLM` journals every call and accepts per-call
  watchdog overrides (`#12`, `#13`).

## The options, against that tree

**(a) The writer in `around_step`, ahead of the completion hook.** The step
has not loaded its conversation yet, so there is nothing to plan over; and
even with a plan, there is no way to hand the summary to the step — the
journal is the vendor's fenced write. **Fails.**

**(b) The writer in `prepare_messages`, projection returned, summary recorded
on the host side.** `prepare_messages` is the only point that sees the exact
conversation and controls what the model gets; the vendor tolerates
side effects there as long as the callback never raises; the design's replay
invariant needs the summary *recorded somewhere* and *read back*, not
specifically *in the vendor's conversation tables*. **Works — decided.**

**(c) A vendor seam beside `AshAgent.Loop`** (an upstream suggestion: a host
callback whose returned summary the vendor appends as a fenced step row).
Unnecessary for slice three, and an upstream ask that cannot land on this
programme's clock. Recorded as a possible later simplification; **not
needed.**

## The decision

**The writer runs in `Harness.AgentRuntime.prepare_messages/2`, and the
summary lives in a host compaction record — not in the vendor conversation
tables.** This is a deliberate delta from the design doc, which assumed the
summary joins the vendor record; the tree has no host-affordable append
there. Every invariant the design actually protects survives:

* **Written once.** The accepted summary text is stored in a host table
  (`harness_loop_compactions`: run id, boundary, covered count, watermark
  tokens, span digest, summary message) before it is ever projected again.
* **Read back, never re-derived.** On every later call — replay included —
  `prepare_messages` materialises the stored summary into the in-memory
  conversation (`project/1`'s view), re-plans from there, and on a digest
  match projects without any model call. The first summarisation is the only
  summarisation call; re-execution is a lookup.
* **Append-only, and the covered text stays recoverable.** The vendor record
  is never mutated: the covered block stays in `agent_steps`, byte-exact.
  The summary is never the only copy of anything.
* **A crash cannot change what a replayed run does.** `plan/2` stays pure;
  the writer is the only impurity, and its outcome is committed before it is
  ever used. A crash between summarising and committing costs one repeated
  model call on the next pass — the same text-shape, a fresh roll of the
  model, and the digest binds whatever is committed.
* **Loud on drift.** A covered block whose digest no longer matches the
  stored summary raises — the same failure `project/1` already raises. A
  lost host table costs a re-summarisation, never a silent lie.

### The sequencing inside `prepare_messages`

1. Journal messages arrive (the stepper's reconstruction).
2. If a compaction row exists for this run: materialise the stored summary
   message into the conversation (digest-verified), so `plan/2` sees the
   watermark and spans from after the boundary — the second wave can fire.
3. `plan/2` (flag-gated, log-only today). On `{:ok, plan}` **and the writer
   enabled**: one summarisation call through the same overridable transport
   under the `:compaction` caller label, with short watchdogs
   (`total_timeout` ~120s, `stream_idle_timeout` ~60s — per-call overrides,
   a compaction must never spend the run's watchdogs), validated by
   `validate_summary/1`.
4. Accepted: commit the host row, return the projection
   (`[system, summary, tail]`). Refused, raised, or timed out: **return the
   conversation unchanged** — fold still holds the window, and the plan
   re-fires next pass after regrowth. `rescue` everything: a raise here is a
   permanent run failure in the vendor, and a compaction problem must never
   be one.

### Answers to the design's remaining open questions

* **(3) Prompt-cache economics.** One full-prefix invalidation per
  compaction, measured on the bench during stage three; the log-only
  telemetry already collects the trigger rate that sizes the cost.
* **(4) Budget accounting.** The writer's call journals a `Harness.ModelCall`
  row (caller `:compaction`) but does not move `runs.budget_spent` — that
  counter belongs to the ToolLoop. Accepted for slice three (the cap bounds
  a compaction to ~1k output tokens, and compactions are rare); revisited if
  bench evidence shows the spend matters.
* **(5) Guards see the summarised view.** Yes — the projection returns
  before `AshAgent.Loop.prepare` folds and guards, so guard statistics
  (repeat reads, stalls) read the projected tail. That is the design's
  preferred ordering; bench evidence can revisit.
* **(6) Scripted models.** The writer routes through the same overridable
  transport the mission tests already script, under the `:compaction` label —
  a test double answers it deterministically and the suite stays hermetic.
* **(7) Small windows.** `keep_turns`/`keep_chars`/`min_span` stay absolute
  options; a window floor is refused today by `min_span` and the empty-keep
  cases. Revisit only if a real run's window makes the keep window overlap
  the span.

## What slice three then is

Small and concrete, behind `compaction: [enabled: true, writer: true]` (the
writer has its own flag under the stage-two observer's):

1. The host compaction table + its migration (digest, boundary, watermark,
   summary message, `band`-style versioning not needed — the digest is the
   identity).
2. The writer in `prepare_messages` per the sequencing above, routed through
   the overridable transport with per-call watchdogs.
3. Tests: the replay lookup makes no second model call; a refused summary
   leaves the conversation byte-identical; a drifted covered block raises
   loudly; the recursion guard (`:compaction` never re-enters `plan/2`);
   callers' suites stay green with the flag off.
4. Bench on one lane (scripted model), then the default-on decision cites
   measured trigger rates from the log-only telemetry — a person flips it,
   per the ladder.

### Status

Built, behind its own flag (`loop -> compaction -> writer: true`; the
observer's `enabled` flag gates the log-only stage independently):

* the record table (`harness_loop_compactions`): append-only rows keyed by run
  id and boundary, digest-bound, so a replayed step reads the summary that
  fits its own conversation length;
* the writer (`Harness.Loop.CompactionWriter`) wired into
  `AgentRuntime.prepare_messages/2`, routed through the overridable transport
  under the `:compaction` label with its own 120 s / 60 s watchdogs;
* tests: the replay lookup makes no second model call, a refused summary
  leaves the conversation byte-identical, a drifted covered block raises, and
  the writer is inert with the flag off.
* the observer's sink: the bench driver enables the log-only observer
  (`HARNESS_COMPACTION_OBSERVE=1`) and appends every would-trigger to a JSONL
  (`HARNESS_COMPACTION_EVENTS=<path>`) with its stamp, boundary, span size and
  watermark, so the default-on decision can cite measured trigger rates.
* **the trigger census** (`priv/bench/compaction_census.exs`): replaying the
  236 recorded bench runs through the pure planner gives **18/236 (7.6%)
  would fire at 128k, 42/236 (17.8%) at 64k, 72/236 (30.5%) at 32k**, with
  fired spans of 36k-231k tokens. The fired runs are the long ones (140-208
  journal messages). The census also found that the planner crashed on the
  tool-call shape real journals carry (OpenAI's nested `function` map with a
  JSON `arguments` string): before that fix the observer was silently dead on
  every real conversation with a tool call. Fixed, with a regression test.

The rollout's last step — enabling the writer on one lane, then by default —
still needs a person and the bench's measured trigger rates from the log-only
telemetry.
