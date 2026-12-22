---
name: drive-harness
description: Use when asked to get coding work done by the Ash coding harness instead of editing files yourself. You act as the orchestrator. The harness is the worker. You write a task file, submit it, poll it, review the diff and verdict, then accept, reject or ask for a repair. Triggers: "have the harness do this", "run this through the harness", "use the harness to ...", reviewing or accepting a harness run.
---

# Driving the Ash coding harness

You are the **orchestrator**. The harness is the **worker**: it runs a governed agent in its own
git worktree, checks the result with its own tests, and records every step. Your job is to state the
task precisely, watch it, and judge the outcome. Do not do the work yourself.

The commands below are `bin/harness <verb>` against a runtime the owner started with
`bin/harness serve`. Every verb prints one JSON object. It exits 0 with data, 1 with
`{"error": ...}`, and 2 for a command line that is not a verb.

## Hard rules

1. **Never edit files in the harness workspace yourself**, not even to fix a typo in a run's output.
   If the diff is wrong, `reject` it with a reason and submit a corrected task, or `repair` it.
2. **Never route around a refused action.** A refusal (a tool denied, a path outside the scope, an
   envelope limit stopping the run) is the harness doing its job. Report it. Do not retry the same
   call with a different tool, and do not widen the scope to make it pass unless the owner asks you to.
3. **Never set or change environment** for the runtime. The runtime owns the model and its approvals.
   A cloud model runs only when the owner started the runtime with `HARNESS_CLOUD_APPROVED=<provider>`
   and `HARNESS_MODEL_KEY=<registry key>`. A task cannot choose a different model: a `model:` that
   differs from the runtime's is refused. If you need another model, tell the owner.
4. **Accepting is a person's act over a diff.** Nothing is committed until `accept`. That holds for a
   run that finished with every check met and for a run that waits in `review`. Hand the diff, the
   verdict and your summary to the person. Call `accept` yourself only when the owner has said, in
   this conversation, that you may.
5. **Accept only what you read.** `accept` takes the digest that `diff` returned. If the worktree
   changed since you read it, the accept is refused and returns the new digest. Read the diff again.

## The task file

One markdown file per task: a front matter between two `---` lines, then the goal as plain prose.
Unknown front matter keys are refused. A task that changes files needs a `test` command and a
`scope`; without them "done" would be the agent's own word, so it is refused. A question is
`read_only: true` and takes neither: its one criterion is that no file changed, and the reply is
in `verdict`'s `answer`. The keys are `title`, `test`, `scope` (a list), `read_only` and `model`;
the goal is the text after the front matter, not a key.

```markdown
---
title: <short title>
test: <the command that proves it, e.g. mix test test/foo/bar_test.exs>
scope:
  - <a path glob the run may write, e.g. lib/foo/bar.ex>
  - <a directory needs a glob, e.g. test/foo/**; a bare `test/foo` matches nothing under it>
---
<what must be true when the run is finished, in plain sentences. Name the module or file.
State edge cases and constraints. Say what NOT to touch.>
```

The mission judged has two criteria: the test command exits 0 (`AC-check`), and nothing outside
`scope` changed (`AC-scope`). A scope path is relative and stays inside the repository. `model:` is
optional and only accepted when it names the model the runtime runs; leave it out.

Writing a good task:

- **Say how success is measured.** The harness judges by running `test`. If the test does not
  exist yet, say the run must write it, and include the test file in `scope`.
- **Keep the scope tight.** Every path you list is writable. A change outside it fails the scope
  criterion and shows in `diff` as `outside_scope`. Too tight is cheap (you resubmit or repair).
  Too wide lets a mistake spread.
- **Ignore test byproducts in the repository.** Running the tests may write files (`__pycache__`,
  build output). Unless the repository's `.gitignore` covers them, they count as changes outside the
  scope and fail the scope criterion, and the run cannot remove files it may not write. Check the
  `.gitignore` before you submit.
- **One task, one outcome.** Split unrelated changes into separate tasks. Short, concrete goals
  resolve more often than long, broad ones.
- **Do not paste your plan as steps.** Say what is wanted and what must hold, then let the worker
  choose the edits. Prescribed steps tend to leave out a requirement the check covers.

## Task shapes that work

