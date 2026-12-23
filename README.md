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
