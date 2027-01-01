# ash-coding-harness

<!-- package-card:overview:start -->

An Ash application that runs a coding agent under a person's approval: each task has a budget, a write scope and checks that decide when it is done, and every model call is recorded. It also measures itself against other coding-agent workbenches on the same tickets.

- **Status:** experimental. An application run from a clone. It has no releases.
- **On the [spectrum](https://github.com/lukegalea/ash_enterprise/blob/main/docs/manifesto/08-models-observe-declarations-decide.md#the-spectrum):** a person or an open-ended model. A model does the work. Deterministic checks come first, then a judge or a person, to decide whether it is done.
- **Where it fits:** [the domain map](https://github.com/lukegalea/ash_enterprise/blob/main/docs/DOMAIN-MAP.md).

<!-- package-card:overview:end -->

## The idea in thirty seconds

Start the runtime, hand it a task written in a markdown file, then read what
it did and accept or reject it:

```sh
bin/harness serve &                          # the runtime; keep it running
bin/harness submit task.md --repo /abs/path/to/repo
bin/harness status <run>
bin/harness diff <run>
bin/harness verdict <run>
bin/harness accept <run> --digest <digest>   # or: reject <run> --reason <text>
```

Every answer is one JSON object. The other verbs are `events`, `repair` and
`cancel`. The command line reaches the runtime over loopback with a cookie
file only you can read; there is no HTTP surface.

## The mission model

A **mission** binds a run to a goal (an `ash_acceptance` item), an envelope
(deadline, steps, tool calls, tokens), a write scope, and a person's
approval. The done-condition evaluates deterministic criteria first (check
scripts, the test suite, the file footprint), then the journeys a goal names
or the change touches, and only involves a judge or a person when the facts
cannot decide. Approval digests cover the write scope and agent version, so a
stale approval fails closed.

## Using it

A **task** is a markdown file: a `prompt:` header says what to do; the `setup:` and `check:`
lines are what the done-condition evaluates.

```markdown
prompt: Fix the failing check in test/greeting_test.exs — greeting/1 should return :hello.
setup: true
check: mix test test/greeting_test.exs
```

Submit it against a repository, watch the run, then read it and decide:

```sh
bin/harness submit task.md --repo /abs/path/to/repo
bin/harness status <run>          # where the run is
bin/harness events <run>          # what it did, step by step
bin/harness diff <run>            # the change it proposes
bin/harness verdict <run>         # the done-condition's reading
bin/harness accept <run> --digest <digest>
```

**Compare it.** `scripts/bench-ab.sh` runs arms over the same tickets under the same wall cap
with a contamination detector on every row: the harness, its raw-shell baseline, its
budget-limited and mission-bound variants, and the omp coding-agent workbench.

```sh
AB_TICKETS=<ticket-id> bash scripts/bench-ab.sh 0 harness,omp-wb
```

**Check it.** `mix test` is the fast gate; `scripts/gate-worktree.sh <ref>` is the full slice
gate (a fresh worktree, a compile with zero non-vendor warnings, the domain-map check and the
whole suite, about 2,000 tests, against its own database). CI runs the same checks on every
pull request.

## Installation

This is an application you clone and run, not a library you add to `deps`.
You need Elixir 1.20.5 on OTP 28, Postgres 18 with pgvector, and a model
endpoint. `devenv.nix` provides the first two.

```sh
git clone https://github.com/lukegalea/ash-coding-harness
cd ash-coding-harness
bin/setup-vendors.sh      # clones vendor/ at the pinned commits; do this first
devenv up -d
devenv shell              # the rest runs inside it
cd harness
mix deps.get
mix ecto.create && mix ecto.migrate
mix run priv/repo/seeds.exs
mix run priv/first_run.exs # one governed loop; needs the model endpoint
mix test                   # the fast gate
```

Without Nix, `bin/devc.sh up` starts the same toolchain in containers and
`bin/devc.sh shell` runs commands there.

Models are chosen by environment variable. A local OpenAI-compatible endpoint
is the default. A cloud provider needs `HARNESS_CLOUD_APPROVED=<provider>`
and a key; see [the model registry](docs/model-registry.md). Keys come from
the environment only.

## Works with

<!-- package-card:works-with:start -->

| With | You get | How it arrives | Where they join |
|---|---|---|---|
| `ash_agent` | Vendored clone: agent versions, runs, missions and invocations. | joined by the host, or by the other package | [code](harness/lib/harness/execution.ex) |
| `ash_agent_tools` | Vendored clone: code introspection and structured edits for the agent. | joined by the host, or by the other package | [code](harness/lib/harness/edit/markdown.ex) |
| `ash_judgments` | Vendored clone: typed judgments when the facts cannot decide. | joined by the host, or by the other package | [code](harness/lib/harness/mission/judge.ex) |
| `ash_acceptance` | Vendored clone: the acceptance criteria a mission is judged against. | joined by the host, or by the other package | [code](harness/lib/harness/exemplar/criteria.ex) |
| `ash_journeys` | Git pin: journeys a goal names or a change touches are part of done. | joined by the host, or by the other package | [code](harness/lib/harness/mission/journeys.ex) |
| `ash_provenance` | Git pin: explains what a run did and why. | joined by the host, or by the other package | [code](harness/lib/harness/mission/explainer.ex) |
| `ash_induction` | Git pin: seeded search that proposes improvements for a person to adopt. | joined by the host, or by the other package | [code](harness/lib/harness/induction/run.ex) |
| `ash_oban` | Run steps and governed effects execute as jobs. | joined by the host, or by the other package | [code](harness/lib/harness/execution.ex) |
| `ash_ai` | The model tool loop behind each step. | joined by the host, or by the other package | [code](harness/lib/harness/agent/runtime.ex) |

<!-- package-card:works-with:end -->

## What it adds

<!-- package-card:surfaces:start -->

| Surface | Kind |
|---|---|
| [`bin/harness`](harness/lib/harness/drive/cli.ex) | command line: submit, review, accept or reject a task |
| [Missions](harness/lib/harness/mission.ex) | goal, envelope, write scope and a person's approval |
| [Model-call journal](harness/lib/harness/model_call.ex) | a record of every model call |
| [`scripts/bench-ab.sh`](scripts/bench-ab.sh) | A/B benchmark against other coding-agent workbenches |

<!-- package-card:surfaces:end -->

## See it working

<!-- package-card:journeys:start -->

A worked example that CI runs: [`harness/test/harness/drive_cli_test.exs`](harness/test/harness/drive_cli_test.exs).

<!-- package-card:journeys:end -->

## How well it works

Every verdict in the design notes comes from a pre-registered paired bench draw with the
contamination detector on (see [the benchmark](docs/benchmark.md) and the
[design notes](docs/design/README.md)). The short version:

- **The governed loop holds.** Runs are budgeted in wall, steps, tool calls and tokens;
  writes stay inside a declared scope; done is decided by hidden deterministic checks, then
  journeys, then a judge or a person; and every acceptance is a person's recorded act over a
  digest that covers the change and the agent version. A stale approval fails closed.
- **Defaults earned by measurement.** The command catalog is the default shell surface: the
  model emits a listed verb and the harness resolves it without shell, with raw shell kept as
  the journaled fallback. `apply_edit` is the default edit tool — structured, locked per
  path, rebased when the file moved under it.
- **What was measured and turned down.** Steering in any form — prompt clauses, notes,
  priors — did not move tool choice across three draws; only deterministic routing did.
  Those mechanisms remain built behind default-off flags, kept for the record.
- **Streams and stalls are handled.** A stalled model stream is retried inside the step
  lease; the lease is an inactivity limit, so a hung endpoint cannot hold a run.
- **The bench is honest about its noise.** The same arm flips 4 of 10 cells between two
  draws on a 25-ticket set, and a draw's tokens and wall move about 2×; one draw on eleven
  tickets is one ticket per effect. Verdicts therefore come from paired draws with call-level
  instruments and intervals, never from a single resolution count. A weak-model tier and
  repeat-draw pooling exist for exactly that reason.
- **Known weak spots.** On the hardest tickets the local 27B model can spend the full wall
  cap without resolving. A tier saturates once the model masters it — the interesting cells
  are the discriminating ones. A judged criterion ends in a person's review by design until
  its thresholds are certified.

## What it does not do

<!-- package-card:limits:start -->

- It is a single-tenant development setup. Stored terms are decoded as trusted data.
- It has no web interface and no HTTP API for driving tasks.
- It needs a model endpoint you supply, and Postgres with pgvector.
- It declares no journeys of its own.
- It depends on `ash_judgments` and `ash_induction`, which are source-available, not open source.

<!-- package-card:limits:end -->

## Guides

- [The harness](harness/README.md): running it, the environment variables, loop guards and code layout.
- [The benchmark](docs/benchmark.md): arms, tickets and scoring.
- [Layout, tests and CI](docs/development.md): the repository and its two required checks.
- [Model registry](docs/model-registry.md): the named models and cloud approval.
- [Domain map](harness/docs/DOMAIN-MAP.md): the harness's bounded contexts.
- [Designs](docs/design/README.md): design notes. The index says which are built and which are proposals.
- [Vendor pins](vendor/PINS.md): the pinned commits and why each moved.

## Licence

MIT, see [LICENSE](LICENSE).

Two dependencies are source-available and not open source:
[ash_judgments](https://github.com/lukegalea/ash_judgments/tree/main/LICENSES)
and
[ash_induction](https://github.com/lukegalea/ash_induction/blob/main/LICENSES/LicenseRef-Individual-Use-1.0.txt).
Both use the Individual Use Licence: individuals may use them for personal
study, evaluation, education or research, not in production, and
organisations need a written licence. Running this harness uses them.
