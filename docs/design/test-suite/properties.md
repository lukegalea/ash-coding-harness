# Property and stateful tests (`test/properties`)

Siblings: [`contracts.md`](contracts.md), [`lint.md`](lint.md), [`engine.md`](engine.md).

## What

`stream_data` (`{:stream_data, "~> 1.0"}` in `mix.exs`; already in `mix.lock`, and
`ash` requires it in every environment) drives pure property modules and one
concurrent one **in the gate**, and a stateful run machine **nightly**. Every module
opens with what it is for.

| Module | What it says, for every generated input |
|---|---|
| `Harness.Edit.RebaseProperties` | **Convergence:** N non-overlapping sibling edits of one file, applied one after the other in any permutation, each call holding any digest of the chain, are rebased over exactly the edits applied since its digest, in order. Near misses built from a group that rebases by one change each (a damaged chain, another turn, an overlap, an ambiguous or missing selector, `replace_all`, mixed selector kinds, no call identity) are each refused for the intended reason. |
| `Harness.Edit.PathLedgerProperties` | **Concurrent, through the real kit** (`InVm` → `Kit` → `PathLedger` → `Rebase` → the mechanism → the file system): one task per call, all released by one message so they overlap as a turn's jobs do. Every call lands, the file is the fold of the `ok` results, and a digest is never accepted twice. The interleaving is the scheduler's, so each claim is written to hold for every interleaving and a red run is a defect. |
| `Harness.ToolCall.CastProperties` | For every string the model can send as `new_text` (empty, whitespace of every width, text, multi-byte, NUL, glued): the Ash cast never turns it into `nil` and never changes it; a missing or null one stays missing; the router takes it as the replacement; through the kit the file ends up with exactly those bytes and an empty one deletes. For every string sent as `kit_write`'s `content` (NUL aside: the vendor refuses it before the cast): the file is exactly the content, including the empty file. |
| `Harness.Mission.ChecksProperties` | For every byte string (arbitrary bytes, and strings built from NUL, lone continuation bytes, truncated multi-byte sequences, a quote and a backslash, with filler sized to put the output cap before, at and after a character boundary), what a check prints reaches the verdict as valid text within the cap. |
| `Harness.Loop.ResultShapeProperties` | The dispatch envelope comes back whole from every shape the journal stores: the bare text, and the invocation's stored `{"value": "<json string>"}` written with the vendor's own digest writer. |
| `Harness.Properties.RunMachineTest` (**nightly**) | A model of a run's life (`queued`, `waiting`, `running`, terminal, and the invocations of each turn) beside the real run, driven by generated command sequences (step, execute, a claim that dies, an expired lease, recover, cancel, a deadline). The machine stops at the first divergence and prints the shrunk sequence. |

`Harness.Properties.ReapDeadlineTest` (in the gate) is the example behind the
stateful finding below, kept so the one it found stays found. Shared pieces:
`test/support/properties.exs` (`Harness.Properties.plan/3`: the seed and run count
of a property) and `test/support/run_machine.exs` (a published agent version with
one tool, a workspace row, and a scripted model that counts its replies).

## Found by the stateful machine: the reaper left the reaped run's tool calls `ready`

First nightly run, shrunk to three commands: a run with one tool call is stepped
(`waiting`, the call `ready`), its deadline passes and the reaper ticks.

    the run diverged from its model after :deadline
    commands so far: [:start, :step, :deadline]
      - invocations %{"t1c1" => :ready}, model says %{"t1c1" => :cancelled}

The vendor's contract (`AshAgent.Run.Changes.CancelInvocations`: a run that ends
without finishing cancels its tool calls that have not started) holds for
`request_cancel`, for a failed `record_step` and for `decide`; the **host's**
`:reap_deadline` action lacked the change. A run reaped past its deadline while its
calls waited for a worker kept them `ready`: their `:execute` jobs would still run
the tool, writing into the workspace of a run that had already failed (a mission
worktree the evaluator is about to read). Fixed here:
`change(AshAgent.Run.Changes.CancelInvocations)` on `:reap_deadline`. `RunInvariants`
could not see it: `:terminal_open` only looks at `completed` runs.

