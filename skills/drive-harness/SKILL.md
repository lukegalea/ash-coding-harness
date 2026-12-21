---
name: drive-harness
description: Use when asked to get coding work done by the Ash coding harness instead of editing files yourself. You act as the orchestrator. The harness is the worker. You write a task file, submit it, poll it, review the diff and verdict, then approve or reject. Triggers: "have the harness do this", "run this through the harness", "use the harness to ...", reviewing or approving a harness run.
---

# Driving the Ash coding harness

You are the **orchestrator**. The harness is the **worker**: it runs a governed agent in its own
git worktree, checks the result with its own tests, and records every step. Your job is to state the
task precisely, watch it, and judge the outcome. Do not do the work yourself.

## Hard rules

1. **Never edit files in the harness workspace yourself**, not even to fix a typo in a run's output.
   If the diff is wrong, `reject` it with a reason and submit a corrected task.
2. **Never route around a refused action.** A refusal (a tool denied, a path outside the scope, a
   guard stopping the run) is the harness doing its job. Report it. Do not retry the same call with
   a different tool, and do not widen the scope to make it pass unless the owner asks you to.
3. **Never set or change environment** for the runtime. Cloud models run only when the owner has
   set `HARNESS_CLOUD_APPROVED=<provider>` and `HARNESS_MODEL_KEY=<registry key>` in the runtime's
   environment. If a task needs a cloud model and the runtime refuses, tell the owner. Do not try to
   set those yourself.
4. **Approval is a human act.** An ad-hoc run ends in `review`. Hand it to the person with your
   summary. Call `approve` yourself only when the owner has said, in this conversation, that you may.
5. **Approve only what you read.** `approve` takes the digest that `diff` and `verdict` returned.
   If the diff changed since you read it, the approval is refused. Read it again.

## The task file

One markdown file per task. The harness refuses a task without a test command or a path scope
(except a read-only task, below).

```markdown
# <short title>

goal:
  <what must be true when the run is finished, in plain sentences. Name the module or file.
   State edge cases and constraints. Say what NOT to touch.>

test: <the command that proves it, e.g. mix test test/foo/bar_test.exs>

scope:
  - <path the run may write, e.g. lib/foo/bar.ex>
  - <a directory is allowed, e.g. test/foo/>

model: <optional registry key; omit to use the runtime's default>
```

Writing a good task:

- **Say how success is measured.** The harness judges by running `test`. If the test does not
  exist yet, say the run must write it, and include the test file in `scope`.
- **Keep the scope tight.** Every path you list is writable. A run that writes outside it is
  stopped. Too tight is cheap (you resubmit). Too wide lets a mistake spread.
- **One task, one outcome.** Split unrelated changes into separate tasks. Short, concrete goals
  resolve more often than long, broad ones.
- **Do not paste your plan as steps.** Say what is wanted and what must hold, then let the worker
  choose the edits. Prescribed steps tend to leave out a requirement the check covers.

### Read-only questions

For "where does X happen" style work, set `read_only: true` and omit `test` and `scope`. The run
may not change any file, and the answer is judged against what the code actually declares.

## Task shapes that work

These examples are illustrative. Adapt names and paths to the repository.

**Add a feature with tests**

```markdown
# Pin notes, at most three per run

goal:
  Add a boolean attribute `pinned` (default false, never nil) to `Notes.Note`, with update
  actions `:pin` and `:unpin`. A run may have at most three pinned notes: pinning a fourth
  fails with an Ash invalid error whose message mentions the limit. Pinning an already-pinned
  note is allowed and does not count twice. Keep the owners-only policy. Add tests and the
  migration. Do not commit.

test: mix test test/notes/note_test.exs
scope:
  - lib/notes/note.ex
  - priv/repo/migrations/
  - test/notes/
```

**Fix one named failing test**

```markdown
# Fix the whitespace test in note creation

goal:
  `test "trims title whitespace"` in test/notes/note_test.exs fails. Make it pass by fixing the
  behaviour in the module under test. Do not edit the test or any other test.

test: mix test test/notes/note_test.exs
scope:
  - lib/notes/note.ex
```

