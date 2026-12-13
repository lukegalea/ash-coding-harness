# Parked runs: a lost wake-up and a dead sweep

Status: fixed and gated. Two defects, neither new, each harmless alone and
fatal together. The fix is host-side (nothing in `vendor/`): a post-commit
wake-up and an orphan rescue for scheduler jobs, each with a regression test
that fails without it, and a read-only census to see either defect in a
journal.

## What was observed

In one bench draw, five of ten baseline runs made three to nine model calls in
the first seconds and then did nothing until the 45-minute deadline reaper
failed them. The same arm had never done so in roughly 430 earlier runs. The
draw was also the first on a build that had gained a longer step lease, a
same-turn edit ledger and a new mission domain, so each of those was a
suspect. None of them is on the path.

## Defect 1: a lost wake-up

`Harness.Execution.Invocation` carries the vendor's `AshAgent.Run.Changes.Wake`:
an `after_action` hook that runs `AshOban.run_trigger(run, :step)` inside the
transaction that makes an invocation final. The `:step` worker is unique over
`[:available, :scheduled, :retryable]`, and Oban's unique insert does two
things that matter here:

- it answers "conflict" and inserts nothing when such a job already exists;
- with the real engine it first takes `pg_try_advisory_xact_lock` on the job's
  key, and when another transaction holds the lock it answers "conflict" and
  inserts nothing, assuming the holder's job covers it. The lock is held until
  the enclosing transaction commits.

When several tool calls of one model turn finish within milliseconds of each
other, the first wake-up inserts a job that is invisible until its commit; the
others are refused. The job is fetched within milliseconds of that commit and
reads `needs_step` while some of the other transactions it stands in for have
not committed yet. It sees an open invocation, ends `:skipped`, and nothing is
left to wake the run. The run waits (`waiting`, every invocation final,
`needs_step` true) for the minutely `:step` sweep, which is the documented
backstop for exactly this.

It is not rare, only hidden. Over one host's whole journal (about 15,700 tool
turns, 457 runs), a turn's wake-up was lost like this:

| Calls in the turn | Turns | Wake-up lost | Share |
|---|---|---|---|
| 1 | 9,967 | 1 | 0.01% |
| 2 | 5,503 | 112 | 2.04% |
| 3 | 228 | 90 | 39.5% |
| 4 | 21 | 18 | 85.7% |
| 5 | 4 | 4 | 100% |
| 6 or more | 4 | 3 | 75% |

That is 228 lost wake-ups across 155 of the 457 runs, 7,663 s waited in all
(mean about 34 s, never more than 60 s). Every one of them looked like a pause
of up to a minute, because the sweep caught it.

## Defect 2: a dead sweep

A trigger's scheduler job is unique while `executing`
(`unique: [period: :infinity, states: :incomplete]` in AshOban). A BEAM that
stops hard in the middle of one leaves its row `executing` for good: nothing in
a plain Oban configuration moves it, so the cron tick's insert of the next one
is always answered "conflict", and that trigger is never swept again by any
later BEAM that shares the database.

The bench's one-shot scripts end with `System.halt/1`. One of them halted 40 ms
after a cron tick had started the `:step` and `:reconcile` schedulers; both
rows stayed `executing`, no `Scheduler.Step` row was written for the next six
hours, and the `:recover` sweep (which had not been caught) kept running every
minute. With the `:step` sweep gone, every lost wake-up of the draw parked its
run for the whole 45 minutes. The rate is the history's; the draw only removed
the net. The earlier "no parked runs in 430" was the sweep working, not an
absence of the defect.

## The fix

- `Harness.Execution.WakeAfterCommit` is an Ash notifier on the invocation. When
  an invocation becomes final it enqueues the run's `:step` after the outermost
  transaction has committed. Any `:step` job it then meets, in a unique state or
  behind the advisory lock, was inserted by a transaction no older than that
  commit, so it starts after the invocation is final and reads it so. The
  vendor's in-transaction wake stays (its verifier requires it, and it is the
  atomic one); a second wake costs at worst a job that ends `:skipped` before
  any model call.
- `Harness.Oban.SchedulerRescue` is an Oban plugin that cancels scheduler jobs
  orphaned `executing`, so the sweep they gate runs again. It watches only the
  schedulers of the AshOban triggers in the domains it is given (read from the
  triggers, not guessed from a module name), which never legitimately run for
  minutes: a scheduler job is one query and a few inserts. Defaults: rescue
  after 5 minutes, check every minute, only the Oban leader acts. Oban's own
  `Lifeline` rescues by age alone and cannot be aimed at one class of job; a
  short `rescue_after` on it would re-offer every legitimately long step. Each
  rescue is logged with the job ids and reported in `[:oban, :plugin, :stop]`
  metadata; the cancelled row is kept.
- `scripts/wake-census.sh` is read-only. `orphans` lists scheduler jobs
  `executing` for more than five minutes; `runs` prints one line per run with
  its step jobs, lost wake-ups, the wait they cost and whether it parked;
  `batches` prints the table above for any journal. A wake-up is counted as
  lost when the run's next step job was inserted by the `:step` sweep within
  70 s of the turn's last tool call finishing, with no model call of the run
  beginning in between.

## Evidence

- Each module has a regression test that fails without it. The lost wake-up is
  reproduced deterministically: a model turn with several tool calls whose
  invocations finish within milliseconds, against the real unique-insert
  behaviour. The rescue test builds the orphaned-row state in the database by
  hand and checks that it is lifted and that a really executing job is not.
- A three-ticket smoke after the fix recorded no parked runs and no lost
  wake-ups, and the rescue was run against the real orphaned rows left by the
  draw.

## Not changed

The vendor's own in-transaction wake-up and its `:step` sweep are untouched.
The sweep stays the backstop; this makes it a backstop again instead of the
only mechanism.