These examples are illustrative. Adapt names and paths to the repository.

**Add a feature with tests**

```markdown
---
title: Pin notes, at most three per owner
test: mix test test/notes/note_test.exs
scope:
  - lib/notes/note.ex
  - priv/repo/migrations/**
  - test/notes/**
---
Add a boolean attribute `pinned` (default false, never nil) to `Notes.Note`, with update
actions `:pin` and `:unpin`. An owner may have at most three pinned notes: pinning a fourth
fails with an Ash invalid error whose message mentions the limit. Pinning an already-pinned
note is allowed and does not count twice. Keep the owners-only policy. Add tests and the
migration.
```

**Fix one named failing test**

```markdown
---
title: Fix the whitespace test in note creation
test: mix test test/notes/note_test.exs
scope:
  - lib/notes/note.ex
---
`test "trims title whitespace"` in test/notes/note_test.exs fails. Make it pass by fixing the
behaviour in the module under test. Do not edit the test or any other test.
```

**Rename across a directory**

```markdown
---
title: Rename fetch_all/1 to list_all/1
test: mix test
scope:
  - lib/**
  - test/**
---
Rename `Reports.fetch_all/1` to `Reports.list_all/1` and update every caller and test. No
behaviour change.
```

**Read-only question**

```markdown
---
title: Where is the retry limit applied?
read_only: true
---
Find where the retry limit for outbound requests is applied and name the module and function.
Quote the line that reads the configured limit.
```

Read the reply in `harness verdict <run>` (`answer`); the check only proves no file changed, so
verify the claim in the code before you pass it on.

## The verbs

| Verb | What it does |
|---|---|
| `harness submit task.md (--repo <path> [--base <commit>] \| --workspace <id>) [--agent <key>]` | prints `{run_id, mission_id, workspace_id, branch}`, or the reasons the task was refused |
| `harness status <run>` | `status` (`queued`, `waiting`, `completed`, `failed`, `cancelled`), `blocked_on`, `step`, `tool_calls`, `repairs`, `deadline_at`, `error_code`, `model` |
| `harness events <run> [--since <cursor>]` | the run's tool calls (`seq`, `tool`, `status`, `exit_code`, `at`) after the cursor, oldest first, and the next `cursor` |
| `harness diff <run>` | `files`, `patch`, `digest`, `outside_scope` |
| `harness verdict <run>` | `verdict`, each criterion (`id`, `verdict`, `stage`, `reasons`), `decision`, the run's final `answer`, `ended` (`status`, `error_code`, `repairs`), `cost` (`tool_calls`, `tokens` against their `_limit`) |
| `harness accept <run> --digest <digest> [--note ..]` | accept the diff you read; commits it to the task's branch `harness/<key>` |
| `harness reject <run> --reason ..` | reject it, with the reason |
| `harness repair <run> --note ..` | queue the run again with your note as a repair turn |
| `harness cancel <run>` | stop the run |
| `harness release <run>` | remove a finished task's checkout; the branch stays if it holds an accepted commit |

`--repo` gives the task its own worktree and branch, so two tasks never share files. Their branches can
still conflict when the owner merges them: give tasks that touch the same code disjoint scopes.

## The loop

```
submit  ->  poll with backoff  ->  diff + verdict  ->  accept | reject --reason | repair --note
```

1. `harness submit task.md --repo <path>`. Keep the `run_id`.
2. **Poll, do not busy-wait.** Runs take minutes to hours and the time is dominated by the model.
   Call `harness status <run>` with a growing delay: 30 s, 60 s, 2 min, 5 min, then every 5
   minutes. Use `harness events <run> --since <cursor>` to see what happened between polls.