## How to run

```sh
cd harness
mix test test/properties                      # the gate's share: fixed seed, 40 to 500 examples each
mix test --include nightly test/properties    # everything deep: every property at 500 examples under ExUnit's seed, plus the run machine
mix test --only nightly                       # only the nightly-tagged: the run machine
scripts/properties-nightly.sh [seed]          # the same, own database, optional seed
```

- **The gate** runs `test/properties` in the default `mix test`. Every property uses
  a constant `initial_seed`, so the same cases run on every host on every run: a red
  gate is a defect, never a roll of the dice.
- **The nightly** reads the switch off ExUnit's own configuration (`--include
  nightly`), not off the process environment: 500 examples and ExUnit's seed, which
  each property prints (`[properties] Cast: missing stays missing: seed=805252
  max_runs=500`). A failure prints the shrunk case; **replay by seed**:
  `mix test --include nightly test/properties --seed N`. A nightly failure is replayed
  by its seed before it is called anything, and never retried.
- `test_helper.exs` excludes `nightly: true` and `engine: true` by default (one list,
  `on_demand`).
- `.formatter.exs` gains `locals_without_parens` for `check all` and `property`
  (stream_data's own export cannot be imported: the dependency is not in every Mix
  environment's formatter view).

## Evidence in this tree

Unmutated: the gate is green with the properties and the reaper example in it, and
the nightly pass (the properties at 500 examples under seed 805252, plus the run
machine) is 28 passed. Re-run when this layer was added, with the code under test
edited and restored from a backup:

| Mutation | Result |
|---|---|
| `:reap_deadline` without `CancelInvocations` (the defect the machine found) | the reaper example is red: the unstarted calls are `[:ready, :ready]`, expected `[:cancelled, :cancelled]` |
| `allow_empty?: true` removed from `apply_edit`'s `new_text` | three `CastProperties` properties are red (the empty replacement survives the cast; the router takes it; through the kit it deletes) |
| `trim?: false` removed from `kit_write`'s `content` | the write property, the trailing-newline and indent examples and `AshCastTest` are red (the file loses its newline and first-line indent) |

Mutations of the rebase rules, the path lock, the checks output and the result
shape were not re-run here.

## Flake controls

- **Fixed seeds in the gate**; the nightly's seed is printed first and replays
  exactly (every generator is driven by it). No retries anywhere.
- **No sleeps as synchronisation.** The concurrent properties park every task on a
  `receive` and release them with one message; each wait has an upper bound (30 s)
  and a timeout is a failure.
- **Hermetic.** No `System.get_env`; no env mutation in an async module
  (`RunMachineTest` and the reaper example are `async: false` and restore
  `Harness.AgentRuntime` in `on_exit`); scratch space only through
  `Harness.TestTmp`; the run fixtures delete every row they wrote.
  `Harness.Lint.SuiteHygieneTest` passes over these files.
- **Honest oracles.** The rebase near misses are built from a group that rebases by
  one change each, and the control property says the undamaged group does; the cast
  and result-shape oracles are written from the contracts, not from the code under
  test; the machine's model is written from the vendor's documentation of the state
  machine, not from what the code does, which is how it found the reaper.

## What remains uncaught

- **No worker consumes a job** in the stateful machine, so it cannot see a lost
  wake-up or a dead sweep (`engine.md` covers the first; a chaos layer would cover
  kills).
- The machine drives one run at a time, `glob` calls only: no failed or rejected
  invocation, no stall, no tool that raises, no budget wait, no review, no repair
  turn, no compaction, no mission envelope.
- The concurrent properties edit text (`old_text`, `new_text`) only; structured
  selectors are exercised through `Rebase.decide/5`'s decision, not through the kit
  under concurrency, and the lock's timeout is not generated.
- A property explores 40 to 500 cases of a fixed seed in the gate: a bug that needs a
  rarer input waits for a nightly seed.
- Only the text arguments of `kit_write`, `kit_edit` and `apply_edit` are generated through the
  cast end to end; the sources of a symbol or section edit and `ash_edit`'s `body` keep their bytes
  by the same constraint (`AshCastTest` lists them) but are not driven through their tools here.
