# Remote-execution fencing for tool calls

Design source only. This document proposes; a person decides. It is **BLOCKED until a remote
executor exists** — nothing here is buildable today, and nothing here changes the vendored
invocation governance (`AshAgent.Invocation`); the fence layers on top of it.

## Problem

Every workspace effect a run can have happens inside the harness VM today. The
`Harness.Execution.Executor` seam (the run's execution boundary) names a second implementation
—a runner node serving the same tool surface from outside the VM — but it does not exist yet.
When it arrives, a tool call will cross a network boundary for the first time, and the
crossing introduces a failure mode the in-VM path cannot have: a call can arrive at the node
more than once, or arrive long after the caller that sent it stopped mattering.

Three concrete replays:

1. **Retried dispatch.** The tool loop and Oban both retry. A dispatch job that runs twice —
   a lost acknowledgement, a worker death between send and record — sends the same call twice.
   Reads repeat harmlessly; an edit, a write, a shell command or a test run does not.
2. **Restarted harness VM.** A harness process that dies mid-call and comes back does not
   remember what it sent. If it re-sends work from its previous life — a recovered queue, a
   replayed step — the node sees an old call with no way to tell it from a live one.
3. **Lease takeover.** The invocation row's lease can be taken over by a newer attempt while
   an older one is still in flight against the node. Two callers, one effect: without a fence
   the node executes both and the invocation row cannot say which completion is which.

The vendored invocation fence does not cover this. `AshAgent.Invocation` fences workers
against the invocation **row** — digests, lease epoch, one completion per claim — and all of
that lives on this side of the boundary. Nothing today authenticates a call to a remote
executor, names which attempt it belongs to, or lets the node refuse an out-of-date caller.

## Current behaviour (anchors)

**The seam.** `harness/lib/harness/execution/executor.ex` defines the behaviour: one routed
call in, one result out — `@callback execute(workspace_path, tool, args) ::
{:ok, term()} | {:error, term()}` (`executor.ex:35`). Its moduledoc names the two
implementations: `Harness.Execution.Executor.InVm`, "the status quo", and
`Harness.Execution.Executor.RunnerNode`, "the same tool surface, executed on a paired runner
node behind one MCP endpoint". The moduledoc also fixes the error contract: results and *tool*
failures cross the seam as data — an `{:error, reason}` is a failure the model can read —
while dispatch, result encoding and journalling stay in `Harness.ToolCall.Actions`.

**The only implementation is in-VM.** `harness/lib/harness/execution/executor/in_vm.ex:40`
routes every tool to a local surface: worktree tools through `Harness.Tools.Local`, the edit
facade, the kit, memory search, and thirteen `ash_*` cards through
`Harness.Daemons.Pool`'s per-workspace daemon. `RunnerNode` exists in neither harness line.

**How a call is dispatched.** `Harness.ToolCall.Actions.dispatch/4`
(`harness/lib/harness/tool_call/actions.ex:20`) normalises arguments, resolves the workspace,
and calls `resolve_executor().execute(path, tool, args)` (`actions.ex:41`). The resolver is
hardcoded for the in-VM era: `defp resolve_executor, do: Executor.InVm` (`actions.ex:150`).
A raise anywhere in dispatch becomes a structured error the model can read — the comment
records that the vendor parks the run on `waiting:tools` for anything that reaches it as an
unsettled invocation.

**What crosses a wire today — and why it is unfenced.** The thirteen daemon cards go through
`Harness.Mcp.Client.call/3` (`harness/lib/harness/mcp/client.ex:31`), reached from
`Harness.Tools.Daemon.call/3` (`harness/lib/harness/tools/daemon.ex:48`) after the pool
resolves the workspace's daemon. The request body carries exactly the tool name and the
argument map — `params: %{"name" => tool, "arguments" => args}` (`client.ex:36-40` region);
the JSON-RPC `id` is `System.unique_integer([:positive])` (`client.ex:32`), a per-request
correlation number, not an identity. There is no caller identity, no attempt number, no
credential, no replay defence: the endpoint is a loopback daemon in the same VM, so identity
is implied by the socket. The transport is injectable (`:mcp_transport` config,
`client.ex:146-147`) — the seam a remote transport would plug into. Timeout 120 s, one retry
on a refused connection (`client.ex:24-25,49-53`): the retry is the first concrete double-send
path, harmless on loopback, not harmless across a boundary.

**Where the vendor's fence stops.** `Harness.Execution.Invocation`
(`harness/lib/harness/execution.ex`, `Invocation` nested module) carries the
`AshAgent.Invocation` fragment: per-row `invocation_key`, `args_digest`, `target_digest`,
`approval_digest`, `lease_epoch`, `lease_token_digest`, `attempt_count`
(`vendor/ash_agent/lib/ash_agent/invocation.ex:596-769`). `claim` takes the next lease epoch
under an optimistic lock; completions are filtered on the epoch the worker claimed with; a
worker whose lease was taken over matches no row and rolls back. The claim mints a secret,
`lease_token`, in the executor's metadata, handed to governed targets alone
(`vendor/ash_agent/lib/ash_agent/invocation/executor.ex:165-201,283-298`) — "it never leaves
the executor". Expiry settles through `AshAgent.Invocation.Reconciler`
(`vendor/ash_agent/lib/ash_agent/invocation/reconciler.ex:64-93`): a repeatable target whose
attempts remain is requeued; otherwise `mark_outcome_unknown` parks the row for a person, and
`AshAgent.Invocation.Failure.repeatable?/1`
(`vendor/ash_agent/lib/ash_agent/invocation/failure.ex:107-111`) decides which, from the
effects declaration. Every one of these mechanisms protects the row against duplicate
**workers on this VM**. None of them authenticates a call **to** another machine, and none of
them travels with the call.

**Key derivation precedent.** `Harness.Execution.DigestKey`
(`harness/lib/harness/execution/digest_key.ex`) derives the invocation digest key as an
HMAC-SHA256 under a versioned label — `@label "harness/invocation/args_digest/v1"` over a
config-held secret (`config :harness, Harness.Execution.DigestKey, key: ...`,
`harness/config/runtime.exs:158`) — so a rotation invalidates every unexpired digest at once.
This is the house style any new key must follow.

## The hiness mechanism (anchors)

Hiness (read from source at `/tmp/ach-plan/hiness`, design mined only — it is never a
dependency) fences its remote execution with a four-element tuple carried on every request.

**The tuple.** `H.RemoteAgent` declares `@type fence :: {term(), term(), term(), term()}`
(`lib/h/remote_agent.ex:23`) — `{session_id, incarnation, task_id, attempt_id}`. `exec/3`
documents the options `:session_id`, `:incarnation`, `:task_id`, `:attempt_id` and the
contract: "Rejects duplicate or older fences with `{:error, :stale_fence}`"
(`remote_agent.ex:169-173`). On the wire the client encodes the tuple as a flat JSON object
with the four named fields (`lib/h/remote_agent/client.ex:784-800`, `encode_fence/1` /
`decode_fence/1`).

**Enforcement.** The agent validates at allocation, before any effect
(`remote_agent.ex:624-682`, `allocate_and_validate_fence/2`), against three maps it keeps in
process state (`remote_agent.ex`: `seen_fences`, `session_incarnations`, `task_attempts`,
initialised at `remote_agent.ex:268-270`):

- the exact fence is active or already seen → `{:error, :stale_fence}` (duplicate);
- the incarnation is **below** the highest seen for that session → stale (a caller from a
  previous life of the session);
- the attempt is **not above** the highest seen for `{session, incarnation, task}` → stale
  (a replayed or superseded attempt).

Accepted fences raise the high-water marks (`&max/2`) and are recorded as seen. Equal-to-max
incarnation is accepted: the same session life may keep working. The tuple is also the handle
for everything that happens to a running effect afterwards: lease renewal with a TTL
(`renew_lease/3`, `remote_agent.ex:205-219`), abort with process-group reaping
(`abort/2`, `remote_agent.ex:222-234`), and the lease-expiry timer that reaps a vanished
caller's half-open execution (`schedule_lease_timer`, `remote_agent.ex:405,445`).

**Authentication.** The HTTP transport authenticates every route with a bearer token,
compared in constant time as SHA-256 digests of provided and expected values
(`lib/h/remote_agent/http.ex:11-12,102,271-293`). Client-side the token is wrapped so it
cannot leak through inspection (`client.ex:9,72-87,737-740`), and rides as an
`authorization: Bearer` header.

**What hiness does *not* do** matters as much: a request with no fence gets a synthetic
identity (`"anon"`, era `0`, an auto attempt, `client.ex:762-782`) rather than a refusal, and
all fence state lives in one GenServer's memory — a node restart forgets every high-water
mark. Both are wrong for this harness (see *What we deliberately do not adopt*).

## Proposed design

A fence tuple `{session, incarnation, task, attempt}` on every call that crosses to a runner
node, bearer-authenticated, enforced by the node before any effect, with a typed refusal the
invocation path can reconcile. Every element is a harness concept that already exists.

**Blocked status.** The seam has one implementation (`InVm`) and the resolver is hardcoded to
it (`actions.ex:150`). Nothing in this design can be built, and nothing should be: it becomes
buildable the day a `RunnerNode` module is started. The design's job is to fix the wire
contract, the identity mapping and the refusal semantics *before* that module exists, so the
node is fenced from its first commit rather than retrofitted.

**The four elements, mapped.**

| Fence element | Harness concept | Source |
|---|---|---|
| `session` | the run: the invocation row's `run_id` (a `Harness.Execution.Run` id) | already on the row (`vendor/.../invocation.ex:703`) |
| `incarnation` | the harness VM's era: a monotonic integer minted once per process lifetime, strictly higher than every earlier era | new, harness-side (below) |
| `task` | the invocation's digest identity: the row's `invocation_key` | already on the row (`invocation.ex:596`) |
| `attempt` | the claim's epoch: the row's `lease_epoch` at claim time | already on the row, read by the claiming worker |

- **session ≈ the run.** A run is the unit that owns a workspace and a sequence of steps;
  fencing per run keeps the node's high-water marks small and meaningful. Sub-runs would
  simply be distinct sessions.
- **incarnation ≈ the process era.** The point is the restarted VM: a new harness process
  must never be able to pass as the old one, and the old one's calls must be refuseable. The
  era is a small durable counter in the harness's own database, read-and-incremented once per
  executor supervision start; a restarted VM therefore holds an era strictly greater than any
  era that ran before it, and the node rejects any call whose era is below the session's
  maximum. Equality passes — it is the same VM, still alive. (A clock-based alternative is an
  open question, below.)
- **task ≈ the invocation's identity.** The vendor already makes one row per request, keyed
  and compared by `invocation_key` — the same key with the same target, arguments, principal
  and parent returns the existing row, and anything different is an
  `AshAgent.Invocation.IdempotencyConflict` (`vendor/.../invocation.ex`, the `invoke` action).
  The fence's task element reuses that identity: the node never interprets it, only refuses a
  `{session, incarnation, task}` whose attempt is not newer.
- **attempt ≈ the vendor's attempt counter.** `lease_epoch` increments under an optimistic
  lock at every claim, and only the claim's epoch may complete the row — so an old attempt's
  fence carries an old epoch and is refused by the node exactly when the row would refuse its
  completion anyway. The fence complements, never replaces, the claim secret
  (`lease_token`): the secret authorises *that an effect may run for this claim*; the tuple
  names *which attempt of which task of which session* the call belongs to.

**Authentication.** A sibling of `Harness.Execution.DigestKey`: a new host module (proposed
name `Harness.Execution.FenceKey`) deriving the bearer credential as HMAC-SHA256 over the
canonical fence serialization, keyed by a config-held secret under a versioned label
(`"harness/execution/fence/v1"`), rotated the same way — a new label invalidates every
outstanding credential at once. "Canonical" is the house rule: the four elements in a fixed
field order over their canonical string forms, the same discipline the run digest uses over
`AshAcceptance.AgentRun.canonical/1`. The node stores only the digest of the expected
credential and compares constant-time — the hiness `http.ex` scheme. The credential is
per-VM-derivable and short-lived by construction; it never rides in a URL or a log line.

**Transport.** The seam's moduledoc already fixes the node's surface: one MCP endpoint. The
fence travels with the call as structured metadata on the `tools/call` request (the flat
four-field object of hiness's `encode_fence/1` is the right shape), with the bearer
credential in the transport's authorization header. `Harness.Mcp.Client`'s injectable
transport (`client.ex:146-147`) is where a remote transport lands; the loopback daemon path
is untouched — same-VM calls need no fence (see Open questions for the boundary question this
raises).

**Enforcement on the node, in order:** bearer check first (an unauthenticated call is a 401-
class refusal, not a fence event); then the fence rules, hiness's exact ordering — duplicate
of an active or seen fence → refuse; era below the session's max → refuse; attempt not above
the `{session, era, task}` max → refuse; otherwise raise the marks and execute. The node
additionally keeps the per-fence lease TTL with renewal and abort, so a harness caller that
dies mid-effect has its half-open execution reaped instead of holding the task forever —
the same reaping guarantee the in-VM launchers get from their timeout wrapper today. All
node-side ordering state is durable (high-water marks, not a full seen-set journal — see
below), so a node restart does not forget that an era or an attempt happened.

**The typed refusal and how the invocation path reconciles it.** A refused call returns a
tagged error across the seam: `{:error, {:stale_fence, %{fence: tuple, reason: :duplicate |
:superseded_era | :superseded_attempt}}}`. The semantics are chosen so reconciliation is
trivial: a stale refusal means the node refused **before any effect** — nothing ran, so there
is nothing to settle, no `outcome_unknown`, no person woken. The mapping:

- `RunnerNode.execute` returns the tagged error to `Harness.ToolCall.Actions`;
- the dispatch layer recognises the tag and treats it as a plain transient dispatch failure
  of the claimed invocation — the vendor's own `fail` with `failure_class: :transient` and
  `error_code: "stale_fence"`, under the claimed epoch — leaving the row free for the
  legitimate attempt that superseded this one;
- the genuinely dangerous case — the node **accepted** the call and the response was lost —
  never produces this tag. It is a transport loss, the exact case the vendor's
  `mark_outcome_unknown` + `Reconciler` path exists for, and it stays there untouched. The
  design adds no new unknown-outcome path; it only guarantees the refusal case cannot be
  confused with the lost-acknowledgement case, because the refusal is typed.

This is the reason the fence must be enforced *before* the effect and the refusal must be
typed *at the seam*: everything downstream then reduces to vocabulary the invocation row
already has.

**What does not change.** The vendored invocation governance is the source of truth and is
not modified: digests over canonical forms, the approval binding, the lease epoch, the claim
secret, `outcome_unknown` settled by a person — all exactly as today. The fence is computed
harness-side from data already on the claimed row (run id, invocation key, epoch) plus the
VM's era; the node enforces ordering; completions continue to be fenced by the row's epoch.
The effects declarations (`kind`, `read_only?`, `destructive?`, `idempotent?`) keep deciding
what happens after a crash; the fence decides what happens before a duplicate send. Nothing
auto-adopts: turning a node on, rotating the fence key, and accepting the era counter are
recorded acts of a person; no induced or probabilistic mechanism selects any of it.

## What we deliberately do not adopt and why

- **Hiness's synthetic fence for unfenced calls** (`client.ex:762-782`: no tuple given →
  `"anon"/0/0/auto-…`). A missing fence on this harness is a bug or an attacker, never a
  legitimate anonymous caller: the node must refuse, not invent an identity that silently
  bypasses ordering.
- **Hiness's memory-only fence state.** One GenServer's maps forget a node restart, and a
  forgotten high-water mark re-opens the replay window the fence exists to close. The
  harness node keeps durable high-water marks (era per session, attempt per task) in its own
  store; the full seen-fence set stays in memory for duplicate detection within a life.
- **Hiness's dual transport surface** (in-VM RPC and Erlang distribution beside HTTP,
  `remote_agent.ex` moduledoc). The harness seam is one authenticated MCP endpoint; a second
  unauthenticated transport would be a second fence to maintain. One wire, one credential.
