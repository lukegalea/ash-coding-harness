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
`{"error": ...}`, and 2 for a command line the runtime does not take (a word that is not a verb, a
missing argument, a `--flag` without its value): the answer is then `{"error": "usage", ...}`. With no
runtime up, every command, a misspelt one too, answers `no runtime at harness_drive@127.0.0.1; start it
with: bin/harness serve` and exits 1: tell the owner.

The owner prepares the runtime's database once: from `harness/`, with the database variables
(`PGDATABASE`, `PGPORT`) set as they are for the runtime, `mix ecto.create && mix ecto.migrate`, then
`mix run priv/repo/seeds.exs`; then `bin/harness serve`. The steps may also be run while the runtime is
up; it needs no restart. A database that was not migrated answers every `submit` with a database
error (a stack trace naming a missing table). A migrated database that was not seeded answers
`no published version of "coder"`. Either is the owner's to fix: report it and stop.

## Hard rules

1. **Never edit files in the harness workspace yourself**, not even to fix a typo in a run's output.
   If the diff is wrong, do not accept it: `reject` it with a reason (a run waiting in `review`) or give
   the reason to the person (any other run), and submit a corrected task, or `repair` it (`review` only).
2. **Never route around a refused action.** A refusal (a tool denied, a path outside the scope, an
   envelope limit stopping the run) is the harness doing its job. Report it. Do not retry the same
   call with a different tool, and do not widen the scope to make it pass unless the owner asks you to.
3. **Never set or change environment** for the runtime. The runtime owns the model and its approvals.
   A cloud model runs only when the owner started the runtime with `HARNESS_CLOUD_APPROVED=<provider>`
   and `HARNESS_MODEL_KEY=<registry key>`. A task cannot choose a different model: a `model:` that
   differs from the runtime's is refused. If you need another model, tell the owner.
4. **Accepting is a person's act over a diff.** `accept` is what commits the diff to the task's
   branch, for a run that finished with every check met and for a run that waits in `review`. (The
   worker has a `git.commit` verb of its own, so a commit can already be on the branch before you
   accept: the `diff` always shows everything since the base, and `release` keeps a branch that holds
   any commit past the base, accepted or not.) Hand the diff, the verdict and your summary to the
   person. Call `accept` yourself only when the owner has said, in this conversation, that you may.
5. **Accept only what you read.** `accept` takes the digest that `diff` returned. If the worktree
   changed since you read it, the accept is refused and returns the new digest. Read the diff again.

## The task file

One markdown file per task: a front matter between two `---` lines, then the goal as plain prose.
Unknown front matter keys are refused. A task that changes files needs a `test` command and a
`scope`; without them "done" would be the agent's own word, so it is refused. A question is
`read_only: true` and takes neither: its one criterion is that no file changed, and the reply is
in `verdict`'s `answer`. A file-changing task that ends with no files changed waits for review as
"no files changed" and `accept` refuses it with `no_files_changed`; a task that rightly needs no
edit must be marked `read_only: true`. A mode change or a deletion counts as a change; an
unreadable diff is neither empty nor acceptable. The keys are `title`, `test`, `scope` (a list), `read_only`,
`check_already_passes` and `model`; the goal is the text after the front matter, not a key.

A submit is refused when the task's visible check already passes on the starting tree: it cannot
show that the change works. A documentation or refactoring task may override that with one line and
a written reason, `check_already_passes: refactoring: <why>` (or `documentation: <why>`). An empty
reason or another kind is refused; the override is part of the approved criterion and is shown in
status, the verdict and the acceptance text.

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
  Too wide lets a mistake spread. The scope is checked in two places and nowhere else: a file tool or a
  catalog verb that names a path outside it is refused at once (`out_of_scope`, in the tool's answer, not
  in `events`), and the files that differ in the run's worktree after the run are the `AC-scope`
  criterion.
