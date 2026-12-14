# Agent briefing

## Mission

Build and run the Ash-native coding harness in this repo: an execution plane
for governed agent runs over the `ash_agent` / `ash_agent_tools` /
`ash_judgments` extension family, with mission-bound goals, deterministic
done-checks, and an A/B benchmark against coding-agent workbenches.

## Every session, before working

1. Read `vendor/PINS.md` for the vendored extension pins; never build from
   un-pinned checkouts.
2. `cd harness && mix test` is the fast gate; `mix compile --force` must stay
   at zero non-vendor warnings.
3. This repository is the only origin of product code (`docs/reconciliation.md`,
   "Working origin"). Run `scripts/install-hooks.sh` once per clone, and keep the
   leak gate's term list at `~/.config/ash-coding-harness/leak-terms.txt`.

## Ecosystem

- Repos: `ash_agent`, `ash_agent_tools`, `ash_judgments`, `ash_acceptance`,
  `ash_journeys` (all under the same GitHub org/account, all public).
- The vendored clones live under `vendor/` (gitignored), pinned by the SHAs in
  `vendor/PINS.md`; `bin/setup-vendors.sh` bootstraps them.
- Local model endpoints are environment-driven (`harness/config/runtime.exs`);
  no host addresses are committed.

## Local tooling

- **MCP servers** (`.mcp.json`): `ash-agent` — the ash_agent_tools daemon
  (Ash resource semantics: describe/validate/search/context), loopback only.
  `serena` — syntax-level semantics (symbols/refs/rename/diagnostics).
  For Ash DSL files use both together.
- **Expert** is the Elixir language server on PATH inside the devenv.

## Shell execution rule

Use `System.cmd` only — never raw `:erlang.open_port` spawn specs. The classic
`{:spawn, Name, Args}` port spec raises `badarg` on modern Erlang releases;
`System.cmd/3` builds the working `:spawn_executable` form. `System.cmd`
returns `{stdout, code}` on non-zero exit (fold `2>&1` into a `sh -c` for
stderr) and raises `ErlangError` when the executable cannot be spawned.

## Dependency APIs

Every key dependency ships a `usage-rules.md`; read the relevant one before
using a framework API. Arity/semantics drift between versions is the #1
defect class in generated code:
- `harness/deps/*/usage-rules.md` for the hex dependencies (ash, ash_postgres,
  req_llm, ...)
- `vendor/*/usage-rules.md` for the vendored extensions.

## Model policy

- Local models are the default; cloud models require explicit
  `HARNESS_CLOUD_APPROVED=<provider>` plus `HARNESS_MODEL_KEY=<registry key>`
  in the environment (see `docs/model-registry.md`).
- API keys enter through the environment only — never in commits, logs, or
  pasted output.

## Repo hygiene

- API keys and customer data never enter commits or transcripts.
- Stop only processes you started, by PID. Never `pkill -f` or `killall`.
- Public diffs carry no private infrastructure detail: no host addresses, no
  internal ticket ids, no journal prose. The leak gate (`scripts/leak-gate.sh`, `docs/design/leak-gate.md`) and the harness gate (`.github/workflows/gate.yml`) run in CI on every pull request and are both required checks; install the local pre-push hook once per clone with `scripts/install-hooks.sh`.