- **Lease expiry as an outcome.** The node's lease TTL reaps a dead caller's *execution*;
  it must never settle the invocation *row*. Row outcomes belong to the vendor's state
  machine — a node-side timeout produces evidence for the reconciler, never a completion.
  Adopting the node lease as authority would silently move a settlement decision out of the
  governed path.
- **The redaction wrapper** (`%H.Credentials.Redacted{}`). Useful hygiene, but the harness
  credential is a MAC-derived token held in config and never string-interpolated; adopting
  the wrapper would add a type to thread through every layer for a leak the derivation
  already avoids.
- **Hiness's workspace-writer lease, steering and compaction** — real design gaps of its
  design review, but they are session-plane concerns with their own documents; they are not
  part of the execution fence and are not smuggled in here.

## Open questions

1. **Era minting.** Durable counter (needs the harness database up before any remote call) vs
   a time-ordered token (no database dependency, vulnerable to clock steps). The counter is
   proposed; the decision belongs to whoever builds the node.
2. **Fence on the loopback daemon path?** Today's daemon cards are same-VM, so a fence adds
   nothing — but adding it now would exercise the encoding before any node exists. Cost:
   touching a hot, byte-stable path for no current failure mode. Leaning no; the remote
   transport is the right first carrier.
3. **Node-side state schema.** How much history a node keeps per session (high-water marks
   only vs a bounded recent-fence window) — a trade between replay-window size after node
   restarts and storage growth on long-lived sessions.
