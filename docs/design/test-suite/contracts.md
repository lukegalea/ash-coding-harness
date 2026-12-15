# Vendor contract tests (`Harness.Contracts.*`)

Companion: [`lint.md`](lint.md).

## What

One test module per vendor boundary the harness's correctness stands on, each
opening with `pins/0`, the version or commit it was written against.
`Harness.Contracts.PinsTest` compares every declared pin with `mix.lock` (hex), the
compiled application version, and the `vendor/PINS.md` table (vendored checkouts)
and **fails when they differ**, naming the contract module to update: read the
dependency's changelog, re-run `mix test --only contract`, fix what moved, then
update `pins/0`. A bump of `mix.lock` or `PINS.md` becomes a deliberate act with a
checklist. `PinsTest` also fails when a dependency in its required list
(`ash ash_agent ash_oban oban req_llm`) has no contract module.

| Module | Pin | What it characterises |
|---|---|---|
| `AshAgentTest` | `ash_agent` (vendor SHA) | `Stepper.due/3` is `needs_step` at queued, waiting-open, waiting-final and completed; `claim_step` defaults to 300 000 ms and `Stepper.step/3` refuses a `lease_for` option (so `StepLease` is the only way a call outlives the lease); `record_step` is fenced on `lease_epoch` and `step_seq`; `Wake` runs inside the invocation's transaction; `prepare_messages/2` must hand the stepper `%ReqLLM.Message{}` structs.; an `executing` invocation is claimed again after its lease expired only when its tool is repeatable (reads and searches: yes; `shell`, `run`, `test`, `diagnostics`: never), and a row whose lease has not expired is claimed by nobody |
| `AshObanTest` | `ash_oban` | every trigger's scheduler job is `unique [period: :infinity, states: :incomplete]` and `:incomplete` includes `:executing` (the premise of `SchedulerRescue`); the step worker is not unique while executing. |
| `ObanEngineTest` | `oban` | the real engine's unique insert takes `pg_try_advisory_xact_lock`: the second of two overlapping transactions is answered `conflict?: true`, `id: nil`, and nothing is inserted (the lost-wake-up mechanism, `docs/design/parked-runs.md`).; `Oban.Lifeline` puts an `executing` row older than `rescue_after` back to `available` by age alone, leaves a younger one, `discards` one on its last attempt, and a discarded orphan stops blocking the unique re-insert an available one keeps blocking |
| `ReqLLMTest` | `req_llm` | `Context.*` constructors return `%ReqLLM.Message{}` with typed parts; `ToolCall.new/3`; `StreamChunk` constructors; the `StreamResponse` fields scripted models and `GuardedReqLLM` build; `classify/1`; and that every leaf error module of the pinned `req_llm` has a harness `FailureClass`. |
| `AshCastTest` | `ash` | what `Ash.Type.String` does to a tool argument (`""`, `" "`, `"x \n"`, `"  x"` under default, `allow_empty?`, `trim?: false`); the text that lands in a file (`kit_write`'s `content`, an edit's `old_text` and `new_text`, a symbol's or section's source) keeps its bytes, the replacement and the file content may be `""`, and an identifier is still trimmed. |

The vendor-side rows are characterisations, not mutations of the vendor (the
clones are shared): they pass today and go red when the pin moves **and** the
behaviour with it. What they cannot do is catch a vendor change with the pin
untouched, which `PinsTest` makes loud on the next bump instead.

## Decisions worth knowing

- **No vendor `HEAD` check.** `PinsTest` does not compare the vendor clone's git
  `HEAD`: the gate script puts every vendor at the `PINS.md` SHA by construction,
  and bench and agent worktrees borrow whatever clone the host has, so the check
  would turn a green suite red where the suite is used.
- **The compaction vendor half is pinned by source, not by behaviour.** The
  stepper's acceptance predicate is private and a run's runtime cannot be swapped
  per test, so three patterns on the vendored `stepper.ex` fail when the rule or
  the failure code moves. The behavioural half (the real runtime, a compaction
  summary in the answer) is in the same test.
- **`ObanEngineTest` needs no second Oban.** It takes the running (manual)
  configuration and flips `testing: :disabled` on the struct for the call, so the
  real engine path runs on the suite's repo, with two connections. The lock is a
  try lock, so nothing waits.

## How to run

```sh
cd harness
mix test --only contract    # all five modules + PinsTest (PinsTest cannot run alone: it reads the other modules)
mix test test/contracts     # the same, by path
```

They are in the default `mix test`. Tag: `@moduletag :contract`.

## Findings of the first run

1. **`ReqLLM.Error.API.SchemaValidation` had no failure class.** It fell to the
   vendor's default, `:unclassified`, which retries until the run's deadline.
   Fixed: `{:indeterminate, "schema_validation"}` in
   `Harness.AI.ReqLLMFailureClass`, the same class as an unparseable answer.
2. **Fixed: the cast trimmed the text the model wrote into files.** Ash's string cast
   trims every tool argument that does not say `trim?: false` and turns `""` into `nil`
   unless `allow_empty?`. `kit_write` with `content: "  def x, do: 1\n"` arrived as
   `"def x, do: 1"` (no file written through the tool ended in a newline), `kit_write`
   with `content: ""` was rejected (no empty file), and the zoo `kit_edit`'s
   `new_text: ""` was a missing argument. The arguments that hold text that lands in a
   file now say `trim?: false`, and `allow_empty?: true` where the empty string is a
   value (a file's content, the replacement of a snippet); paths, names and selectors keep
   the default. `AshCastTest` names both sets, so a new text argument is a conscious
   edit of one list, and `CastProperties` drives them through the router and the kit.
3. **Compaction cannot fire in a plain single-prompt run** (read from
   `Compaction.plan/2`, not measured in a run): turns start at user messages, a run
   journals one user prompt, and the last turn is always kept, so there is no span
   to summarise unless the run carries repair or self-check user turns. The flags
   are off by default.

## Flake controls

Deterministic: no clocks as synchronisation, no sleeps. The engine tests use two
real connections and one `Task.await` with an upper bound after the other side has
been told what to see. Hermetic: application config only, no `System.get_env`,
scratch directories through `Harness.TestTmp`, and every row a test creates is
deleted in `on_exit`.
