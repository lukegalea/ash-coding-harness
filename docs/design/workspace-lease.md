# Workspace writer lease

Design source: hiness (Parlant's local coding-agent daemon; hex `hiness`, MIT) — mined for design only. It is never a dependency of this repo, and this document proposes; a person decides whether any of it lands.

## Problem

A mission workspace is a git worktree of the project checkout, and more than one writer can enter it at the same time:

- Two runs can name the same workspace as their subject. Nothing in the tree prevents `Harness.Execution.Run` rows from sharing one `subject_id`, and when a run's worker dies the vendor's `:recover` trigger re-queues it (`harness/lib/harness/execution.ex:277-280`) while the previous worker's effects may still be in flight.
- Lifecycle work — creating the worktree (which runs `mix deps.get && mix compile` and writes `_build`, `harness/lib/harness/mission/workspace_ops.ex:33-51`) and tearing it down — can overlap with a run's writes if a person re-runs the setup script while a mission is live.
- The record that was meant to hold this (`Harness.Mission.Workspace.lease`) is free text that nothing reads (below).

The result is interleaved writes to one tree: an edit from run A lands between run B's edit and its test run, and neither run can tell. The failure surfaces as wrong answers, not errors, which is the worst way for a harness to be wrong.

## Current behaviour

Verified in this tree, 2026-12-10:

- **The workspace resource.** `Harness.Mission.Workspace` (`harness/lib/harness/mission.ex:91`) carries `path`, `base`, `db_name`, `status` (`creating -> ready -> torn_down`) and a `lease` attribute — a plain `:string`, max length 64 (`harness/lib/harness/mission.ex:129-134`). `create :provision` accepts it (`:167-171`), `create :create` accepts it (`:178-189`), and **no code anywhere reads or writes it**: the only references outside the resource are the introspection field listing (`harness/lib/harness/introspection.ex:398,434`). It is free text nobody reads.
- **Creation.** The caller picks the path: the acceptance setup script lists the worktrees directory and takes the next free number, `worktrees/<mission_key>-<n>` (`harness/priv/p3/workspace_setup.exs:78-84,126-135`), then creates the record with `action: :create` (`:139-146`). The action's change `Harness.Mission.Workspace.Changes.Worktree` (`harness/lib/harness/mission/workspace_changes.ex:9-52`) calls `WorkspaceOps.create_worktree/3`, which runs `git worktree add -b ws-<basename>`, symlinks the vendor clones and `harness/deps`, then compiles under a 15-minute cap (`harness/lib/harness/mission/workspace_ops.ex:33-51`, cap at `:44`). An existing `ready` record whose directory still stats is reused instead (`harness/priv/p3/workspace_setup.exs:76-113` — the ghost check). Nothing serialises two creators aiming at one path; the second `git worktree add` fails on the existing directory, and that git error is the only fence.
- **Teardown.** `update :tear_down` (`harness/lib/harness/mission.ex:190-197`) runs `Workspace.Changes.TearDown` (`workspace_changes.ex:54-92`), which stops the worktree's daemon, `git worktree remove --force`, deletes the branch and drops the per-workspace database — best-effort, logged, never fatal; the record moves to `torn_down` regardless.
- **Writers on the run plane.** Every tool that mutates the tree dispatches through the governed Invocation path (`AshAgent.Invocation`: arguments and digest committed before execution). The dispatch resolves the worktree from the run's subject — run → `Harness.Mission.Workspace` → `path` — in `Harness.ToolCall.Actions.workspace/1` (`harness/lib/harness/tool_call/actions.ex:187-221`, subject allowlist at `:256`). The mutating tools are the `kind: :edit`/`:execute` actions and `run_tests` in the effects block (`harness/lib/harness/tool_call.ex:506-529`): `ash_edit`, `kit_edit`, `kit_write`, `kit_shell`, `kit_test`, `kit_diagnostics`, `kit_edit_symbol`, `kit_edit_section`, `kit_edit_json`, `kit_rewrite`, plus `run_tests` (`read_only?: false` — it writes `_build`). Reads (`read_file`, `list_files`, `kit_read`, `kit_grep`, `kit_glob`) are harmless under concurrency.
- **What exists that is *not* a writer lease.** `Harness.Mission.Lock` (`harness/lib/harness/mission/lock.ex:17-44`) pins *artifact content* — code SHA, model profile, eval suite, policy — with SHA-256 digests (`:133-135`); it pins what a run sees, never who may write. The vendor's run-level lease (`lease_expires_at` on `Harness.Execution.Run`, `harness/lib/harness/execution.ex:219-243`) fences the *step loop* within one run; it says nothing about which run may touch the worktree. `Harness.Daemons.Pool` (`harness/lib/harness/daemons/pool.ex:3-23`) keys one daemon per worktree path in a monitored in-memory registry, but a daemon serves model cards; it is not the tree writer.
- **Path normalisation.** The ops canonicalise paths with `Path.expand/1` — the traversal guard in `read_file` expands the base and the resolved path before the prefix check (`workspace_ops.ex:188-204`), and `list_files` expands the same way (`:222-223`). That is the normalisation a lease key should reuse.
- **Shells.** Every shell here is `System.cmd` under a `timeout -k` cap (`workspace_ops.ex:373-411`; test runs capped at `timeout -k 60 900`, `:325`). Writes are bounded in time; a wedged writer eventually dies — but nothing stops a *second* writer from starting before then.

## The hiness mechanism

hiness solves exactly this for its own workspaces: per-workspace *mutating tool* leases keyed by the working tree, held by monitored processes (`/tmp/ach-plan/hiness/lib/h/workspace_lease.ex`).

- **Key.** `@type workspace_key :: {env_id :: String.t(), cwd :: String.t()}` (`workspace_lease.ex:11`); the moduledoc states the intent: "concurrent coding runs do not clobber the same working tree while keeping separate execution environments isolated" (`:1-8`). Normalisation happens at the boundary: a bare path becomes `{"host", Path.expand(cwd)}`, a remote pair gets trailing-slash trimmed (`normalize_workspace_key/1`, `:248-258`) — so every caller spelling collapses to one canonical key.
- **Holder.** A `holder_key` term (normally `{session_id, conversation_id}`; a review save briefly holds `{session_id, :file_review, ref}`, `:13-15`) plus the holder *pid* — the lease is granted to a process, not a name (`acquire/4`, `:30-39`).
- **Acquire.** `acquire/4` returns `:ok` or `{:error, {:workspace_busy, existing_holder_key}}` (`:30-39`). The handler (`:76-106`) covers four cases: free → grant; same holder re-acquiring → re-grant with a fresh lease id; another holder alive → busy; another holder whose pid is **dead** → revoke and grant to the caller (takeover on death, `:122-129`). Granting monitors the holder pid and mints a random lease id (`grant_lease/4`, `:184-204`).
- **Death.** `handle_info({:DOWN, ...})` (`:164-183`) frees the lease the moment the holder process dies and hands the lease to the first waiter — no TTL, no polling; the monitor is the expiry mechanism.
- **Waiters and hand-off.** `acquire_or_wait/5` (`:41-49`) registers a *monitored* waiter and answers `{:waiting, holder, lease_id}`; on release or death the head waiter is granted and sent `{:workspace_lease_granted, token}` (`handoff/2`, `:230-247`). `stop_holder/5` (`:50-56`) lets a waiter request that the current owner be asked to stop — it sends a message to the holder pid, it never force-clears a live lease. `current?/4` (`:57-64`) lets a caller confirm it still holds the lease it thinks it holds; `release/3` (`:65-73`) releases and triggers hand-off.
- **What it does not do.** There is no durable lease: the state is one GenServer's memory (`init/1`, `:86-89`). If the whole VM dies, the leases die with it, and nothing fences a writer in a *different* VM. There is also no tie-in to any persistence or governance layer — it is pure coordination.

## Proposed design

One new GenServer on the harness's supervision tree, one pure key module, and three integration points. The in-memory manager fences writers *within the harness VM* — which is where the run plane writes from. Lifecycle actions get a durable, convention-fitting guard in addition, because their callers are separate VMs (mix-run scripts). The `Workspace.lease` attribute becomes the audit mirror; it still gates nothing.

### Modules

- `Harness.Mission.WorkspaceLease.Key` — pure. `canonical(path)` applies `Path.expand/1` (the ops' own normalisation, `workspace_ops.ex:192,223`); `key(path, env_id \\ "local")` returns `{env_id, canonical}`; `digest(key)` returns `"sha256:" <> lower-case hex` over `env_id <> "\n" <> canonical` (same digest style as `Harness.Mission.Lock.sha256/1`, `lock.ex:133-135`). No I/O, no clock, trivially testable.
- `Harness.Mission.WorkspaceLease` — GenServer, added to `Harness.Application`'s children next to `Harness.Daemons.Pool` (`harness/lib/harness/application.ex`, children list). Same architectural position as the pool: the in-memory source of truth while the harness is up (`pool.ex:9-11`). State per key: `%{holder_key, pid, ref, lease_id, acquired_at}`. API:
  - `acquire(key, holder_key, holder_pid)` → `:ok | {:error, {:workspace_busy, holder_key}} | {:error, {:lease_stale, holder_key}}`. Fail-fast, no queue. Monitors the holder (`Process.monitor`), mints a random lease id (an identity, so random is right; the *key* is what carries a digest).
  - `release(key, holder_key)` → `:ok`, demonitor and free. A release by a non-holder is a no-op, never an error.
  - `current?(key, holder_key, lease_id)` → `boolean()`.
  - `hand_off(key, from_holder, to_holder_key, to_pid)` → `:ok | {:error, term()}` — atomic planned transfer: revoke and grant in one handler run, so there is no window where the tree appears free. Reserved: no current caller needs it (see "Deliberately not adopted"); it exists because a planned transfer must not be expressible as release-then-race.
  - `force_release(key)` → `{:ok, previous_holder_key}` — operator-only takeover of a *live* holder (see failure modes).
  - On every grant and release, best-effort write the mirror (below).
- No new Ash resource. The durable side reuses the existing row.

### State and the mirror

`Workspace.lease` (`mission.ex:129-134`) is rewritten by the manager at acquire and release as a short versioned string (for example `"lease-v1:" <> 16-hex of Key.digest <> ":" <> lease_id` — fits the 64-char constraint). It is an audit record of who held the tree last, useful after an incident; **it is never read as a gate**. The honest gate for "is the holder alive" is the monitor; a database column cannot prove liveness, and pretending otherwise would manufacture stale leases. On harness restart the manager starts empty; the first acquirer wins; the mirror keeps the previous holder's string until overwritten.

### Ownership: who holds, and when

A lease is acquired *before any writer enters* and covers the write, not the whole run:

1. **Mutating tool dispatch.** In the dispatch path that resolves the workspace (`tool_call/actions.ex:187-221`), after the governed invocation row is committed and before the effect runs, the mutating actions (`read_only?: false`, `tool_call.ex:506-529`) acquire `{env_id, canonical path}` with `holder_key = {run_id, invocation_id}` and `holder_pid = self()` (the process executing the effect). Release in all settle paths, including tool-failure encodings. Reads skip the lease: concurrent readers are safe, and gating them would serialise harmless calls. The lease bracket sits *inside* the invocation bracket — a call interrupted before its row committed never held the lease, and one interrupted after is settled by the vendor's reconciliation (repeatable → requeued and re-acquired; otherwise `outcome_unknown` for a person), exactly as today.
2. **Workspace create.** `Workspace.Changes.Worktree` (`workspace_changes.ex:9-52`) acquires before `WorkspaceOps.create_worktree/3` and releases after the change returns — the compile cap (15 minutes, `workspace_ops.ex:44`) bounds the hold. The creating process is the holder; a script VM holds its own manager instance, which is why the durable guard below also exists.
3. **Workspace tear-down.** `Workspace.Changes.TearDown` (`workspace_changes.ex:54-92`) acquires before `WorkspaceOps.teardown/3` and releases at the end. A holder that dies mid-teardown releases via DOWN; the teardown's best-effort semantics are unchanged.

**Durable cross-VM guard for lifecycle.** Script VMs (`mix run priv/p3/workspace_setup.exs`) and the serving harness are separate BEAMs sharing one Postgres, so an in-memory manager in one cannot fence the other. The lifecycle actions therefore gain what the tree already trusts: a precondition on `:create` and `:tear_down` that refuses when another *live* (`status != "torn_down"`) workspace row already claims the same canonical `path`. Today nothing stops two rows with one path (`mission.ex:91-166` — uuid primary key, no identity on `path`); git's own "already exists" error is the accidental fence. The row-lifecycle precondition turns that accident into a declared rule that works across VMs and restarts, with no new infrastructure. It also subsumes the ghost case the setup script already special-cases (`workspace_setup.exs:91-113`).

### Conventions honoured

- **Governed Invocation path.** The lease is in-memory bookkeeping, not an effect on the world: it declares nothing in any `effects` block and creates no invocation row. It rides inside the existing governed brackets (effects declarations at `mission.ex:208-215` and `tool_call.ex:506-529` are unchanged).
- **System.cmd only for shells.** The manager spawns nothing; it monitors. All tree writes still go through `WorkspaceOps`' capped `System.cmd` shells (`workspace_ops.ex:373-411`).
- **Pure functions with digests over canonical forms.** `Key.canonical/1`, `key/2`, `digest/1` are pure; the digest follows the repo's lower-case-hex SHA-256 convention (`lock.ex:133-135`).
- **Nothing auto-adopts.** A dead holder's lease is *freed* (bookkeeping of a fact — the process provably no longer exists), never *adopted*; a live holder is never displaced except by the explicit operator call; restart re-adopts no mirror state.

### Failure modes

- **Holder death (process).** `DOWN` on the monitor frees the lease immediately; the next acquirer wins. An invocation the dead holder had in flight settles as it does today (reconciliation or `outcome_unknown`); the lease does not change that story, it only stops the *next* writer from racing a corpse's successor.
- **Holder death (whole VM).** In-memory state is gone; the manager restarts empty; the first acquirer after restart wins. The worktree itself may hold a half-applied change — that is the existing `outcome_unknown`/person story, unchanged by this design, and the mirror names the holder that was last seen.
- **Stale lease (hung holder).** All holder writes are `timeout -k`-capped shells (`workspace_ops.ex:325,393,403`), so a hang ends on its own. A TTL (`acquired_at` + configurable hold cap, default above the longest legitimate hold — the 15-minute compile cap is the current maximum) marks a lease `:expired`: further `acquire/3` calls report `{:error, {:lease_stale, holder_key}}` instead of silently granting a second writer onto a tree the first may still touch. Expiry informs; it does not transfer ownership.
- **Takeover.** Only `force_release/2`, callable from an operator path (an owner-authorized action or a mix task), never from the tool loop or a proposer. It demonitors, frees, and returns the displaced holder key so the operator can see who they displaced. A person decides.
- **Hand-off.** `hand_off/4` is atomic and explicit; the old holder must be current (`current?/3` holds) or the call fails. No queue, no automatic succession.
- **Busy.** A mutating dispatch on a busy workspace fails fast with the busy holder key, encoded as a tool failure for the model — the same degradation path the dispatch already uses for workspace-unavailable (`tool_call/actions.ex:196-203`). The model can retry later in its turn; a person reading the run sees *who* held the tree.

## What we deliberately do not adopt and why

- **The waiter queue and reserved signalled hand-off** (`acquire_or_wait/5`, `stop_holder/5`, the `{:workspace_lease_blocked, ...}` / `{:workspace_lease_granted, token}` protocol, `workspace_lease.ex:41-56,107-126,184-190,230-247`). Queueing a mutating write so it fires automatically when the lease frees turns a busy signal into an unattended auto-effect — against the house rule that nothing auto-adopts and a person decides. Fail-fast keeps the decision with the caller (the model retries, or a person intervenes). If liveness later demands a queue, hiness's monitored-waiter shape is the pattern to copy — with the grant still gated behind a governed invocation, not fired from the manager.
- **The session-flavoured holder vocabulary and its special case** (`{session_id, conversation_id}`, and the `{session_id, :file_review, ref}` holder that `stop_holder/5` declines to signal, `workspace_lease.ex:13-15,127-144`). Those encode client-session concerns this harness keeps out of the run plane. Our holder is `{run_id, invocation_id}` or the lifecycle process — facts the governed rows already carry.
- **Remote-path normalisation** (`normalize_remote_cwd/1`, `workspace_lease.ex:252-258`). There is no remote execution env in this tree yet; `Path.expand` is the whole story. The `env_id` half of the key is reserved (constant `"local"`) so the remote-executor seam can adopt the lease without reshaping the key — nothing remote is fenced today.
- **A durable lease table with heartbeats as the primary mechanism.** It would fence cross-VM writers uniformly, but it replaces exact monitor-death with TTL guessing, adds heartbeat traffic and a second resource, and its only beneficiaries are the rare human-driven lifecycle scripts, which the row-lifecycle precondition covers. If a future durable host (the planned runner-node work) needs multi-VM run-plane writers, a durable lease table becomes the right second layer — proposed then, not now.

## Open questions

- **TTL default.** Must exceed the longest legitimate hold (today the 15-minute create/compile cap, `workspace_ops.ex:44`); the right default (30 minutes? an hour?) and whether the cap belongs in config or `Application.get_env` with a test override.
- **Does the per-worktree daemon write the tree?** The pool runs one `ash_agent.serve` daemon per worktree (`pool.ex:3-23`); if its own tool surface can mutate the worktree, it is an unfenced writer outside the harness VM and needs either the durable precondition extended to it or a fence of its own. Verify before claiming coverage.
- **Bench arms.** The A/B bench gives each arm its own worktree, so it does not need the lease; enforce uniformly anyway (cheap) or exempt explicitly?
- **Mirror retention.** Should the torn-down record's last `lease` string survive teardown as provenance, or is clearing it at release cleaner?
- **`run_tests` classification.** It is declared `kind: :read, read_only?: false` (`tool_call.ex:510`); the design fences it as a writer. Confirm no caller depends on running tests in a worktree another run holds.

## Rollout sketch

Each step keeps `mix compile --force` clean and `mix test` green, is committed separately, and is pushed only after a person reviews — this document proposes; the adopt/not-adopt call is theirs.

1. **Pure key module + manager, no callers.** `Key` and the GenServer with unit tests (busy, death, release, current?, hand-off, stale, force_release). Nothing in the tree changes behaviour.
2. **Wire the run plane.** Mutating dispatch acquires/releases inside the governed bracket; reads untouched. New dispatch tests: busy encodes a tool failure carrying the holder key.
3. **Wire lifecycle.** The Worktree and TearDown changes acquire/release; the row-lifecycle precondition lands on `:create`/`:tear_down`; the setup script's ghost handling can lean on it but keeps working unchanged.
4. **Mirror + operator path.** The manager writes `Workspace.lease`; an owner-authorized takeover action (or mix task) exposes `force_release/2`; introspection picks up the field it already lists (`introspection.ex:434`).
5. **Record.** One paragraph in the workspace docs: what fences what, and that a lease gates this VM's writers, not the filesystem.

## Test plan

- **Pure key tests (async).** `canonical/1` collapses `worktrees/k-1`, `worktrees/k-1/` and a relative spelling to one key; `digest/1` is stable, 64 lower-case hex characters, and differs when `env_id` differs. No I/O, no clock.
- **Manager tests (supervised).** Start under `start_supervised!`:
  - First `acquire/3` is `:ok`; a second holder is `{:error, {:workspace_busy, first}}`; the first holder re-acquiring is `:ok` with a fresh lease id.
  - Holder death: spawn a process that acquires, then `Process.exit` it; the next `acquire/3` succeeds without waiting for any TTL.
  - `release/2` by a non-holder is a no-op; by the holder frees the lease; `current?/3` is true only for the current holder/id pair and false after release, after hand-off, and after death.
  - `hand_off/4`: old holder loses currency and the new one holds it in the same handler run — a `current?` probe from a third process never observes a free window.
  - Stale: an acquired lease with the hold cap forced to zero reports `{:error, {:lease_stale, holder}}` on the next acquire, and `force_release/2` still names the holder.
  - `force_release/2` on a live holder returns the displaced holder key and the next acquire succeeds.
  - Mirror: acquire and release write the versioned string (format-pinned assertion on the prefix and the key digest portion); a torn-down-free release clears it.
- **Dispatch integration (supervised; the run plane).** With a lease held by a dummy holder process, a mutating tool dispatch on that workspace yields the busy tool failure whose text names the holder key; a read dispatch on the same workspace succeeds. Release the dummy and the mutating dispatch proceeds.
- **Lifecycle integration (database-backed).** Two `:create` calls with the same canonical path: the second fails the row-lifecycle precondition (and creates no second worktree); `:tear_down` frees the path and a following `:create` on the same path succeeds. The script's existing reuse path (ready record, directory present) still reuses.
- **Red lines, after wiring.** No module outside `Harness.Mission.WorkspaceLease*` and the two change modules references the manager; no new `effects` entries; `grep` confirms the manager spawns no processes and runs no `System.cmd`. Full suite green with the added tests; the workspace ops and missions suites unchanged and green.