- **Ignore test byproducts in the repository.** Running the tests may write files (`__pycache__`,
  build output). Unless the repository's `.gitignore` covers them, they count as changes outside the
  scope and fail the scope criterion (the same holds for a file that a script inside the scope writes
  when the tests run), and the run cannot remove files it may not write. Check the `.gitignore` before
  you submit.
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
| `harness submit task.md (--repo <path> [--base <commit>] \| --workspace <id>) [--agent <key>]` | defines and approves the task's mission in the same call, then prints `{run_id, mission_id, workspace_id, branch}`, or the reasons the task was refused. `--repo` is the repository's top level (a subdirectory is refused). An unknown or unused flag is an error. Keep the `run_id` for the per-run verbs; `runs` lists what you did not submit |
| `harness routines` | every standing Routine (`title`, `template`, `status` (`held`, `active`, `stopped`), `version`, `cadence_seconds`, `max_per_day`, `max_failures`, `last_cycle_at`, `stopped_reason`). A Routine only cycles while `active`; `held` waits for a person's `routine approve` |
| `harness routine add <title> --template <t> [--params <json>] [--cadence-seconds <n>] [--max-per-day <n>] [--max-failures <n>]` | declare one; it starts `held` |
| `harness routine edit <title> [--...]` | change the definition: re-holds and bumps the version, so `routine approve` is needed again |
| `harness routine approve <title>` | the owner's activation (the only `held` -> `active` path) |
| `harness routine hold <title> [--reason ..]` / `routine stop <title> [--reason ..]` | park it, or stop it after the failure rule tripped; the owner re-arms with `approve` |
| `harness routine cycles <title>` | the Routine's cycles (`cycle_id`, `mission_id`, `version`, `outcome`, `started`, `note`) |
| `harness backlog [--state <s>[,<s>..]] [--limit <n>]` | the backlog across every ticket system, oldest first: `id`, `kind`, `title`, `description`, `state` (`open,active,blocked,review,done,cancelled`), `owner`, `parent_id`, `regarding_id`. Default state is `open`. Read this instead of a ticket system's own tools |
| `harness work show <item>` | one item plus `view` (what every source has said and what the fold settled on, with provenance) and `refs` (`system`, `project`, `external_id`, `external_key`, `url`) |
| `harness work claim <item> [--run <run>]` | the harness takes an item: state `active`, owner `harness`, `regarding_id` the run. A later import does not undo it |
| `harness work update <item> [--state <s>] [--owner <o>] [--title <t>] [--description <d>]` | the harness states something about an item. State and kind are the harness's to set; title and description are a person's and a stated change may lose to a person's edit |
| `harness work link <item> --system <s> --project <p> --id <x> [--key <k>] [--url <u>]` | names an item in another ticket system. `error.conflict` means that thing is already another item: a merge, which is a person's decision |
| `harness runs [--status <s>[,<s>..]] [--limit <n>] [--before <iso8601>]` | run discovery: the same fields as `status` minus the live reading (`run_id`, `mission_id`, `status`, `blocked_on`, `step`, `tool_calls`, `repairs`, `parks`, `error_code`, `created_at`), newest first. `--status` takes one or a comma list of `queued,running,waiting,completed,failed`; `--before` pages back (pass the returned `next_before`) |
| `harness status <run>` | `status` (`queued`, `running`, `waiting`, `completed`, `failed`, `cancelled`), `blocked_on`, `reading` (the harness's own reading of the run: `moving`, `thinking`, `waiting_on_person`, `stalled`, `paused`, `not_known`, or the end state), `step`, `tool_calls`, `repairs`, `deadline_at`, `error_code`, `blocked_reason` (why a parked run waits), `parks`, `model` |
| `harness events <run> [--since <cursor>]` | the run's tool calls (`seq`, `tool`, `status` (`ok`, `refused`, `error`), `exit_code`, `at`) after the cursor, oldest first, and the next `cursor`. A call's result text, a refusal's reason included, is not in it |
| `harness diff <run>` | `files`, `patch`, `digest`, `outside_scope` |
| `harness verdict <run>` | `verdict`, each criterion (`id`, `verdict`, `stage`, `reasons`), `decision`, the run's final `answer`, `ended` (`status`, `error_code`, `repairs`), `cost` (`tool_calls` against `tool_calls_limit`, `tokens` against `tokens_limit`) |
| `harness accept <run> --digest <digest> [--note ..]` | accept the diff you read; commits it to the task's branch `harness/<key>`. Accepting again is harmless (`commit: null`) |
| `harness reject <run> --reason ..` | reject a run waiting in `review`, with the reason. On any other run it is an error (below) |
| `harness repair <run> --note ..` | queue a run waiting in `review` again with your note as a repair turn. On any other run it is an error |
| `harness resume <run> [--note ..]` | let a `stuck` run (parked, `waiting`) go on; the note is its next turn and should say what you changed. A run that comes back to the same place parks again, and fails as `park_limit` after three parks. On any other run it is an error |
| `harness continue <run> --note ..` | carry on from a run that `completed` or `failed`, in a new run (its `run_id` is returned) that starts from the ended run's conversation, in the same workspace. A run is continued once: continue the latest continuation. The ended run is not changed |
| `harness cancel <run>` | stop a run that has not ended, one parked on a limit included. On an ended run it is an error |
| `harness release <run>` | remove an ended run's checkout, once; the branch stays if it holds a commit past the base. A second `release` is an error. The checkout of a `failed` or `cancelled` run stays until you release it |

`--repo` gives the task its own worktree and branch, so two tasks never share files, and neither sees the
other's change (each `diff` lists only its own). Nothing warns when two tasks' scopes overlap, at submit
or at `accept`; their branches conflict when the owner merges them if they changed the same lines, and
merge cleanly if they changed different lines or files. Give tasks that touch the same code disjoint
scopes. `--workspace <id>` (the `workspace_id` of an earlier task) runs a new task in that same
worktree and branch: the earlier run's `diff` then shows the new change too, and `release` of either
removes the checkout for both.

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
   | `none` and the status is `queued`, `running` or `waiting` | keep polling |
   | `none` and the status is `completed` | the run is over. Its checks came out met, unless a person accepted it from `review`: such a run reads `completed` with `verdict: insufficient` and a `decision`. (For a run whose checks were met, `decision` stays null even after an `accept`: the accept is the commit on the branch.) Read the diff and verdict |
   | `review` | the checks could not decide (`insufficient`, for example a test command that outlived the check's 900 s cap): a person decides. Read the diff and verdict |
   | `approval` | a person has to approve a tool call: tell the owner, stop polling. No tool of the worker asks for approval today, and a `git push` is refused outright, so expect never to see this |
   | `limit` | the run used up its model calls (`error_code: max_steps`, after 100) or its tool calls (`max_tool_calls`) and is parked, `waiting`. No `harness` verb raises the limit and `verdict` is null: tell the owner and `cancel` it. Do not resubmit in a loop |
   | `model_unavailable` | the run failed and recorded a model transport error as its `error_code` (one that begins `timeout`, `provider`, `connect`, `ttfb`, `rate_limit`, `overloaded` or `unavailable`): tell the owner, do not resubmit in a loop. A model server that is down did not show up this way when tried (below) |
   | `deadline` | the run failed for running out of time (`error_code: deadline_passed`; the deadline is 45 minutes after submit): read what it did, decide whether to resubmit smaller. A dead model server ends here too, after the wait described below |
   | `stuck` | the run kept meeting the same failing result and was parked for a person (the runtime from `bin/harness serve` does this unless the owner set `HARNESS_SUPERVISION` to something else): `waiting`, `blocked_reason` says which, `verdict` null. Three ways in, all parked under `:stop`: the dead-end reading (one tool called again and again with one failing result, six times; or three write-scope refusals), and the package guards — `rerun_failing` (the same failing test set four reruns over) and `loop_repeat` (one call repeated) — which park at their own counts instead of failing the run. The dead-end reading counts since the task or the last person's note, so a resumed run that repeats parks again rather than failing; the package guards count the whole conversation, so a guard kill can park again at once — same advice: fix the cause before resuming. `events` shows it only by shape: three `refused` calls are the scope, one tool called again and again is the result; neither shows its text. Fix the cause (the test command, the write scope, a `.gitignore`) and `harness resume <run> --note "<what you changed>"`. A parked run keeps no deadline and holds no model call, so waiting costs nothing. `failed` with `park_limit` is the same cause three times over: fix it and `harness continue`. Do not resume unchanged |

   Any other failure, including criteria that stayed unmet after the repairs (`criteria_not_met`),
   reads `blocked_on: none` with status `failed` and an `error_code`. Quote the `error_code` from
   `status` or `verdict`; do not interpret it.

   **A dead model server looks like a slow model.** The run stays `running`, `blocked_on: none`,
   `reading: thinking`, with `step` and `tool_calls` unchanged and no new `events`, until the step's lease
   runs out (30 minutes with a local model; the owner can change it). If the server is back by then the run
   resumes by itself and carries on; if it is not, the run is claimed again and ends `failed` /
   `deadline_passed` (`blocked_on: deadline`) at the first claim after `deadline_at`. If `step` has not
   moved for ten minutes with nothing in `events`, tell the owner to look at the model server rather
   than waiting for the deadline.

4. When the status is terminal (`completed`, `failed`, `cancelled`), read `verdict`. A run that failed
   with `criteria_not_met` lists each criterion and the one it missed. A run a guard stopped
   (`loop_repeat`, `no_progress_reading`), a cancelled run and one parked on a limit has
   `verdict: null` and no criteria: there is no per-criterion answer, so read `events` and `diff`.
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
   scope, and test files should be among the files when you asked for tests (`AC-scope`). `diff` sees
   only the run's worktree, so it does not show what a command did elsewhere. Treat files in the
   `patch` with unusual modes (for example `120000`) as something to read, not to accept.
4. **The diff itself.** Read the `patch`. Look for edits that satisfy the check without doing the
   work: a weakened assertion, a skipped test, a hard-coded value, a deleted guard.
5. **How the run ended.** `verdict` reports `ended` (`status`, `error_code`, `repairs`). `completed`
   is not the same as a run that was stopped or that failed. Say how it ended in your summary.
6. **Cost.** `verdict` reports tool calls and tokens against their limits (`tool_calls_limit` 120,
   `tokens_limit` 3,000,000). Report them. The 100-model-call limit that parks a run is not among
   them. A run that came close to a limit and still passed is fragile.

Then decide:

- **Accept.** `harness accept <run> --digest <digest>`, only if the owner has allowed you to.
  Otherwise give the owner your summary and the digest and stop.
- **Repair.** `harness repair <run> --note "<what is wrong, concretely>"` when the run is close:
  one criterion missed or one file is wrong. The run continues in the same worktree with your note
  as its next turn. Repair applies only to a run waiting in `review`: on a run that completed or failed
  it is an error. Do not repair a run you would not accept in principle; reject it.
- **Reject.** `harness reject <run> --reason "<what is wrong and what the next task must say>"`.
  Be specific: the reason is the input to your next, corrected task. Reject applies only to a run
  waiting in `review` (it ends `failed`, `error_code: verdict_rejected`, and the verdict records your
  reason in `decision`). A run that already completed cannot be rejected: give the person your reason,
  do not accept it, and `release` it when they have read it. A run that completed is not committed
  anywhere until `accept`, apart from a commit the worker made itself (rule 4).

## What you report to the person

Keep it short and factual:

- the task you submitted and the model it ran on;
- how it ended and how long it took (no verb reports a run's start or end: give the first and last
  event `at`, or say the time is not reported; `deadline_at` is the deadline, 45 minutes after submit);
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
- **Choosing a model per task.** Submit has no `--model` (`--model` is an error); `model:` in the task file must equal the
  runtime's. Ask the owner to restart the runtime with another model.
- **A guard-kill status.** There is none: such a run is `failed` with an `error_code`.
- **Listing runs.** There is no verb for it; a run whose `run_id` you lost cannot be found again from the
  command line.
- **Raising a limit.** No verb extends a run's limits; the owner does it outside this command line.
- **Why a call was refused.** `events` carries a refusal's status, not its text.

## Failure handling

- **Every verb prints JSON and exits non-zero on failure**, with an error. Report it verbatim. Do not
  guess at causes. The error for a decision or cancel the run's state does not allow
  (`not_decidable`, `not_cancellable`) holds a multi-line stack trace in one string: quote its first
  lines (the state the run is in and the one asked for), not the whole of it.
- **The runtime was killed and started again.** Nothing is lost: runs and their events are rows in the
  database. A run that was mid-step reads `running` and does not change until its lease runs out, then it
  carries on by itself, after about 17 minutes if it was in its check, after the step lease (30 minutes
  with a local model) if a model call was in flight; the call or the check is repeated once, the files and
  `events` are not (no `seq` twice). A run waiting in `review` is untouched, and its deadline does not
  apply. Keep polling; do not resubmit. The test command's processes of the killed runtime can outlive
  it, up to their 900 s cap: tell the owner.
- **A task refused at submit** (no test command, no scope, an unknown key, a model other than the
  runtime's) is a task-file problem. Fix the file.
- **A run that ends `failed` twice on the same task** is a signal to stop and report, not to loop.
  Change the task (tighter goal, different scope) or hand it back to the owner.
