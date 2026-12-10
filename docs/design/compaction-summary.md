# Context compaction by appended summary

Status: design proposal, not adopted. Designs propose; a person decides.
Design source mined: Hiness's session compaction (`lib/h/session/compaction.ex`). Hiness is never a
dependency; only its design is read.

## Problem

A long run's conversation eventually outgrows the model's context window. Today the harness answers
this by **folding**: old tool results are truncated to their first 400 characters with a stub marker
(`vendor/ash_agent/lib/ash_agent/loop/fold.ex:74-89`). Fold destroys information without replacing it.
The model that needs a fact from a result folded forty turns ago has one recourse the stub itself
names: "call the tool again, narrower, if you still need them" — re-paying tokens, latency, and a
fresh chance at a flaky read. What the run needs instead is the thing fold cannot produce: a
*summary* — old tool results compressed into a short carried-forward state of the work, recent turns
kept verbatim — written once and appended to the conversation, so every later call sees a small,
stable prompt that still knows what happened early on.

Three constraints shape any design here:

1. **A crash must not change what a replayed run does.** The decision to compact, the boundary it
   cuts at, and what stays verbatim must be a pure function of the conversation; only the summary
   *text* is model output, and it is written once, recorded, and read back — never re-derived.
2. **Never lose the unspeakable.** A tool call whose result has not arrived yet, a pending approval,
   an error the model has not read — none of these may cross a summary boundary.
3. **Cost is bounded by tokens, never by the clock.** The summarisation call is capped, and it fires
   at most once per measurable growth of the conversation — no timers, no wall-clock budgets.

## Current behaviour (anchors)

The pre-model seam is split between the package and the host:

- The package's `AshAgent.Loop.prepare/2` (`vendor/ash_agent/lib/ash_agent/loop.ex:79-107`) is the
  run-conversation side: it **folds** (`Fold.fold/3`, `loop.ex:83`), evaluates the guards, adds
  steering notes, and computes `context_used` as `Fold.tokens(folded) / window` (`loop.ex:91`).
  It emits `[:ash_agent, :loop, :guard]` (`loop.ex:95-99`), which the host records as the span
  `harness.loop.guard` with the field `harness.loop.context_used`
  (`harness/lib/harness/telemetry.ex:245-255`).
  `Harness.AgentRuntime.prepare_messages/2` (`harness/lib/harness/agent/runtime.ex:64-72`) is the
  host callback that reaches it, naming the window from `Application.get_env(:harness, :loop, [])`
  (`runtime.ex:64-72`). Guards run on the *folded* conversation; a hard guard failure stops the run
  before the model call (`loop.ex:108-126`).
- The host's `Harness.Loop.Context.prepare/3` (`harness/lib/harness/loop/context.ex:25-33`) is the
  transport side: it appends the workspace's project rules, capped at `@rules_cap 6_000`
  (`context.ex:21`), onto the first system message via `append_text/2`
  (`context.ex:116-121`), and is best-effort — a failure returns the messages unchanged
  (`context.ex:25-33`). It runs inside `Harness.AI.GuardedReqLLM.stream_text/3`
  (`harness/lib/harness/ai/guarded_req_llm.ex:23-28`), the guarded transport that journals every
  model call as a `Harness.ModelCall` row (`guarded_req_llm.ex:4-14`) — "The journal row records
  what the model actually saw" (`guarded_req_llm.ex:26-27`).

What fold actually does, precisely:

- It is pure and threshold-gated: nothing happens until the estimated prompt passes `fold_at`
  (default `0.6`) of the window (`fold.ex:5-25`, `fold.ex:48-52`). Tokens are estimated from
  characters at `@chars_per_token 3.5` (`fold.ex:26-43`) — the code itself calls it "a guard, not a
  meter" (`fold.ex:11`).
- It touches **only** messages with `role: :tool` (`fold.ex:54-58`). System, user, and assistant
  messages — including every assistant `tool_calls` message — are never folded, and neither is a
  tool call with no result yet, because there is no `:tool` message to fold.
