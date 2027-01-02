# Driving the harness from outside

The harness ran only as a bench: a script started a BEAM, ran one ticket and stopped. `Harness.Drive`
is the interface for hand-a-task, follow-it, decide-on-it, from a command line, a front end or an
orchestrating agent. One module, one function per verb, plain data back.

## Verbs

| Verb | Input | Returns |
|---|---|---|
| `submit` | a task file (below), and a repository (`--repo`, with `--base` and `--data`) or a ready workspace | `run_id`, `mission_id`, `workspace_id`, `branch`; or the list of reasons it was refused |
| `status` | `run_id` | `status`, `blocked_on`, `reading`, `step`, `tool_calls`, `repairs`, `deadline_at`, `error_code`, `blocked_reason`, `parks`, `model` |
| `events` | `run_id`, `since` (a cursor) | the run's tool calls after the cursor, oldest first, and the next `cursor` |
| `diff` | `run_id` | `files`, `patch`, `digest`, `outside_scope` |
| `verdict` | `run_id` | the run's verdict and each criterion's (`verdict`, `stage`, `reasons`), how the run ended, cost against the envelope |
| `resume` | `run_id`, optional `note` | the run's status; a parked run goes on, the note is its next turn |
| `continue` | `run_id`, `note` | the new run's id and the one it continues; a `completed` or `failed` run, once |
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
write-scope refusal again and again and was parked for a person — `Harness.Loop.DeadEnd`, and under `:stop`
supervision also the package's `loop_repeat`/`rerun_failing` guards, which park instead of failing;
`resume` with a note lets it on, `continue` carries on a run that ran out of parks), `none`. A caller maps
each to one action.

`decide(:accept)` is bound to the digest `diff` returned. If the worktree moved since, it is refused
with the new digest, so a diff nobody read is never accepted. A run the checks found met is completed
already; a run that waits for review is completed by the acceptance. Either way the accepted diff is
the person's act, and in a task's own checkout it is then committed to the task's branch.

## The port

A foreign task's candidate may speak the port contract (`docs/design/p2p-port-contract.md`): one
executable `bin/p2p` at the workspace root, one verb, its positional arguments, the JSON parameters
as the last argument, exactly one JSON document on stdout, and the contract's exit codes (3 refused
by policy, 4 not found). `Harness.Drive.Port` is the client — `port?/1` says whether a workspace
carries the port, `call/5` makes one call and maps the outcomes (`{:ok, decoded}`, `{:refused, ..}`,
`{:not_found, ..}`, `{:port_error, ..}`, `{:error, _}` for what could not be measured). A check
verifying port behaviour calls it; an unmeasured port is never a value.

The catalog carries the same calls as verbs: `port.read` (`ask`, `audit`, `explain`, `show`) and
`port.act` (`setup`, `import`, `request`, `approve`), at the workspace root — the verb, the
positional tokens, the serialised JSON object last. The act verbs change the candidate's own state,
not workspace files, so the mission's write scope does not gate them; the approved mission's digest
covers them like any verb.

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
agent's own word, so it is refused. A submit is also refused when the task's visible check already
passes on the starting tree: it cannot show that the change works. A documentation or refactoring
task may override that in the front matter with a written reason,
`check_already_passes: refactoring: <why>` (or `documentation: <why>`); an empty reason or another
kind is refused, and the override is part of the approved criterion and shown in status, the
verdict and the acceptance text. A question is `read_only: true`: it takes neither, and no file may
change. `model` is optional and must match the model the runtime runs; the runtime picks the model
(`HARNESS_MODEL_KEY`, a cloud model only with its approval variable, checked when it boots).

The mission judged is two criteria: the test command exits 0 (the command is part of the criterion, so
part of the approved lock), and nothing outside `scope` changed.

A file-changing run that ends with no files changed (including edits reverted) waits for review with
reason "no files changed"; `accept` refuses it with `no_files_changed`, and a task that rightly needs
no edit must be marked `read_only: true`. A mode change or a deletion counts as a change; a diff that
cannot be read is neither empty nor acceptable.

### A task over data

A task can name a dataset it reads, a command to run once before the run, its own envelope and the
commit it starts from:

```
---
title: Model the loans
kind: ontology
test: sh check.sh
scope:
  - lib/**
  - priv/**
data:
  path: data/dev
  digest: sha256:<64 lowercase hex digits>
setup:
  command: mix setup
  timeout: 900
envelope:
  max_tool_calls: 400
  deadline: 7200
base: harness/t0123456789
---
Model the loan records in data/dev as resources ...
```

- `kind`: `code` (the default) or `ontology`. An ontology task changes files, so it is never
  `read_only`, and it needs `data`.
- `data`: `path` is where the data is staged in the checkout (relative; letters, digits, `.`, `_`,
  `-` and `/` only); `digest` is `sha256:` and the SHA-256 of the listing
  `find . -type f -print0 | LC_ALL=C sort -z | xargs -0 sha256sum` prints in the data directory, so it
  can be recomputed with coreutils (`Harness.Drive.Data`). A `data` with no digest, or one in another
  form, is refused. So is a path a `scope` glob covers: the data is read-only.
- `setup`: `command` runs once in the checkout after the data is staged and before the run starts,
  outside the agent's tools; `timeout` is whole seconds, 1 to 86400. Both are required.
- `envelope`: any of `max_prompt_tokens`, `max_output_tokens`, `max_tool_calls` and `deadline`
  (seconds), each a positive integer, over the defaults (3M prompt tokens, 120 tool calls, 2,700 s).
- `base`: the branch, tag or commit the checkout is cut from, instead of `HEAD`. A chained task names
  the branch of the task before it. A `--base` that names another is refused.

Fields are one level deep: `key:` on its own line, then indented `field: value` lines. An unknown
key or field is refused, as is a value that is not of its kind.

`submit --repo <path> --data <dir>` stages the data: it copies `<dir>` to `path` in the new checkout
and removes write permission from the copy (file mode, not a mount: a read-only mount is a sandbox's
to give). A worker that runs as root ignores file modes, so mode-only read-only holds only for a
non-root worker (or a read-only mount); the `AC-data` digest check still holds either way. The task is refused, and its checkout removed, when no `--data` is given for a task that
declares data (or `--data` for one that declares none); when the copy's digest is not the task's;
when git does not ignore the data path (its files would count as the run's changes, so the
repository's `.gitignore` must cover it); when a scope glob covers a staged file; or when the setup
exits non-zero, runs out of its timeout, or leaves a change git does not ignore. The suite's
read-only probes assert the mode bits and only attempt a write as a non-root worker. A link, a file name
with a newline or a backslash, and an empty directory are refused rather than digested.

A task with data is judged by a third criterion, `AC-data`: a locked check that recomputes the
digest at the end, so data the run changed fails the task.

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
