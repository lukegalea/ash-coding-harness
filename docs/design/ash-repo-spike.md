# `ash_repo` spike: declared repository operations

Issue #233. Throwaway spike on one branch; no `ash_*` package is cut yet. Code:
`harness/lib/harness/spike/repo.ex`. Proof: `harness/test/harness/spike/ash_repo_spike_test.exs`.

## Question

Can repository operations be declared so an agent calls named operations
(`change.open`, `change.rebase`, `gate.run`, `promote`) while deterministic code
composes git and forge commands — and does that shape survive contact with the
landing machinery that already exists (`Harness.Drive.Integration`, `Checkout`, the
acceptance record and the judging-test guard)?

## What the spike built

**Declaration.** `.harness/repo.json` at the checkout root declares `provider`, `org`,
`repo`, `default_branch` and `gate`. `Harness.Spike.Repo.load/1` reads it from a real
checkout, validates the fields and loads the existing `harness.repo.yml` environment
contract through `Harness.Drive.Contract` (no second contract parser and no second
storage).

**Named operations over Drive.** No agent calls git:

| Operation | What it composes |
|---|---|
| `change.open(repo, task, opts)` | Parses the task, checks its `test:` equals the declared gate, calls `Drive.submit/2`, and returns a change handle (run id, checkout path, base, task). |
| `accept_change(change, opts)` | Reads the diff digest when not supplied and calls `Drive.decide(:accept, ...)`, keeping the existing signature/acceptance record as the only acceptance state. |
| `change.rebase(repo, change, opts)` | Calls `Drive.land/2` with the declaration's `default_branch` as the base branch: rebase, candidate gate, base gate, stale/dirty/overwrite refusals, signature check, branch advance and landing receipt. Returns a `Landing` value carrying the commit, branch and receipt. |
| `gate.run(repo, dir)` | Runs the declared gate command in a directory through `Harness.Mission.Checks.run/2`. |
| `promote(repo, landing, forge: fun)` | Re-verifies the landing receipt against the landed commit, builds a pull-request request from the declaration and receipt, and hands it to an injected forge sink. It has no merge call, never pushes, and refuses without a sink. |

## Go / no-go

**Go.** The declaration surface covers the landing flow's needs without agent-visible
git, and the acceptance/judging state stays in one place. The spike adds no table, no
digest and no acceptance state; it reuses `Harness.Drive.Acceptance`,
`Harness.Drive.Landing`, the task criteria lock and the existing receipt.

These three faults are already fixed on main; the tests below are regression proofs
through the named operations, not live reproductions. Evidence, all through the named
operations rather than calling `Drive.land/2` directly
(`mix test test/harness/spike/ash_repo_spike_test.exs` — 5 passed):

1. **Declaration and gate binding.** A real checkout's `.harness/repo.json` and
   `harness.repo.yml` load; a task whose `test:` disagrees with the declared gate is
   refused before submit.
2. **One scripted change, end to end.** `change.open` -> scripted work in the checkout
   -> `gate.run` -> step/accept -> `change.rebase` -> `promote` to a fake sink. Main
   moves, the checkout is released, the receipt records gate `ran` and base gate `red`,
   and the promote request carries repository/base/commit/run id with `merge: false`
   and no merge side effect. Promotion before landing and promotion without a sink are
   refused.
3. **Landing review finding 1 (base gate leaves a file strands nothing).** A task whose
   gate writes a file and fails on base lands through `change.rebase`; main moves, the
   file is present, and no `land-gate-*` worktree is left.
4. **Landing review finding 2 (owner's checkout goes stale).** After `change.rebase`,
   the owner's checkout has `HEAD == main == landed commit`, a clean status, and a later
   ordinary `git commit -a` in that checkout keeps the landed file.
5. **Landing review finding 4 (a commit added after acceptance).** A commit made in the
   worktree after acceptance is refused by `change.rebase` (`accepted digest no longer
   matches`); main does not move and the worktree remains.

## Measured leaks and limits

These are the places the declaration still leaks or leaves ownership outside itself;
they are the next slice if the package is cut:

1. **The gate is still named twice.** The task front matter requires `test:` today, so
   `change.open` refuses a task whose `test:` differs from the declared gate rather
   than synthesizing the task from the declaration. There is one decision (the
   declaration wins by refusal), but two places to write the command.
2. **`change.rebase` is the whole landing, not a pure rebase.** It maps onto
   `Drive.land/2`, which runs rebase + candidate gate + base gate + branch advance +
   cleanup + receipt. A conflict returns Drive's continuation-run id as data. If the
   package needs a pure `rebase` separate from `integration.land`, the Drive internals
   need that split.
3. **`promote` is request-only.** The spike has no forge adapter, push, branch
   creation, PR number or merge; its sink is injected by the caller. The request still
   speaks git vocabulary (commit, base, head ref) for a forge to act on. A real
   `Drive.promote` still needs the forge contract and Luke's write-token approval.
4. **Branch policy ownership is still host-side.** The declaration supplies the
   default branch as `base_branch`, but `landing_to_main`/signature policy and the
   `:default_branch` host setting remain `Harness.Drive.Integration`'s. The package
   would need to own branch rules and landing policy, not only the branch name.
5. **Environment contract is reused, not owned.** `Repo.load` surfaces the existing
   `Harness.Drive.Contract`; `Drive.submit` still enforces `prepare`/`ready`. No new
   provisioning state was introduced.
6. **No second source of truth (good).** Acceptance, digest, signature, judging test
   guard and landing receipt are the existing Drive/AshAgent records. `promote`
   re-verifies the receipt, and nothing in the spike can create or edit those records.

## Recommendation

Cut the package (`ash_repo` or harness modules, matching how `ash_work` is landing)
with the declaration and operations shaped as here, and take `Drive.promote` as its
first consumer. Before that: make the declaration the single gate source (remove the
duplicate task field for repository-declared tasks), expose a real forge sink for
`promote` that cannot merge, and move branch landing policy into the declaration or
host profile. Keep the environment contract as the one existing loader.