- The last `keep` (default `6`) tool results are never folded — "The latest result is never folded:
  the model is about to act on it" (`fold.ex:50-51`). The cut moves in blocks of `block` (default
  `8`) results, so consecutive calls share the same folded prefix and a provider's prompt cache
  recovers after one miss (`fold.ex:9-13`, `fold.ex:59-63`).
- A folded result keeps its first `head` (default `400`) characters when it is longer than
  `head * 2` (`fold.ex:74-89`), the rest replaced by the stub "… [N characters left out when the
  context was folded; call the tool again, narrower, if you still need them]" (`fold.ex:79-83`).

So fold **keeps verbatim**: everything that is not an old `:tool` message, the most recent six tool
results, up to seven more results below the block cut, and the first 400 characters of each folded
result. It **drops**: the middle of every older long tool result, with no replacement — no
distinction between a 4,000-character file listing and a 4,000-character stack trace, and no record
that the drop happened beyond the stub's character count.

Two conversation facts the design must respect, both already read in the tree:

- An **open tool call** exists as an assistant `tool_calls` message whose calls lack a matching
  `:tool` message. The guards pair them by `tool_call_id` (`vendor/ash_agent/lib/ash_agent/loop/guards.ex:106-127`),
  and the step's own recovery path re-derives them: `AshAi.ToolLoop.pending_tool_calls()` over the
  messages, with the step recorded open and tainted when any remain
  (`vendor/ash_agent/lib/ash_agent/run/stepper.ex:185-214`).
- A tool result's text is the journal's dispatch envelope — `{"ok": true, "result": …}` or
  `{"ok": false, "error": …}` inside a `{"value": …}` wrapper (`harness/lib/harness/loop/result_shape.ex:4-14`).
  `Harness.Loop.ResultShape.failed?/2` reads an `ok: false` envelope as a failure
  (`result_shape.ex:22-30`) — this is the harness's own "unread tool error" test, already pure over
  message text.
- Approvals live outside the conversation: a governed invocation routed to `awaiting_approval`
  records what an approver is shown, and the approval holds while its digests match and until
  `approval_expires_at` (`vendor/ash_agent/lib/ash_agent/invocation/approval.ex:4-24`). While a call
  awaits approval it has no result, so on the conversation it is exactly an open tool call.

## The hiness mechanism (anchors)

Hiness compacts a session's transcript by summarising the old tail into one appended summary and
keeping a recent character budget verbatim. All anchors are in `/tmp/ach-plan/hiness/lib/h/session/compaction.ex`.

- **Append-only.** "Compaction is append-only: previous entries are never mutated or deleted"
  (moduledoc, `compaction.ex:4-12`). The summary rides as a `"compaction"` entry; `prepare/2`
  refuses when the last head marker is already a compaction or reset (`:already_compacted`,
  `compaction.ex:144-158`).
- **Boundary selection preserves turn structure.** Cut points are only `"user"`, `"user_shell"`, or
  `"assistant"` entries — never inside a turn, so a tool call is never separated from its result
  (`compaction.ex:417-455`). From the tail, `walk_backwards/4` accumulates entry characters until
  the `keep_recent_chars` budget (default `@default_keep_recent_chars 20_000`, `compaction.ex:16`)
  is crossed, then cuts at the nearest legal point (`compaction.ex:457-470`). The boundary is
  recorded as `kept_from_id` on the summary entry, and later projection replays "summary + entries
  from the boundary" as the provider-visible window (`active_visible_window/1`,
  `compaction.ex:379-415`).
- **One summarisation call, validated.** `summarize/5` runs a single provider call
  (`compaction.ex:228-272`) whose input is the serialised span (`serialize_messages/1`,
  `compaction.ex:164-172`): thinking blocks, provider metadata and raw image binaries omitted;
  tool results truncated at `@tool_result_max_chars 2_000` (`compaction.ex:18`,
  `compaction.ex:581-589`); turns rendered as `[User]:`, `[Assistant]:`,
  `[Assistant tool calls]: name(args)`, `[Tool result]:` (`compaction.ex:531-579`). The response is
  rejected unless it is complete, non-empty text: a truncated summary (`finish_reason` length), any
  attempt to call a tool, an error finish, or empty text all fail with distinct codes
  (`validate_response/1`, `compaction.ex:474-517`). The summary prompt fixes a sectioned shape —
  Goal / Constraints & Preferences / Progress (Done / In Progress / Blocked) / Key Decisions /
  Next Steps / Critical Context — and demands "Preserve exact file paths, function names, and error
  messages" (`compaction.ex:20-37`).
