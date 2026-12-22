# Driving the harness from outside

The harness ran only as a bench: a script started a BEAM, ran one ticket and stopped. `Harness.Drive`
is the interface for hand-a-task, follow-it, decide-on-it, from a command line, a front end or an
orchestrating agent. One module, one function per verb, plain data back.

## Verbs

| Verb | Input | Returns |
|---|---|---|
| `submit` | a task file (below), and a repository (`--repo`, with `--base`) or a ready workspace | `run_id`, `mission_id`, `workspace_id`, `branch`; or the list of reasons it was refused |
| `status` | `run_id` | `status`, `blocked_on`, `reading`, `step`, `tool_calls`, `repairs`, `deadline_at`, `error_code`, `model` |
| `events` | `run_id`, `since` (a cursor) | the run's tool calls after the cursor, oldest first, and the next `cursor` |
| `diff` | `run_id` | `files`, `patch`, `digest`, `outside_scope` |
| `verdict` | `run_id` | the run's verdict and each criterion's (`verdict`, `stage`, `reasons`), how the run ended, cost against the envelope |
| `decide` | `run_id`, `accept` with `digest` \| `reject` with `reason` \| `repair` with `note` | the run's status after the decision |
| `cancel` | `run_id` | the run's status |
| `release` | `run_id` of a finished task | remove its checkout; `branch_kept` says whether its branch stayed |

`events` is a poll, not a stream: an orchestrator cannot hold a stream open across tool calls, and
delivery over `Harness.Events` is at most once. The cursor is the journal's `seq`; the rows are the
record.

A verdict is one of `met`, `not_met`, `insufficient` (the checks could not decide: unknown never passes), `review`, `attested`, `unreachable`, `retired`; `met` and `attested` pass.

`blocked_on` is a closed set: `review` (a person decides the result), `approval` (a person approves a
tool call), `limit` (an envelope meter is spent), `model_unavailable` (the run failed because the model
could not be reached), `deadline` (its time ran out), `stuck` (the run met the same failing result or
write-scope refusal again and again and was stopped, `Harness.Loop.DeadEnd`), `none`. A caller maps
each to one action.

`decide(:accept)` is bound to the digest `diff` returned. If the worktree moved since, it is refused
with the new digest, so a diff nobody read is never accepted. A run the checks found met is completed
already; a run that waits for review is completed by the acceptance. Either way the accepted diff is
the person's act, and in a task's own checkout it is then committed to the task's branch.

## A repository of its own

`submit --repo <path>` gives the task its own git worktree of that repository on a new branch
`harness/<key>`, cut from `--base` (default `HEAD`), under `HARNESS_DRIVE_WORKTREES` (default
`~/.local/share/ash-coding-harness/worktrees`), outside the repository. The repository's own branches
and working tree are never touched. Until accepted, the change is uncommitted work in that worktree;
`accept` commits it to the branch for the person to merge, and `release` removes the worktree (the
branch stays when it holds an accepted commit, and is deleted otherwise). A run in another repository
has the generic tools (files, search, shell); the Ash-aware tools need an Ash project and report that
when called.

## The task file

```
---
title: Count a note's replies
test: mix test test/notes
scope:
  - lib/**
  - test/**
---
Add a `reply_count` calculation to `Note`, counting its replies.
```

A task that changes files needs a `test` command and a `scope`; without them "done" would be the
agent's own word, so it is refused. A question is `read_only: true`: it takes neither, and no file may
change. `model` is optional and must match the model the runtime runs; the runtime picks the model
(`HARNESS_MODEL_KEY`, a cloud model only with its approval variable, checked when it boots).

The mission judged is two criteria: the test command exits 0 (the command is part of the criterion, so
part of the approved lock), and nothing outside `scope` changed.

## The command line

`bin/harness serve` starts the runtime: the harness application with no HTTP surface, as a node named
`harness_drive@127.0.0.1`, distribution on loopback only, authenticated by a cookie file only the user
can read (`HARNESS_DRIVE_COOKIE_FILE`, made on first use). `bin/harness <verb> ...` makes one Erlang call
into it and prints one JSON object: exit 0 with the verb's data, exit 1 with `{"error": ...}`, exit 2 for a
command line that is not a verb. `submit` reads the task file where the caller is and sends its text. The
runtime owns the model and its approvals; a caller can change neither.

## Built in order

1. `Harness.Drive` (this change): the verbs over an existing workspace.
2. A runtime that stays up, and a command line over it.
3. A workspace off any repository, so a task can name `--repo` (this change).