3. Read `status` and `blocked_on` and branch:

   | `blocked_on` | What to do |
   |---|---|
   | `none` and the status is not terminal | keep polling |
   | `none` and the status is `completed` | the run finished and its checks came out met: read the diff and verdict |
   | `review` | the checks could not decide (`insufficient`): a person decides. Read the diff and verdict |
   | `approval` | the run needs a person to approve a tool call: tell the owner, stop polling |
   | `limit` | an envelope meter is spent: tell the owner; a person extends it. Do not resubmit in a loop |
   | `model_unavailable` | the run failed because the model server could not be reached: tell the owner, do not resubmit in a loop |
   | `deadline` | the run failed for running out of time: read what it did, decide whether to resubmit smaller |
   | `stuck` | the run kept meeting the same failing result, or was refused for writing outside its scope, and was stopped. `verdict` and `events` say which. Fix the cause (the test command, the write scope, a `.gitignore`) and submit a new task in the same workspace. Do not resubmit unchanged |

   Any other failure, including a guard stopping the run, reads `blocked_on: none` with status
   `failed` and an `error_code`. Quote the `error_code` from `status` or `verdict`; do not interpret it.

4. When the status is terminal (`completed`, `failed`, `cancelled`), read `verdict` even if it
   failed. A failed run still tells you which criterion it missed.
5. `harness cancel <run>` only when the run is clearly off track (the events show it looping or
   editing the wrong area) or the owner asks. Say why.

## Reviewing a run

Read, in this order:

1. **`verdict`: the criteria.** Each is `met`, `not_met`, `insufficient`, `review`, `attested`,
   `unreachable` or `retired`. `met` and `attested` pass. `insufficient` means the checks could not
   decide: unknown never passes, so treat it like `not_met` until you understand it. Read each
   criterion's `reasons`.
2. **The test criterion.** `AC-check` is met when the test command exits 0, nothing more: the
   harness does not count tests, so a command that ran zero tests is also met. Read the criterion's
   `reasons`, and confirm in the diff that the test you asked for exists and is the one the command runs.
3. **The footprint.** `diff` lists `files` and `outside_scope`. There should be nothing outside the
   scope, and test files should be among the files when you asked for tests (`AC-scope`).
4. **The diff itself.** Read the `patch`. Look for edits that satisfy the check without doing the
   work: a weakened assertion, a skipped test, a hard-coded value, a deleted guard.
5. **How the run ended.** `verdict` reports `ended` (`status`, `error_code`, `repairs`). `completed`
   is not the same as a run that was stopped or that failed. Say how it ended in your summary.
6. **Cost.** `verdict` reports tool calls and tokens against their limits. Report them. A run that
   hit a limit and still passed is fragile.

Then decide:

- **Accept.** `harness accept <run> --digest <digest>`, only if the owner has allowed you to.
  Otherwise give the owner your summary and the digest and stop.
- **Repair.** `harness repair <run> --note "<what is wrong, concretely>"` when the run is close:
  one criterion missed or one file is wrong. The run continues in the same worktree with your note
  as its next turn. Repair applies only to a run waiting in `review`; a run that completed with the
  checks met is accepted or rejected. Do not repair a run you would not accept in principle; reject it.
- **Reject.** `harness reject <run> --reason "<what is wrong and what the next task must say>"`.
  Be specific: the reason is the input to your next, corrected task.

## What you report to the person

Keep it short and factual:

- the task you submitted and the model it ran on;
- how it ended and how long it took;
- the verdict per criterion, the `reasons` of any not met, and the test command you set;
- the files changed, and anything unusual in the diff;
- any refusal or limit event, quoted;
- what you did (accepted, rejected, repaired, left for review) and why.

Do not describe a run as successful because it finished. Describe it as successful when the criteria
you asked for are met, the footprint is inside the scope, and you read the diff.

## Not yet available

- **Command, failing tests and output tail.** `verdict` gives each criterion's `reasons`, not the test
  command's output or which tests failed. To learn more, read the `events` (tool calls and exit codes)
  and the `diff`, or ask the owner for the run's log.
- **Zero-test detection.** A passing command that ran no tests is met; check it yourself (above).
- **Choosing a model per task.** Submit has no `--model`; `model:` in the task file must equal the
  runtime's. Ask the owner to restart the runtime with another model.
- **A guard-kill status.** There is none: such a run is `failed` with an `error_code`.

## Failure handling

- **Every verb prints JSON and exits non-zero on failure**, with an error. Report it verbatim. Do not
  guess at causes.
- **A task refused at submit** (no test command, no scope, an unknown key, a model other than the
  runtime's) is a task-file problem. Fix the file.
- **A run that ends `failed` twice on the same task** is a signal to stop and report, not to loop.
  Change the task (tighter goal, different scope) or hand it back to the owner.