4. **Credential lifetime.** Derived per era (rotation = new era) vs derived per day under a
   stable era. Hiness's token is static per endpoint; the harness's digest-key precedent
   argues for versioned labels and wholesale rotation.
5. **Retry interaction.** The MCP client's one-retry-on-refused (`client.ex:49-53`) retries
   a connection refusal, which a remote transport should keep only for pre-effect refusals;
   a post-effect transport loss must surface as loss, not as a silent second send. Where
   that line sits in the remote transport's code is its own small decision.
6. **Multi-node sessions.** A run spread across two nodes shares one session id; either each
   node keeps independent marks (fine — ordering is per node) or a shared store is needed
   (heavier). The single-node start needs only the former.

## Rollout sketch

Nothing lands now. When the runner-node slice starts, in order, each step gated on the
previous:

1. **Contract first.** The fence encoder, the canonical serialization, `FenceKey`, and the
   tagged `{:error, {:stale_fence, _}}` shape — pure modules, unit-tested, no endpoint.
2. **Node enforcement.** Bearer check, fence rules, durable high-water marks, lease TTL,
   abort/reaping — landed with its tests before any harness traffic points at it.
3. **Harness-side attach.** The resolver gains its second branch; `RunnerNode.execute` builds
   the fence from the claimed row and the VM era and refuses to send without one. `InVm` and
   the loopback daemon path are untouched; runs stay byte-identical until a person flips the
   executor choice for a run lane.
