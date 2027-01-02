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

## Independent review

The `independent-review` check needs a review of exactly the pull request's head commit, by a person or a session that
did not write the change. It is recorded as a comment on the pull request by the repository owner's account, and the
comment's first line is exactly one of:

```
Independent review at <40-character sha>: pass
Independent review at <40-character sha>: changes needed
```

The sha is the full one of the head commit that was reviewed (`gh pr view <n> --json headRefOid`). Nothing else may
be on that line: no bold, quote, code block or short sha. What was checked goes below it. The status is pending until
there is a `pass` for the head commit, pending again after every push, and red after a later `changes needed`. A new
`pass` comment turns it green again; an edited or deleted comment is read again. A pull request that holds only
Dependabot's own commits, committed and signed by GitHub with no co-author, needs no review, unless it changes the
check's own workflow or script.

It stops accidents, not someone determined: whoever can comment as the owner can record a review that never happened.

- **Pull requests opened before the check existed** have no status until their next push or comment. Recording the
  review is enough.
- **A pull request from a fork, or with a merge conflict,** has no status after a push until there is a comment: GitHub
  gives the first a token that can only read, and runs nothing for the second. For a pull request
  from a fork, comment first: the status is set by a comment. Recording the review is enough.
- **A pull request moved to another base branch needs a new review,** of the same commit against the new base. The
  status belongs to the commit and does not change by itself, so do not merge on the old one.
- **`gh pr checks --watch` waits for the review too.** To wait for CI alone, use `gh run watch <run-id>`.
- **The status is `error`, or does not change after a comment.** Look at the newest run
  (`gh run list --workflow independent-review.yml`) and run it again (`gh run rerun <run-id>`). It reads the head commit
  and the comments afresh. A rerun uses the version of the check it first ran with; a new comment uses the one on `main`.
- **The check itself is broken.** Its script runs from `main`, so a pull request that fixes it cannot turn itself green. The
  owner takes `independent-review` off the required checks, the fix is reviewed and merged, and the owner puts it back:

  ```bash
  # Take it off:
  gh api -X DELETE repos/lukegalea/ash-coding-harness/branches/main/protection/required_status_checks/contexts \
    -f 'contexts[]=independent-review'
  # Put it back, then see that it is there, with the app_id of GitHub Actions (15368):
  gh api -X POST repos/lukegalea/ash-coding-harness/branches/main/protection/required_status_checks/contexts \
    -f 'contexts[]=independent-review'
  gh api repos/lukegalea/ash-coding-harness/branches/main/protection/required_status_checks --jq '.checks'
  ```

The rules are at the top of `.github/independent-review/independent_review.py`. The same script and workflow are in
several repositories: change them together.
