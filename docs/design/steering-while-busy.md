# Steering a busy session

Design source: hiness (hex `hiness`, Parlant, MIT) — its per-submission `when_busy` policy
(`follow_up | steer | reject`). Hiness is a design source only: nothing here vendors it, links it,
or copies its code. This document proposes; a person decides.

## Problem

A conversation with a coding agent is not fire-and-forget. While a turn executes — a model call
streaming, a tool call running, a test suite grinding — the person watching it often learns something
the turn does not know: the branch is wrong, the criterion changed, "stop using that helper, use the
one in `lib/foo`". Today that knowledge can only be spent before the turn starts or after it ends.
If it arrives mid-turn there is nowhere to put it: it is either lost or it waits, and in both cases
the executing turn does work the person already knows is wasted.

The design question is exactly hiness's: when input arrives while the session is busy, does it queue
for later, join the running turn, or get refused? A session surface needs one explicit, per-submission
answer, with a sane default, instead of an accident of whatever the transport happens to do.

This design stays at the client-session seam. The run plane — durable steps, governed invocations,
approvals, verdicts — is unaffected: steering changes what the session sends and when, never what the
run records about its effects.

## Current behaviour (anchors)

Paths under `harness/` and `vendor/` are repo-relative to the coding-harness tree; paths under
`lib/h/…` are hiness source, read for design only.

**There is no client-session surface in this tree today.** Grepping `harness/lib`, `harness/config`
and `harness/mix.exs` for `acp`, `AgentClientProtocol` or a session host returns nothing, and the word
"session" does not appear anywhere in `vendor/ash_agent/lib`. Turns are driven by the mission plane
(`harness/lib/harness/mission/` — catalogue, journeys, checks) and by run starts; a person's text
enters a run at exactly one point and leaves it at exactly one point:

- `vendor/ash_agent/lib/ash_agent/run.ex:186-199` — `create :start` accepts `:input` once. The
  conversation's user message is fixed when the run starts.
- `vendor/ash_agent/lib/ash_agent/run/journal.ex:44-62` — `Journal.messages/2` derives the
  conversation at every step: the run's `input` as the first user message, then the journaled steps.
  `vendor/ash_agent/lib/ash_agent/run/stepper.ex:175` reads it on each step. Nothing consults any
  external queue; a run is sealed against its own rows.
- `vendor/ash_agent/lib/ash_agent/run.ex:389-410` — `update :decide` is the only way to append a user
  turn to an existing run: `:repair` queues the run with `note` as a repair turn
  (`vendor/ash_agent/lib/ash_agent/run/changes/decide.ex:10`), and the action is guarded by
  `status == :waiting and blocked_on == :review` (`run.ex:410`) — it applies only when the run has
  already paused for a person's verdict. `changes/decide.ex:15-17` additionally refuses a decision
  asked for from inside the agent's own work, and refuses automation principals.

So the precise answer to "what happens to input that arrives mid-turn today": **it cannot arrive**.
There is no seam for it — not a queue that drops it, not a mailbox that loses it, simply no code path.
The nearest existing analogue is the review-gated repair turn, which by construction cannot fire while
a turn executes. A future session host (an ACP-style client-session surface, named in the
reconciliation notes as a separate concern from the run plane) will need this decision made before it
exists, or every client will invent its own.

Two adjacent seams exist but are not steering:

- `harness/lib/harness/agent/runtime.ex:63-70` — `prepare_messages/2` hands the run's conversation to
  `AshAgent.Loop` before each model call. The package calls what it does there "steering"
  (`vendor/ash_agent/lib/ash_agent/loop.ex:27`, `:132-137`): loop and stall guards inject
  `<steering>` notes the run derives from its own repeated failures. That is self-steering. It shares
  a word with client steering and nothing else; any design or test must keep the two apart.
- `harness/lib/harness/loop/context.ex:3-18` — the pre-model seam (`prepare/3`, reached inside
  `Harness.AI.GuardedReqLLM.stream_text/3`, which opens a `Harness.ModelCall` row per call,
  `harness/lib/harness/ai/guarded_req_llm.ex:5,23`) adds project rules, identical on every call so
  the cached prefix is unchanged. It is per-run static context, not a client input path.

## The hiness mechanism (anchors)

Hiness's session server answers the busy-input question per submission. `when_busy` is one of
`"follow_up"` (default), `"steer"`, `"reject"`; a companion `when_idle` is `"start"` (default) or
`"reject"` (`docs/protocol.md:103`). Its docs state the intent for `steer` plainly: redirect an
actively running session "at its next tool-round boundary without aborting its work"
(`docs/architecture/subagents.md:99`).