**Rename across a directory**

```markdown
# Rename `fetch_all/1` to `list_all/1`

goal:
  Rename `Reports.fetch_all/1` to `Reports.list_all/1` and update every caller and test. No
  behaviour change. Leave a deprecation shim only if a caller outside lib/ and test/ uses it.

test: mix test
scope:
  - lib/
  - test/
```

**Read-only question**

```markdown
# Where is the retry limit applied?

read_only: true
goal:
  Find where the retry limit for outbound requests is applied and name the module and function.
  Quote the line that reads the configured limit.
```

## The loop

```
submit  ->  poll with backoff  ->  diff + verdict  ->  approve | reject --reason  ->  (resubmit)
```

1. `harness submit task.md [--repo <path>] [--model <key>]` prints `{run_id, mission_id}`. Keep the
   `run_id`.
2. **Poll, do not busy-wait.** Runs take minutes to hours and the time is dominated by the model.
   Call `harness status <run_id>` with a growing delay: 30 s, 60 s, 2 min, 5 min, then every
   5 minutes. Use `harness events <run_id> --since <cursor>` to see what happened between polls;
   it returns a next cursor.
3. Read `blocked_on` in `status` and branch:

   | `blocked_on` | What to do |
   |---|---|
   | `none` | keep polling |
   | `review` | the run finished: read the diff and verdict (next section) |
   | `approval` | the run needs a person to approve something: tell the owner, stop polling |
   | `model_unavailable` | the model server is down: tell the owner, do not resubmit in a loop |
   | `deadline` | the run exceeded its time: read what it did, decide whether to resubmit smaller |

4. When the status is a terminal one (`completed`, `failed`, `cancelled`), read `verdict` even if
   it failed. A failed run still tells you which criterion it missed.
5. `harness cancel <run_id>` only when the run is clearly off track (the events show it looping
   or editing the wrong area) or the owner asks. Say why.

## Reviewing a run

Read, in this order:

1. **`verdict`: per-criterion results.** Each criterion is `met`, `unmet` or `unknown`.
   `unknown` is not a pass; treat it like `unmet` until you understand it.
2. **The suite result.** Check the command that ran is the one you asked for, the exit code, the
   failing test names, and the tail of the output. A green run that ran zero tests is not green.
3. **The footprint.** Files changed, any outside the scope (there should be none), and whether
   test files are among them when you asked for tests.
4. **The diff itself.** Read it. Look for edits that satisfy the check without doing the work: a
   weakened assertion, a skipped test, a hard-coded value, a deleted guard.
5. **How the run ended.** `completed` is not the same as `guard_kill` or `stalled`. If a guard
   stopped the run, say so in your summary, with the guard counts from the verdict.
6. **Cost.** Tokens, steps and wall time against the envelope. Report them. A run that hit its
   limit and still passed is fragile.

Then:

- **Accept.** `harness approve <run_id> --digest <digest>`, only if the owner has allowed you to.
  Otherwise give the owner your summary and the digest and stop.
- **Reject.** `harness reject <run_id> --reason "<what is wrong and what the next task must say>"`.
  Be specific: the reason is the input to your next, corrected task.

## What you report to the person

Keep it short and factual:

- the task you submitted and the model it ran on;
- how it ended and how long it took;
- the verdict per criterion and the suite result (command, passed, failed);
- the files changed, and anything unusual in the diff;
- any refusal or guard event, quoted;
- what you did (approved, rejected, left in review) and why.

Do not describe a run as successful because it finished. Describe it as successful when the suite
you asked for passed, the footprint is inside the scope, and you read the diff.

## Failure handling

- **Every verb prints JSON and exits non-zero on failure**, with an error code. Report the code
  and message verbatim. Do not guess at causes.
- **A task refused at submit** (no test command, no scope) is a task-file problem. Fix the file.
- **A run that ends `failed` twice on the same task** is a signal to stop and report, not to loop.
  Change the task (tighter goal, different scope, a model the owner approves) or hand it back.
- **Never run two runs against the same files at once.** Wait for the first to finish, or give
  them disjoint scopes.