4. **Reconciliation wiring.** The dispatch-layer mapping of the tagged refusal to the
   transient `fail` — with the test that proves a refused call never reaches
   `outcome_unknown`.
5. **Person decides.** Config for the fence secret, the era counter, and the first remote
   lane is accepted explicitly; nothing switches by itself. Until then the module exists, is
   tested, and serves nothing.

## Test plan

All pure and async where the house style allows; the vendor tree is never modified, and a
grep-level assertion pins that (`vendor/` diff empty in the change that adds the fence).

- **Fence derivation.** Given a claimed row (run id, invocation key, epoch) and an era, the
  tuple is exactly `{run_id, era, invocation_key, epoch}`; the canonical serialization is
  stable byte-for-byte across calls; the HMAC credential carries the versioned label, and a
  changed label changes every credential (rotation semantics, mirroring `DigestKey`).
- **Enforcement table.** For a node with marks `{era: 3, attempt: 2}`: an equal-era call with
  a fresh task passes; the same fence twice — second is `{:error, {:stale_fence, :duplicate}}`;
  era 2 (below max) refused with `:superseded_era`; attempt 2 on a live task refused with
  `:superseded_attempt`; attempt 3 passes and raises the mark; a missing fence element is
  refused before any effect.
- **Restart semantics.** A harness restart with era 4: era-3 calls refused; era-4 calls pass.
  A node restart with durable marks: era-3 still refused after the restart (the property the
  memory-only design would lose).
- **Reconciliation.** A refused call produces a row failed transient with
  `error_code: "stale_fence"` — never `outcome_unknown`, never a parked run, never a model-
  visible retry loop; the superseding attempt's completion lands normally. A simulated lost
  response after node acceptance still routes through the vendor's existing unknown-outcome
  path, unchanged.
- **Authentication.** Wrong bearer refused before fence evaluation; constant-time comparison
  exercised; the credential never appears in an error message or log payload.
- **Seam invariants.** `InVm` behaviour byte-identical (no fence required, resolver default
  unchanged); a `RunnerNode` without a fence-able row (no epoch — unclaimed) refuses itself
  harness-side without sending.
- **Reaping.** A caller that stops renewing has its node-side execution reaped at the TTL and
  the task slot freed; a later legitimate attempt of the same task then passes.
- **Suite.** Full `mix test` green with the additions; the existing tool-call and invocation
  suites untouched and green, proving the governed path is exactly as it was.