**Submission (`lib/h/session/server/commands.ex:223-267`).** `stage_submit_input/7` reads
`when_busy` from the call's args (`:223`, default `"follow_up"`). If the conversation is busy
(`State.conversation_busy?/2`, `lib/h/session/server/state.ex:69-81` — a live run, shell or
compaction task, or any non-terminal generation task owned by the conversation):

- `reject` answers immediately with `{:error, {:conflict, "conversation_busy"}}` (`:228-229`).
  Nothing is stored; the client is told, synchronously and typed.
- `follow_up` or `steer` stores a `Submission` with `status: "queued"` and the policy on it
  (`:234-246`; the struct carries `when_busy`, `lib/h/submission.ex:41,65`), and appends an item to
  the conversation's `inbox` document (`:248-256`). Queueing is durable state, not a process mailbox,
  and the caller gets a receipt — the receipt is not completion (`docs/hi.md:20`).

**Draining (`lib/h/session/server/submissions.ex:100-145`).** `drain_inbox/4` takes a filter mode:
`nil` takes the whole inbox, `"steer"` takes only submissions whose `when_busy` is `"steer"`. Each
drained item becomes an ordinary `"user"` conversation entry (`:119-126`), its submission is marked
`placed` with the entry id (`:131-135`), and the inbox is rewritten to the remainder (`:143-145`).
Placement is the moment the text becomes part of the conversation record.

**Injection at the tool boundary (`lib/h/session/server/tools.ex:419-455`).** When a tool round
finishes (`finish_tool_round_stage/4`, `:379`), the server drains `"steer"` submissions (`:419-420`),
appends their entries *after* the tool-result entry (`:451-452` — the steered text follows the
results it responds to), and respawns the generation with the checkpoint advanced (`turns + 1`,
`phase: "stream"`, `:427-442`), so the next model call opens with the steered context. The running
work is never interrupted mid-call; the model simply sees the new user message at its next turn.

