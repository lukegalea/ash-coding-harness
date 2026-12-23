# The held-out foreign corpus

## Purpose

Every benchmark task the harness has been measured on is an Ash ticket in this repository: an Elixir
project, Ash resources, `mix test`. Nothing has exercised the harness on another language, another
build tool or another test runner, so the bench cannot say whether the harness works outside the
distribution it was tuned on.

The foreign corpus (`harness/priv/bench/foreign/`) is nine small tasks in other repositories:
Python, Node, Go and POSIX shell with make. Each is a plain bug report or small feature request of
the kind a person hands the harness through `bin/harness submit` (`docs/design/drive.md`), with a
visible failing test suite, a hidden test suite the run never sees, and a reference fix.

## Why it is held out

The corpus is an out-of-distribution check, never a tuning set. Nothing in the harness (prompts,
clauses, guards, tool descriptions, envelope limits, judge settings) may be changed because of what a
run on these tasks did. It is read the way a held-out split is read: once a change has been decided
on other evidence, the corpus says whether the harness still works outside Ash.

**The overfitting rule.** A change justified only by these tasks is overfitting. It must be
re-validated on a fresh task, written after the change and never run before it, in a language or
shape the change was not designed around. When a task here leads to a change anyway, that task is
spent: replace it with a new one before the corpus is used again, and record the replacement.

The hidden tests exist for the same reason. The visible suite tells the run what is wrong; the
hidden suite checks the behaviour the task file states and the visible suite does not cover (edge
cases, refusals, inputs the run was not shown). A fix that only satisfies the visible tests does not
resolve the task.

## The tasks

| id | language | test command | what it exercises |
|---|---|---|---|
| `py-slugify` | Python 3 | `python3 -m unittest discover -s tests -t .` | Unicode handling and word-boundary truncation. The test run writes `__pycache__/` and the repository has **no `.gitignore`**, so the byproducts are untracked files outside the scope. |
| `py-ledger` | Python 3 | `python3 -m unittest discover -s tests -t .` | Replacing floats with exact decimals across two modules, and a strict input grammar. The repository **has a `.gitignore`** that covers the byproducts. |
| `py-template` | Python 3 | `python3 -m unittest discover -s tests -t .` | A placeholder renderer: escapes, dotted names, errors, no second expansion. A one-file scope, no `-B` and **no `.gitignore`**, added after the `py-slugify` finding to test the byproduct fix on a task that was not used to make it. |
| `py-intervals` | Python 3 | `python3 -B -m unittest discover -s tests -t .` | A classic algorithm bug (unsorted, touching and contained intervals), input validation, not mutating the caller's data. A one-file scope; the test command writes no bytecode. |
| `node-cart` | Node 22 | `npm test` (`node --test`) | Money in integer cents: rounding, a cap, a threshold decided after the discount, an error for an unknown code. |
| `node-dedupe` | Node 22 | `npm test` (`node --test`) | A feature that needs a **new file** inside the scope (`src/normalize.js`, which the visible tests import), then wiring it into existing code with merge rules. |
| `go-wordfreq` | Go | `go test ./...` | Tokenising Unicode text, deterministic ordering of ties over a map, limits. Scope is a glob (`*.go`) rather than a file. |
| `go-ringbuf` | Go | `go test ./...` | A generic data structure's invariants under wraparound; a panic on bad construction. |
| `sh-semver` | POSIX sh, make | `make test` | A shell script driven by a Makefile and a case-file runner: field resets, pre-release rules, exit codes and stdout/stderr discipline, staying POSIX. |

Each task directory holds:

- `repo/`: the starting repository, 5 to 8 files, with the bug and the visible failing tests;
- `task.md`: the Drive task file (front matter `title`, `test`, `scope`, then the goal in prose);
- `hidden/`: the hidden tests, laid out as they go into the repository;
- `check.sh <checkout>`: exits 0 only when the fix is present. In a copy of the checkout it restores
  the visible test files from `repo/` (a weakened test never counts), runs the task's test command,
  adds `hidden/` and runs the hidden tests. It never writes to the checkout;
- `reference.patch`: a fix, applied with `git apply` against `repo/`.

`lib.sh` holds the helpers the checks and scripts share.

Toolchains: `python3`, `node` with `npm` (Node 22, for `node --test`), `go` (1.22 or later), `make`
and a POSIX `sh`. No task needs Rust, a package install or the network.

## How to run

Validate the corpus itself (no harness, no model, a few seconds):

```
bash harness/priv/bench/foreign/validate.sh [task-id ...]
```