- **Iterative merge.** A second compaction does not start from scratch: the previous summary is
  fed back inside `<previous-summary>` tags with an update prompt ("Incorporate the new conversation
  messages above into the existing summary…", `compaction.ex:39-41`, `compaction.ex:183-206`), so
  there is one evolving summary per session.
- **Trigger thresholds, not timers.** `auto_boundary/7` compares one provider-visible request's
  encoded size against a scoped token budget (`compaction.ex:82-105`); the budget falls back to a
  model-derived threshold `window - min(16_384, div(window, 2))` (`compaction.ex:107-115`).
  Summarisation output itself is capped at `@default_max_summary_tokens 16_384`
  (`compaction.ex:17`).
- **Manual escape hatch.** A `/compact` command with user instructions and an `expected_seq`
  optimistic-concurrency guard (`compaction.ex:82-105`, `compaction.ex:119-129`,
  `validate_args` at `compaction.ex:127-141` region) — an interactive-session affordance.

## Proposed design

A summary step **layered on the existing fold**: fold stays exactly as it is, as the safety net that
holds the window even when summarisation is skipped or rejected; compaction sits above it and
replaces the *old span* with one summary message, so fold's cut rarely fires again. New host module
`Harness.Loop.Compaction`, three concerns separated — decide (pure), write (one governed call),
project (pure).

### The decision is a pure function

`Harness.Loop.Compaction.plan(messages, opts) :: {:ok, plan} | :none` reads nothing but its
arguments: no database, no clock, no process state. Inputs are the run's conversation and the
configured window; outputs are:

- `boundary` — the index of the first message of the kept tail;
- `span` — the messages the summary covers (everything from the start of the turn after the previous
  summary, if any, up to `boundary`);
- `span_digest` — a digest over the span's canonical form, to bind the summary text to exactly the
  content it replaced (digest discipline follows the package's: RFC 8785 canonical JSON hashed with
  SHA-256, as `AshAgent.Digest` does for approval digests, `vendor/ash_agent/lib/ash_agent/invocation/approval.ex:22-23`).

Rules, all structural:

1. **Trigger.** Fire only when `AshAgent.Loop.Fold.tokens/1` (`fold.ex:30-43`, the same estimator,
   so decision and fold agree) passes `summarise_at` (default `0.75` of the window — deliberately
   above fold's `0.6`, so fold has already trimmed and the summariser's input is smaller).
2. **Watermark.** If the conversation already carries a summary message, fire only when the
   estimate has grown by `regrowth` tokens over the estimate recorded *on that message* (default
   15% of the window). The watermark is derived from the recorded message, not from process state —
   a replayed conversation answers identically. **At most one summarisation per step**, and never
   for the summarisation call itself (see below).
3. **Boundary legality** — hiness's rule, on harness terms. The boundary sits only at the start of
   an assistant or user turn. The kept tail is the most recent `keep_turns` (default: 4) complete
   assistant/user turns *plus their tool messages*, whichever of turn count or `keep_chars`
   (default `20_000` characters, hiness's budget) binds first. A span shorter than `min_span`
   tokens (default `8_000`) is not worth a call: return `:none`.
4. **Open tool calls are untouchable.** A turn is *settled* only when every call in its assistant
   `tool_calls` message has a matching `:tool` message (the pairing the guards already do,
   `guards.ex:106-127`; the recovery path already enumerates the unsettled ones,
   `stepper.ex:185-214`). The span ends at the last settled turn; an open call at the tail holds
   the boundary after it. **A tool call whose result has not arrived is never folded and never
   summarised** — fold already guarantees this for `:tool` messages (`fold.ex:54-58`), and the plan
   guarantees it for the boundary.
5. **Pending approvals and unread errors are untouchable.** A call awaiting a person's approval has
   no result yet — it is an open call, covered by rule 4; its approval state lives in the
   invocation row (`approval.ex:4-24`), not in the conversation, so nothing about the approval is
   lost when *earlier settled* turns are summarised. And a result the model has not read — any
   `:tool` message newer than the last assistant message — is outside every span by rule 4's tail
   anchor; explicitly: **a span never ends between an error result and the model**. Where the plan
   can see text, `Harness.Loop.ResultShape.failed?/2` (`result_shape.ex:22-30`) additionally marks
   an `ok: false` result *anywhere in the would-be span* whose envelope the model has not yet
   acknowledged in a later turn: such a span is refused, and the error text stays verbatim until
   the model has answered it.

### The summary is written once, through the governed path

When `plan/2` answers `{:ok, plan}`, the host makes **one** summarisation call:

- **The run's own model, at a capped budget.** The same model id the run is already using, with
  `max_summary_tokens` capped hard (default `1_024` — an order of magnitude under hiness's
  interactive `16_384`, `compaction.ex:17`).
- **Through the governed path.** The call goes through `Harness.AI.GuardedReqLLM.stream_text/3`
  (`guarded_req_llm.ex:23-28`), so it journals a `Harness.ModelCall` row like every other model
  call, under a distinct caller label (`:compaction`) that budgets, records and telemetry can tell
  apart. The label is also the recursion guard: a request carrying it never runs `plan/2` again and
  never enters `Harness.Loop.Context.prepare/3`'s compaction path.
- **Input** is the serialised span, hiness-style: turns rendered with tool results truncated at
  `2_000` characters (`compaction.ex:18`), thinking and images omitted; the previous summary, when
  one exists, is included as ordinary input content rather than through a separate merge prompt
  (see "deliberately not adopt"). The prompt fixes a sectioned shape with hiness's discipline
  carried over verbatim in spirit: facts needed to continue, exact file paths, function names and
  error messages preserved (`compaction.ex:20-37`).
- **The response is validated before it is used** — hiness's `validate_response/1` discipline
  (`compaction.ex:474-517`): a summary truncated at the cap, a summary that attempts a tool call,
  or an empty one is refused. A refused summary is a **no-op for this step**: the conversation is
  unchanged, the fold still holds the window, and the plan re-fires only after the watermark's
  growth condition is met again. No retries inside the step, no wall-clock backoff.
- **The accepted summary is appended as content.** One message joins the run's recorded
  conversation, placed before the kept tail, carrying: the summary text; `span_digest`; the token
  estimate it replaced (the watermark anchor); and the boundary marker. The covered messages stay
  in the run's record — append-only, hiness's rule (`compaction.ex:4-12`) — and their full text
  remains recoverable from the journal (each tool result's value is journaled by the invocation
  path; `result_shape.ex:4-14` reads "the way a live run's journal writes it"). The summary is
  never the only copy.

### Projection and replay

What the model sees on every later call is a pure projection of the recorded conversation:
`[system messages] ++ [summary message] ++ [messages from the boundary]`, then `AshAgent.Loop`'s
fold, guards and steering as today (`loop.ex:79-107`) — with one amendment: fold's tool index skips
messages at or before the last summary boundary (they are behind it in the projection), so fold
keeps trimming only the live tail and the two mechanisms never fight over the same span.

Because the decision is pure and the summary text is recorded content, **a replayed run folds
identically**: it re-derives the same `plan/2` from the same conversation, finds the recorded
summary message, verifies `span_digest` against the record, and projects the same view — without
calling the model. A digest mismatch is a loud failure, not a silent re-summarise: the run's
record has drifted from its own summary, and a person looks at that. Only the very first
summarisation in a fresh run is a model call; re-execution of an already-compacted run is a lookup.

### What the model keeps and what it may lose

- **Stays verbatim, always:** system messages; the most recent `keep_turns` settled turns with all
  their tool results; every open tool call; every approval-bound call; any `ok: false` result the
  model has not answered; the summary message itself.
- **May be compressed** into the summary: closed tool results older than the keep window — the
  reads, listings and test outputs fold today truncates blindly.
- **The summary may not carry:** unverified conclusions as facts (the prompt's sectioned shape
  separates Done / In Progress / Blocked), and anything the run would need byte-exact — those the
  prompt instructs to quote exactly, and the stub path ("call the tool again, narrower") remains
  available for anything the summary under-delivers.

## What we deliberately do not adopt and why

- **The manual `/compact` command, user instructions, and `expected_seq` concurrency control**
  (`compaction.ex:119-141`). The harness's run loop has no interactive user mid-step; steering
  already has a package-owned channel (`loop.ex:127-138`), and compaction is step-serial by
  construction — one step at a time per run under the journal lease — so optimistic concurrency on
  compaction has nothing to guard.
- **Per-scope token budgets** — per cwd, per model, per provider, per `{cwd, model}` (`validate_limits!/1`
  and the scope walk in `auto_boundary/7`, `compaction.ex:45-105`). The harness has one configured
  model per run (`runtime.ex:74-84`); four dimensions of threshold config is surface without a user.
  One `summarise_at` fraction and one `regrowth` under `config :harness, :loop` is enough.
- **The 16,384-token summary budget and the 2,000-word target** (`compaction.ex:17`,
  `compaction.ex:22`). Sized for a human rejoining a session. A step-level summary that costs more
  than the tool results it replaces is a bad trade; `1_024` tokens is the cap.
- **The provider-neutral `stream_turn/3` seam** (`compaction.ex:228-272`). The harness has exactly
  one governed transport (`guarded_req_llm.ex:23-28`) and deliberately no second provider path; a
  summarisation-specific provider abstraction would bypass the journal that makes the call
  auditable.
- **The dedicated merge prompt with `<previous-summary>` tags** (`compaction.ex:39-41`,
  `compaction.ex:183-206`). Merge-in-place risks drift compounding across many merges, and the
  merge prompt is a second prompt shape to keep byte-stable. The previous summary rides in the
  serialised input as ordinary content and each summary is written fresh against the current span;
  if bench evidence later shows quality loss, the merge prompt is a contained follow-up.
- **The `reset`/handoff marker** (`compaction.ex:393-415`). A session-level concept with no
  counterpart in a run, which has fail/retry semantics instead.
- **Anything hiness does with its daemon storage** (`H.Schema` entries, `H.Context` projection
  internals). The harness's records are its own; only the mechanism — append-only, boundary on turn
  structure, one validated call — transfers.

## Open questions

1. **The seam for the summarisation call.** `Harness.AgentRuntime.prepare_messages/2`
   (`runtime.ex:64-72`) is the natural host seam but is a pure transform by convention, and the
   vendor's fail-fast around it (`loop.ex:108-126`) presumes no side effects. The host already has
   a step wrapper — `around_step/2` (`runtime.ex:58`, currently delegating to
   `Harness.Memory.CompletionHook.around_step/2`) — but it wraps the whole step, and compaction
   must run before that step's model call. Decide: compose inside `around_step` ahead of the
   completion hook, extend `prepare_messages` with a documented impure mode, or propose a vendor
   seam beside `AshAgent.Loop` (an upstream suggestion, never a vendor fork).
2. **Who appends the message.** The summary must join the run's recorded conversation to satisfy
   the replay story; whether the host can append a message mid-run through the existing journal
   path, or needs a vendor affordance, is the same upstream question as (1).
3. **Prompt-cache economics.** A summary message inserted mid-conversation invalidates the
   provider prefix once per compaction — the same one-miss shape fold already accepts per block
   (`fold.ex:9-13`), but with the whole prefix rewritten. Measure on the bench before defaulting on.
4. **Budget accounting.** The summarisation call should count against the run's token budget like
   any other call; confirm `Harness.Telemetry.Writer` picks up usage for a non-tool-loop
   `GuardedReqLLM` call the same way it does for the run's own calls.
5. **Guards see the summarised view?** Guards evaluate the folded conversation (`loop.ex:83-90`);
   if compaction runs first, guard statistics (repeat reads, stall detection) change character.
   Decide the ordering — probably compaction before guards, with the guard's `no_progress_reading`
   tuned only if bench evidence demands it.
6. **Scripted models.** Bench and mission tests script the model through the `:req_llm` override
   (`runtime.ex:74-84`); those doubles must answer the `:compaction` caller label deterministically
   for the suite to stay hermetic, or tests pin the flag off (the rollout sketch assumes off by
   default).
7. **Minimum span and window coupling.** With small windows the keep window and `min_span` can
   overlap (nothing left to summarise); derive both as fractions of the window instead of absolute
   tokens, or refuse compaction below a window floor.

## Rollout sketch

No wall-clock anywhere; every stage is gated by counts and telemetry, and every stage leaves the
tree green.

1. **Pure core, flag off.** Land `Harness.Loop.Compaction.plan/2` with its tests
   (`use ExUnit.Case, async: true`, in-file fixtures, per repo convention), behind
   `config :harness, :loop, [compaction: [enabled: false]]`. No call site yet; the module compiles
   and the decision is testable without any model.
2. **Log-only observation.** Wire the call site (per open question 1) so that when enabled *as
   log-only*, `plan/2` runs each step and emits `[:harness, :loop, :compaction]` with the plan's
   stats (would-boundary, span tokens, watermark state) but makes no model call. Run the bench
   suites; read trigger rates and `harness.loop.context_used` trajectories
   (`telemetry.ex:245-255`) against steps that fold today.
3. **Writer on, one lane.** Enable the summarisation call on one mission variant; scripted-model
   doubles answer the `:compaction` label. Verify: journal rows appear under the caller label; a
   rejected summary is a no-op; replay of a compacted run re-derives the same projection without a
   second summarisation call.
4. **Default on.** After a bench run shows no step-count or token-budget regression, flip the
   default. The flag stays; fold stays — always.

## Test plan

Pure first, matching the repo's conventions (`async: true`, helper fixtures inside the test file,
no sleeps, no wall-clock):

- **`plan/2` decision fixtures** (`test/harness/loop/compaction_test.exs`): below `summarise_at` →
  `:none`; above → boundary after the last settled turn; an open tool call at the tail holds the
  boundary after it; a `:tool` message newer than the last assistant message is never inside a
  span; an unacknowledged `ok: false` envelope anywhere in the would-be span refuses the plan (via
  `ResultShape.failed?/2`); `min_span` under-run → `:none`; watermark: with a recorded summary
  message, no second plan until the estimate grows past `regrowth`.
- **Determinism:** the same conversation yields the same plan and `span_digest` on repeated calls;
  the digest changes when any span message changes; the decision reads no clock (no `DateTime` in
  the module — asserted by construction in review, and by replay equality here).
- **Projection:** `[system, summary, tail]` ordering; fold skips messages at or before the summary
  boundary; fold still elides the live tail's old results (the layered behaviour); open calls and
  the newest `keep` results verbatim throughout.
- **Writer** (scripted model through the `:req_llm` override): accepted summary appends one
  message carrying `span_digest`, watermark estimate and boundary; truncated / tool-calling / empty
  summaries are refused and leave the conversation byte-identical; the `:compaction` caller label
  never re-enters `plan/2` (recursion guard); the summarisation call's `Harness.ModelCall` row
  exists.
- **Replay:** run the writer once, then re-project the recorded conversation twice — identical
  projected messages, zero further model calls; corrupt a span message in the record → the digest
  check fails loudly.
- **End to end** (flag on, scripted model): a fixture conversation crossing `summarise_at` compacts
  once; the next model call's prompt contains the summary message and the kept tail; total
  projected tokens sit under the fold threshold; a second growth wave past `regrowth` compacts
  again, merging the first summary as input content.
- **Callers' existing assertions stay green** — the catalogue, missions and classification suites
  that pin `Harness.Mission` behaviour, and the full `mix test`, with the flag off by default so
  nothing existing changes behaviour.