**Turn end (`lib/h/session/server/generation.ex:925-945).** When the model answers with no tool
calls, the turn's submissions are settled `done` and the whole inbox drains (`nil`, `:931`); anything
still queued — including a `steer` that never found a boundary — becomes the input of the next
generation (`start_pending_generation`, `{:spawn_generation, …}`, `:938-945`). A steer therefore
*degrades to a follow-up* at turn end rather than being dropped.

**Idle and automatic paths.** A submission to an idle conversation places its entry and drains
everything (`commands.ex:305`); after an *automatic* compaction only `"steer"` drains, while a
user-initiated one drains all (`generation.ex:1386-1389`) — the same distinction, applied to an
unattended turn.

**Withdrawal (`docs/protocol.md:113`).** Queued submissions can be withdrawn atomically,
all-or-conflict, before they are consumed — a queue needs an undo.

The mechanism in one line: **policy at submit time, a durable per-conversation queue, boundary
choice at drain time, ordinary user entries at placement, degrade-not-drop.**

## Proposed design

The client-session seam owns all of it. The run plane gains at most one narrow, governed input
action (§ Delivery); every policy, queue and refusal decision lives in the session.

**Vocabulary and configuration.** `:follow_up | :steer | :reject`, carried per submission, with a
surface default in config (`config :harness, Harness.Session, when_busy: :follow_up`). `when_idle`
is out of scope: a submission to an idle session starts the next turn, as `:start` does in hiness;
no idle refusal policy yet. The name for the injecting policy is `:steer`, and documents and tests
must always say *client steering* to keep it apart from the run loop's self-steering notes
(`AshAgent.Loop`, `vendor/ash_agent/lib/ash_agent/loop.ex:132-137`).

**The queue.** Durable rows, not process state — the session is a client-facing surface of a durable
system, and the queue must survive it. Shape (proposed, `Harness.Session.Submission`):
`status: :queued | :placed | :consumed | :withdrawn`, `when_busy`, unique `request_id` (idempotent
client retries — the same discipline the invocation path applies to effects), `content`, and the
session/target it names. A submission gets a receipt on accept; placement is a later, observable
fact.

**The three policies.**

- `:follow_up` (default) — queue. The text is delivered as the input of the next turn after the
  executing one finishes (completes, fails, or settles at review). It never joins the executing
  turn.
- `:steer` — inject into the executing turn at its next pause boundary, or queue if no boundary
  comes (see Degradation). Injection means: the text becomes an ordinary user turn in the
  conversation, placed after the tool results it responds to, so the next model call reads it. It
  never interrupts a model call mid-flight; the run row's own status is the fence.
- `:reject` — refuse. A typed conflict answer (`{:error, {:session_busy, policy: :reject, …}}`),
  synchronously, storing nothing — hiness's `{:conflict, "conversation_busy"}` semantics
  (`commands.ex:228-229`).

**Delivery (the one run-plane touch).** The run plane already owns the primitive this needs:
`decide :repair` appends a user turn durably — `Journal.user_step/1`
(`vendor/ash_agent/lib/ash_agent/run/journal.ex:92`), `step_seq` advanced, `RecordStep.append` in an
after-action, run requeued (`changes/decide.ex:85-99`) — but only behind
`blocked_on == :review` (`run.ex:410`). The proposal generalises that primitive behind a session
gate: one narrow append action on the run, guarded by `status in [:queued, :waiting]` — the same
guard the step claim uses (`run.ex:229`) — so it can only land while the run is paused between
steps, never while a model call is in flight (`Harness.AI.GuardedReqLLM.stream_text/3` holds a
`Harness.ModelCall` row for exactly that window, `guarded_req_llm.ex:5,23`). Ordering follows
hiness: the session delivers on observing the run paused with its tool results settled
(`blocked_on: :tools` and the invocations resolved, `stepper.ex:209-216`), so the steered user turn
is journaled *after* the results it responds to and before the next step claim reads the
conversation (`stepper.ex:175`). The steered turn is counted (a `steer_count` beside
`repair_count`) and attributed (`"by"`, `"at"`, like a decision in the verdict record). Whether this
action lives on the run resource or beside it is the vendored package's decision, not ours — the
precedent is the Continuum issue: propose there, build nothing here until a person decides.

**What the run records.** Steering changes what the session sends: which text, and at which
boundary. It never changes what the run records about its effects. Whatever the model does *because*
of a steer goes through the ordinary governed path — tool calls become invocations with argument
digests, approvals stay approvals, evidence stays evidence — exactly as if the client had waited and
typed the same words at turn start. The steered text itself arrives as an ordinary user turn through
the ordinary journaled path; no invocation is rewritten, no tool result fabricated, no verdict
touched, no record amended after the fact.

**Degradation.** If the run reaches a terminal or review state before a steer found a boundary
between steps — a run whose steps all run inline in one job without a pause
(`stepper.ex:221-227` loops the next model call inside the job) — the steer stays queued and is
delivered as the next turn's input, and the submission's receipt reports the degradation. A steer is
never dropped. This is hiness's turn-end drain (`generation.ex:931`), made explicit in the receipt
rather than silent.

**Authorization and scope.** Who may steer is governed, not implicit: the session's owner for plain
sessions; for mission runs, the mission's policy (`Harness.Mission.Policy`, which caps `repairs` at
3 by default, `harness/lib/harness/mission/policy.ex:29`) decides, defaulting to
no client steering of judged or eval runs — a steer would contaminate the very record the judge
reads. Steering spends nothing automatically: it does not extend an envelope meter, lift a limit,
settle an approval, or satisfy a done-condition. If the envelope is spent, a steer queues and waits
like everything else.

**Withdrawal.** A queued submission can be withdrawn atomically, all-or-conflict, before placement
(hiness `docs/protocol.md:113`). A queue without an undo strands mistakes at exactly the moment the
person knows better. Withdrawal applies to `:queued` only; placed text is part of the record and is
corrected by further turns, never edited.

**No wall-clock.** The boundary is a state boundary — the run row's status — never a timer. No
steering window, no grace period, no budget measured in milliseconds.

## What we deliberately do not adopt and why

- **No mid-call interruption, ever.** Hiness never aborts a model call to steer and neither do we:
  injection waits for a boundary. An abort stays a separate, explicit, governed action; bundling it
  into steer would let a policy field silently mean "cancel".
- **No stream splicing or context rewriting.** The steered text enters as an ordinary user turn at a
  step boundary. We do not adopt any mechanism that edits already-journaled steps or injects into
  the prompt of a call already prepared (`Harness.Loop.Context.prepare/3`'s guarantee — an identical
  cached prefix per run — is left intact; steering changes the conversation between calls, not the
  decoration of a call).
- **No free-floating client-writable inbox.** Hiness's inbox is a conversation document clients can
  address with doc ops. Ours is rows behind actions; clients see receipts, not storage. The queue is
  an implementation of the policy, not an API surface.
- **No `when_idle` policy yet.** Hiness pairs busy and idle policies; our idle behaviour is fixed
  (a submission to an idle session starts the next turn). Idle refusal matters for surfaces that
  must never start work unattended; adopt it with such a surface, not speculatively.
- **No automatic-turn distinction initially.** Hiness drains only steers after an automatic
  compaction (`generation.ex:1389`). The harness has no automatic mid-session turns today; when it
  gains one, mirror the distinction rather than invent a new one.
- **Not the loop's `<steering>`.** The package's stall-guard notes (`loop.ex:132-137`) stay what
  they are: the run's own diagnosis of its repetition. They are not a client input path and client
  steering must not be implemented by smuggling text through them.
- **No steering of judged/eval runs by default.** Hiness has no evaluation concept to protect; we
  do. The mission plane's records feed the judge and the induction programme; a record the client
  could bend mid-run is a weaker record.
- **No silent delivery.** Hiness's degradation is visible only in storage. Ours must be visible in
  the receipt and in the run's record (`steer_count`), because "did my steer land or queue?" is the
  client's first question.

## Open questions

- **Where the append action lives.** On the run resource (a vendored-package change, proposed
  upstream as the generalisation of `decide :repair`) or on a host-side resource the stepper
  consults. The first is cleaner and matches how `decide` works; the second avoids a vendor change
  but risks a second conversation source of truth. Lean: upstream proposal, as with the Continuum
  issue.
- **Does a steer spend the repair budget?** `Harness.Mission.Policy` caps `repairs` (default 3,
  `harness/lib/harness/mission/policy.ex:29`). A mission run steered repeatedly is the same failure
  mode the cap exists for. Lean: `steer_count` shares the policy's budget accounting, capped
  separately, so steering cannot become an unbounded side channel.
- **Steer versus done-condition.** Text arriving after the done condition is met but before review:
  follow_up only, or does it reopen the turn? Lean: follow_up only — a run waiting for a person is
  a run a person decides (`decide`'s own filter, `run.ex:410`).
- **Length cap.** `decide`'s note is capped at 8 000 characters (`run.ex:404-406`); steered text
  should adopt the same cap rather than a new one.
- **Multi-run sessions.** When a session fans out (the runner-node seam), a steer names one run.
  Which run a submission targets — and what "busy" means then — needs the fan-out design first;
  this document assumes one executing run per session.
- **Event surface.** Should a steer emit an observable event beside the mission record (the way a
  decision emits a verdict event), so the judge and later analysis can tell a steered run from an
  unsteered one? Lean: yes, one event kind, emitted by the append action — recorded fact, not a
  wake-up.

## Rollout sketch

1. **Session seam, no run-plane change.** The `Harness.Session` namespace: submission rows, the
   policy plumbing, the config default, reject semantics, follow_up delivery (start the next turn
   with the queued input after the executing run finishes), withdrawal. Deliverable entirely in this
   tree; `reject` and `follow_up` are immediately honest — there is no executing turn to steer yet,
   so `:steer` refuses with "steering is not available on this surface" rather than pretending.
2. **Delivery.** The narrow append action behind the `status in [:queued, :waiting]` fence, proposed
   upstream; once a person accepts it, `:steer` lands in this tree behind it, with ordering,
   `steer_count`, attribution and degradation receipts.
3. **Mission wiring.** Policy-driven steering of mission runs (default off for judged/eval runs),
   the steer event beside the verdict record, and budget accounting shared with `repairs`.
   Judged-run steering stays refused until a person decides otherwise.

Each phase compiles clean and keeps the suite green before it commits; nothing in any phase reaches
a serving path automatically, and no phase tunes or adopts anything — every gate above is a person's
decision recorded as policy or config.

## Test plan

All tests pure or state-forced; no sleeps, no wall-clock anywhere.

- **Policy table.** For each of `:follow_up`, `:steer`, `:reject` against a busy and an idle
  session: queued row created / entry placed / typed conflict error, exactly as the vocabulary
  defines. Default policy comes from config; per-submission override wins.
- **Queue discipline.** Duplicate `request_id` is idempotent (one row); withdraw of a queued
  submission succeeds, withdraw after placement conflicts, withdraw of an unknown id conflicts
  (hiness's all-or-conflict, `docs/protocol.md:113`).
- **The fence.** The append action refuses on `status == :running` — a model call in flight is never
  interrupted; succeeds on `:queued` and `:waiting`. Ordering: for a run paused with settled tool
  results, the steered user turn's `step_seq` follows those results and precedes the next step.
- **Degradation, not drop.** A `:steer` submitted against a run that reaches terminal state before
  any boundary is delivered as the next turn's input and the receipt says so; a `:steer` against a
  run whose steps never pause is likewise queued, never discarded.
- **Governance.** Effects caused by a steered turn still produce governed invocation rows with
  digests (nothing bypasses the Invocation path); the steer touches no verdict, approval or evidence
  row; an automation principal steering is refused where a decision would be (mirroring
  `changes/decide.ex:16-18`); judged/eval mission runs refuse steering under the default policy.
- **Accounting.** `steer_count` increments per steered turn; the mission budget sees it.
- **Vocabulary parity.** The three policies' observable outcomes match hiness's submit semantics
  (`docs/protocol.md:103`) mapped onto this vocabulary — the design source is a spec, so the tests
  cite it.
- **Naming hygiene.** A test asserts client-steering paths never emit `<steering>` guard notes and
  never call `AshAgent.Loop`'s steering — the two mechanisms share a word and must not share a path.
