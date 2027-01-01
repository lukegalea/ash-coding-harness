# harness

The Ash-native coding harness: one process running the data, job and model
planes for governed agent work.

One process, three planes:

- **Data plane** — `Harness.Repo` (an `AshPostgres.Repo`): agent versions,
  runs, steps, invocations (the `AshAgent` fragments), the project catalog,
  missions, workspaces, the model-call journal and notes.
- **Job plane** — Oban via `AshOban`: `:step`/`:recover` (run lifecycles) and
  `:execute`/`:reconcile` (governed effects) queues; queues are sized in
  `config/config.exs` so a slow model cannot hold up a slow effect.
- **Model plane** — `ReqLLM` (its own Finch pool) against the local fleet;
  the endpoint is environment-driven, not code-driven.

## Running it

The environment comes from the parent repo's `devenv` (never bare `mix`
outside `devenv shell`):

```sh
bin/setup-vendors.sh # once: clone vendor/ at the pinned commits
devenv up            # Postgres 18 (port read back from postgresql.conf -> PGPORT)
cd harness
mix deps.get
mix ecto.create      # first time only (harness_dev / harness_test)
mix ecto.migrate
mix run priv/repo/seeds.exs   # repo files + project + published coder agent
mix run priv/repo/smoke.exs   # P1 smoke: seeds, endpoints (embed + model)
mix run priv/first_run.exs    # the first governed Local loop
```

## Environment (all optional, defaults = the local fleet)

| Variable | Default | Meaning |
|---|---|---|
| `HARNESS_LOCAL_URL` | `http://localhost:8080/v1` | Local OpenAI-compatible serve, auth-none |
| `HARNESS_AGENT_MODEL` | `local-coder/qwen3.8-27b` | the model id served there (`HARNESS_MODEL` is only the bench's record label) |
| `HARNESS_API_KEY` | `local` | dummy key; the serve is auth-none. A registry-selected run's key comes only from the variable its entry names (`api_key_env`, e.g. `OPENROUTER_API_KEY`); the bare `HARNESS_LLM_PROVIDER=openrouter` path reads `HARNESS_API_KEY`, then `OPENROUTER_API_KEY` |
| `HARNESS_MODEL_KEY` | unset | names an entry in `config/models.exs`; its settings replace the variables above. A cloud entry (or `HARNESS_LLM_PROVIDER=openrouter`) is refused without `HARNESS_CLOUD_APPROVED=<provider>` |
| `HARNESS_DIGEST_KEY` | `harness-dev-digest-key` | HMAC key for invocation argument digests; derive a real one for any deployment |
| `HARNESS_OWNER_ID` | `owner` | the id of the one person the harness knows (`Harness.Execution.Identity`). Rows that name a person carry it, and a run or an invocation whose principal has that id executes as the owner. A host whose store keeps people by UUID gives it a UUID, so the decisions it writes for the owner (an approval's `approved_by_id`) can name them. The same value may be set as `config :harness, :owner_id` |
| `HARNESS_OWNER_LABEL` | the id | how a receipt names the owner (`Harness.Mission.Explainer`) |
| `PGPORT` / `PGDATABASE` / `DB_USER` / `HARNESS_DB_HOST` | `5432` / `harness_dev` / `postgres` / `127.0.0.1` | devenv Postgres (trust auth) |

The loop's guards and deadlines are environment-tunable too:
`HARNESS_CONTEXT_WINDOW` (unset: the active registry model's own window, else
262144), `HARNESS_WINDOW_GUARD=off`, `HARNESS_REASONING_REPLAY=drop` or
`keep:N`, `HARNESS_TTFB_MS` (first-token deadline per attempt, ten minutes by
default), `HARNESS_STREAM_STALL_MS`, `HARNESS_STEP_LEASE_MS`,
`HARNESS_RERUN_GUARD=progress`, `HARNESS_MAX_TOKENS` — defaults in
`config/runtime.exs`.

The model registry in `config/models.exs` names the models a run can be
pointed at by key (`Harness.Model.Select` resolves it). Entries hold no
secret — each names the environment variable that carries its credential.
The local serve is overlaid onto the `llm_db` catalogue, which does not know
it upstream. `Harness.AgentRuntime` refuses versions whose `model_profile`
is not `"default"`, so a run can never silently call a different endpoint.

## Acceptance

- `priv/repo/smoke.exs` — seeds + endpoints must answer (the P1/P2 gate).
- `priv/first_run.exs` — idempotent by `run_key`: kills mid-run are safe; a
  second invocation resumes (lease-expired runs are recovered), the journal
  completes, and exactly one governed effect (`Harness.Note.record`) appears.
  The P2 acceptance is: run it, kill it, rerun it, and inspect the run row,
  its steps and its invocations.

## Loop guards

The context-window guard stops a run before it overflows the model's window.
Every model call carries a first-token deadline and a whole-call bound under
the step's lease, so a hung endpoint cannot hold a run.
`HARNESS_REASONING_REPLAY` trades replayed reasoning for context. The
variables are listed above.

## How well it works

| Question | Result |
|---|---|
| Governed loop | budgets, write scopes, checks → journeys → judge/person, digest over change + agent version |
| Earned defaults | command catalog (shell surface), `apply_edit` (edit tool) |
| Turned down | steering clauses/notes/priors (no tool-choice movement across three draws) |
| Stream guards | stalled streams retried inside the step lease; the lease is an inactivity limit |
| Noise | same arm flips 4 of 10 cells between draws; tokens/wall ~2× — verdicts from paired draws |

Full table with evidence links: [the top-level README](../README.md#how-well-it-works). How
the results were produced: [docs/evidence.md](../docs/evidence.md).

## Domain map

[docs/DOMAIN-MAP.md](docs/DOMAIN-MAP.md) lists the bounded contexts and their resources.

## Layout

```
config/            runtime.exs = fleet + digest + datasource; test.exs = test db
lib/harness/
  repo.ex          AshPostgres.Repo (Ecto.Repo wrapper)
  agent/runtime.ex AshAgent.Runtime: model + GuardedReqLLM per loop
  ai/              guarded req_llm (budget + journaling wrapper)
  induction/       Gate 0 splits, the three induction Spaces and the typed records
  execution/       the run plane: Identity, ApprovalAuthority, DigestKey
  execution.ex     AgentVersion/Run/Step/Invocation (nested; AshAgent fragments)
  catalog.ex       Project
  mission.ex       Mission, Workspace
  repo_file.ex     repository files as app data (list/read tools)
  model_call.ex    journal of every model call
  note.ex          the governed write effect the agent can perform
  dev/seeds.ex     idempotent seeds
  drive/           the command line behind `bin/harness` (drive.ex, Harness.Drive.CLI)
  bench/           benchmark support
  exemplar/        the business exemplar mission
  loop/            the loop's guards
  memory/          notes, embeddings and staleness
  mcp/             the MCP client surface
priv/
  repo/seeds.exs   mix run entrypoint for the seeds
  repo/smoke.exs   endpoint + seed smoke
  first_run.exs    the first governed loop acceptance
```
