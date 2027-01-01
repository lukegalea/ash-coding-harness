# ash-coding-harness

<!-- package-card:overview:start -->

An Ash application that runs a coding agent under a person's approval: each task has a budget, a write scope and checks that decide when it is done, and every model call is recorded. It also measures itself against other coding-agent workbenches on the same tickets.

- **Status:** experimental. An application run from a clone. It has no releases.
- **On the [spectrum](https://github.com/lukegalea/ash_enterprise/blob/main/docs/manifesto/08-models-observe-declarations-decide.md#the-spectrum):** a person or an open-ended model. A model does the work. Deterministic checks come first, then a judge or a person, to decide whether it is done.
- **Where it fits:** [the domain map](https://github.com/lukegalea/ash_enterprise/blob/main/docs/DOMAIN-MAP.md).

<!-- package-card:overview:end -->

## The idea in thirty seconds

Start the runtime, hand it a task written in a markdown file, then read what it did and accept or reject it:

| Step | Command |
|---|---|
| start the runtime (keep it running) | `bin/harness serve &` |
| hand it a task | `bin/harness submit task.md --repo /abs/path/to/repo` |
| watch it | `bin/harness status <run>` · `bin/harness events <run>` |
| read the change and the reading | `bin/harness diff <run>` · `bin/harness verdict <run>` |
| decide | `bin/harness accept <run> --digest <digest>` · `bin/harness reject <run> --reason <text>` |

Every answer is one JSON object. The other verbs are `repair` and `cancel`. The command line
reaches the runtime over loopback with a cookie file only you can read; there is no HTTP surface.

## The mission model

| Part | What it binds |
|---|---|
| **Goal** | an `ash_acceptance` item |
| **Envelope** | deadline, steps, tool calls, tokens |
| **Write scope** | the paths a run may change |
| **Done** | deterministic criteria first (check scripts, the test suite, the file footprint), then the journeys a goal names or the change touches, and only a judge or a person when the facts cannot decide |
| **Approval** | a person's recorded act over a digest covering the write scope and agent version — a stale approval fails closed |

## Using it

A **task** is a markdown file:

| Line | Meaning |
|---|---|
| `prompt:` | what to do; continuation lines are indented |
| `setup:` | a command the harness runs before the agent starts (`true` for none) |
| `check:` | the command the done-condition evaluates |
| `expect:` | optional expected result of the check |

```markdown
prompt: Fix the failing check in test/greeting_test.exs — greeting/1 should return :hello.
setup: true
check: mix test test/greeting_test.exs
```

**Compare it.** `scripts/bench-ab.sh` runs arms over the same tickets under the same 45-minute wall cap, with a contamination detector on every row:

| Arm | What it is |
|---|---|
| `harness` | the harness's native loop |
| `harness-shell` | the raw-shell baseline (command catalog off) |
| `harness-budget` | the same loop under a binding call limit |
| `harness-mission` | each run started under an approved mission (done-condition on) |
| `omp-wb` · `omp-plain` | the omp coding-agent workbench |

```sh
AB_TICKETS=<ticket-id> bash scripts/bench-ab.sh 0 harness,omp-wb
```

**Check it.**

| What | Command |
|---|---|
| fast gate | `mix test` |
| full slice gate | `scripts/gate-worktree.sh <ref>` — fresh worktree, compile with zero non-vendor warnings, domain-map check, the whole suite (~2,000 tests) against its own database |
| CI | the same checks on every pull request |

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

| Question | Result |
|---|---|
| Does the governed loop hold? | Runs are budgeted, writes scoped, done decided by hidden checks → journeys → a judge or a person; an acceptance is a person's recorded act over a digest; a stale approval fails closed |
| Which defaults earned their place? | The command catalog (default shell surface; raw shell stays the journaled fallback) and `apply_edit` (default edit tool) |
| What was measured and turned down? | Steering — prompt clauses, notes, priors — moved nothing across three draws; those mechanisms stay behind default-off flags |
| How noisy is one draw? | The same arm flips 4 of 10 cells between draws on a 25-ticket set; tokens and wall move about 2× — verdicts come from paired draws with intervals, never one resolution count |
| How do stream guards behave? | A stalled stream is retried inside the step lease; the lease is an inactivity limit, so a hung endpoint cannot hold a run |
| Where is it weak? | The hardest local-model tickets can exhaust the wall cap; a tier saturates once the model masters it; a judged criterion ends in a person's review until its thresholds are certified |

How each result was produced — pre-registered paired draws, call-level instruments, the contamination detector and the caveats: [docs/evidence.md](docs/evidence.md).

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
- [How the results were produced](docs/evidence.md): the bench protocol, the adopted defaults, the turned-down slices and the weak spots.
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