For each task, in a fresh git repository made from `repo/`: the visible tests and `check.sh` fail
before the fix; `reference.patch` applies and changes only files inside the scope; the visible tests
and `check.sh` pass after it. One line per task; a non-zero exit when any task is wrong. Run it after
any edit to a task.

Run the harness on it, against a runtime someone already started with `bin/harness serve`:

```
scripts/foreign-run.sh [task-id ...]
```

Per task it submits `task.md` against a fresh repository, polls `bin/harness status` with a growing
delay until `blocked_on` is not `none` or the run is terminal, accepts a run that is in review or
completed (bound to the digest `diff` returned, which commits it to the task's branch), runs
`check.sh` on a checkout of that branch, and appends a row to `acceptance/ab/foreign-<date>.tsv`:
`id`, `resolved`, `status`, `blocked_on`, `tool_calls`, `prompt_tokens`, `error_code`. A run that was
not accepted is not resolved. A run still waiting on a person (approval, an envelope limit, a poll
that ran out) is left as it is and its run id printed. The script never starts a runtime and never
chooses the model.

Report a run as the rows plus the model the runtime ran. Read `resolved` next to `status` and
`blocked_on`: a run blocked on the footprint criterion by test byproducts (`py-slugify`) is a
finding about the harness, not about the model.

## Baseline readings

| date | model | supervision | resolved | file |
| --- | --- | --- | --- | --- |
| 2026-12-22 | DeepSeek (cloud flash) | `stop` | 7 of 8 | `harness/priv/bench/results/2026-12-22-foreign-deepseek.tsv` |
| 2026-12-22 | DeepSeek (cloud flash), second draw | `stop` | 8 of 8 | `harness/priv/bench/results/2026-12-22-foreign-deepseek-draw2.tsv` |
| 2026-12-22 | cloud Qwen3.8 27B (`qwen38-27b`, `openrouter`) | `stop` | 9 of 9 (the nine tasks, `py-template` included) | `harness/priv/bench/results/2026-12-22-foreign-qwen38-27b.tsv` |

The two DeepSeek rows are over the eight tasks other than `py-template`, which was run on its own (below).

Every run finished inside its envelope (15 to 29 tool calls; the most tokens, 392k of 3M). The
dead-end rule stopped none of them. The one failure, `py-slugify`, fixed the code and passed its
check, then failed the footprint criterion: the `test` tool wrote `tests/__pycache__` into a
repository with no `.gitignore`, the scope was `slugify/**`, and the run's two attempts to remove
the files (`fs.rm`, `git.clean`) were refused by that scope. The run stopped trying and said so. That
is a harness seam, not a model miss, and it was fixed in the harness: the test command now runs
with `PYTHONDONTWRITEBYTECODE=1`, and untracked interpreter and test-runner caches (`__pycache__`,
`.pytest_cache`, `.mypy_cache`, `.ruff_cache`, `*.pyc`) are no longer counted as changes. A tracked
file under those names, and any `.gitignore` change, still count. This was one task and one draw;
the fix was then checked on a task it was not made from: `py-template` (Python, no `.gitignore`,
no `-B`) resolved on DeepSeek in 19 tool calls with both the check and the scope criterion met
(`harness/priv/bench/results/2026-12-22-foreign-template-deepseek.tsv`). That run had the
`PYTHONDONTWRITEBYTECODE` setting on, so it shows the quick fix holds on a fresh task but not that
the footprint exclusion works alone; the unit tests cover that. One draw, one model.

The second draw (after the byproduct fix) resolved all eight in 11 to 27 tool calls, including
`py-slugify`, the task that failed its footprint in the first draw. No run had more than one
write-scope refusal, so the dead-end rule (steer at 2, stop at 3) did not fire in either draw.
Between the draws, call counts moved by up to 8 on the same task, so a count difference under that
is noise. Whether the exclusion or the model's own choices kept the caches out of `py-slugify` was
not read from the run.

The 27B pass resolved all nine tasks in 12 to 23 tool calls, about the same as DeepSeek, and the
dead-end rule did not fire. Its journal spend was $0.19 over 128 model calls. The set does not
separate the 27B from DeepSeek: both saturate it, so it measures that the driver works on a foreign
repository, not model strength. Harder tasks are needed before a draw here can tell two models or
two harness changes apart.

## Adding or replacing a task

Write the task the way a person would: a plain bug report or request naming the file, the behaviour
that must hold and what not to touch. Invent the code; nothing copied from a real project, and no
host names, addresses, internal ticket ids or personal paths. Keep it small (5 to 15 starting
files), keep the hidden tests to behaviour the task file states, and run `validate.sh` until it
prints `OK` for the task.
