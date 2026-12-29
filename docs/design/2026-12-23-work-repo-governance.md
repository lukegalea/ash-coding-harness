# Work, repositories and governance as one ontology

A coding agent should not spend its time on git, on bringing up an environment, on a ticket system's
tool surface, or on finding out who may decide what. Those are declarable. This note proposes three
`ash_*` packages that declare them, and the small set of operations an agent calls instead.

It is a proposal. Nothing here is built. The spike (below) decides whether the sync core fits before
any package is created.

## What the research says

| Finding | Source | Consequence |
|---|---|---|
| Two agent pull requests open at once hit a textual merge conflict 19.8% of the time (same agent) and 41.7% (different agents). About 42% of conflicts are structural (add/add, modify/delete). Build and semantic conflicts are not counted, so these are lower bounds. | Xu et al., arXiv 2607.04697 | Schedule parallel work by file scope. Resolving afterwards is the expensive way. |
| One worktree and branch per agent from a freshly fetched base, file-disjoint tasks, integrate one at a time, keep per-worktree ports and databases out of the repository. | agentpractices.dev BP-0035 | `Harness.Drive.Checkout` does the first half. Scope-aware scheduling and serial integration are missing. |
| LLMs match the developer's resolution on about 55% of real Java merge conflicts, against 36% for the best traditional tool. | arXiv 2607.27674 | A narrow rebase task whose tests decide the outcome. Never trusted on its own. |
| OpenHands resolves 39–57% of repository-setup tasks and wastes 38–69% of its steps. Failures: skipped test tooling, invented constraints, setup that does not survive a new shell. | SetupBench, arXiv 2507.09063 | Do not make the agent bootstrap. Provision first, check, then hand over. |
| Automated environment construction reaches roughly 30–45%. | EnvBench (arXiv 2503.14443); Repo2Run | Declare the environment per repository. Do not infer it. |
| Palantir's Global Branching forks the ontology, data, functions and applications together, and merges them back after review. | Palantir documentation | A branch is a transaction over the system of record. It is not a virtual git. |

Two vendor-reported merge benchmarks were read and not relied on.

## Three packages and one rule

The rule: **an agent calls named operations; deterministic code runs git, the forge API and the
ticket API.** The model sees diffs, verdicts and plain data. It never composes a `git` or `gh`
command and never holds a ticket-system tool surface.

| Package | Declares | Operations an agent calls |
|---|---|---|
| `ash_repo` | Repository (provider, org, gate command, environment contract, branch rules), Workspace, Change (branch, base, head, write scope), Integration queue entry, ChangeSet (cross-repo ordering), Pin | `workspace.provision`, `change.checkpoint`, `change.propose`, `integration.land`, `pin.move` |
| `ash_work` | WorkItem (kind, state, parent, owner, `regarding`, external references), sync with each source system | `backlog.next`, `claim`, `update`, `link` |
| `ash_governance` | Tension, Proposal, Objection, Agreement, Role, Circle, Domain | `tension.raise`, `proposal.form`, `consent.object`, `consent.consent` |

`Change.regarding` links a repository change to a WorkItem. A Proposal can produce WorkItems. An
adopted Agreement lands as a Change.

## How the ecosystem fits

The hard part of "one ontology mapped onto several source systems" is the shape of `ash_mdm` plus
`ash_discrete_business_events`, applied to work items.

| Need | Package |
|---|---|
| Land each system's changes: raw payloads as version history, cursor as data, delivery-level idempotency, hash-chained ledger | `ash_discrete_business_events` |
| Map both ways per system, organisation and project: versioned, validated before activation, decode tables checked for completeness and injectivity | `ash_mdm` mappings |
| The same item in two systems: candidates banded admit, review or omit, with a steward queue | `ash_mdm` match rules |
| Which system wins per field: append-only assertions with their origin, folded into the value | `ash_mdm` survivorship and assertions |
| Why a value is what it is | `ash_provenance` |
| "Ready to start", "may land", with unknown never a pass | `ash_rules` |
| Which transitions and gates apply, versioned, so an auditor can see which version decided which case | `ash_decisions` |
| Provider calls with a pinned spec and `reconcile_with` on non-idempotent creates | `ash_operations`, `ash_operations_github` |
| Branch-protection drift as a finding | `ash_compliance` |
| Done criteria per work item | `ash_acceptance` |
| Timed consent windows, landing and approval processes | `ash_bpmn` |
| Person-gated adoption bound to an exact version | `ash_signatures` |
| Audit and history | `ash_events`, `ash_events_chain`, `ash_versions` |
| An ambiguous match or objection proposed by a model, decided by a person or a table | `ash_judgments` |
| Agent-facing surface | `ash_agent_tools`, `ash_acp` |
| Human surface | `ash_studio`, `ash_a2ui` |
| Scheduling by file scope (optional; interval overlap suffices first) | `ash_planning` |

Not relevant: `ash_strangler` (legacy Postgres schemas, not HTTP APIs), `ash_paper`,
`ash_greenmask`, `ash_evidence`.

## Two-way sync

```text
source system --webhook or cursor--> land --> ingress mapping --> assertions (with origin)
      ^                                                                 |
      |                                                         match + survivorship
   egress mapping <-- canonical WorkItem <-------------------------------+
      |
   outbox --> provider operation --> reconcile
```

- **Survivorship is per attribute.** Humans own title and description in the system they edit;
  the harness owns state, branch and evidence links. A system that owns a field for one project
  need not own it for another.
- **Echo.** A write we make comes back as a webhook. Each outbound write records its delivery key
  and the source's version, and the echo is recognised and not re-applied. The spike must prove this
  first.
- **State.** A canonical state set is small. Each system's workflow maps to it through a decode
  table. Many statuses to few is many-to-one, so mappings are per project and carry a declared
  default.
- **Jira state changes are transitions.** Which exist depends on the project's workflow and a
  request can be refused. Egress for state is: request a transition, read it back, reconcile.
  Plane and Linear set state directly.
- **Linear is GraphQL only.** `ash_operations` pins an OpenAPI 3 document. Linear needs an upstream
  ask or a thin first adapter. Jira Cloud, Forgejo and GitHub publish OpenAPI. A Plane specification
  has not been confirmed.
- **Repository state is mostly one-way** (branches, pull requests, protection rules) plus verbs.
  Backlog state is the real two-way problem.

## Integration, environment and pins

- **Scope as a lock.** A mission already has a write scope. Two active changes with overlapping
  scope run in sequence. `integration.land` fetches, rebases, reruns the repository's gate, then
  merges one change at a time. A rebase that conflicts starts a narrow `continue` run (see
  `parked-runs.md` and `drive.md`) whose tests decide the outcome.
- **`pin.move`** replaces the hand sequence for moving a vendored upstream pin: sync vendors, get
  dependencies, run codegen, run the tests, write the pin log entry, open the pull request. It
  refuses an upstream commit that is not merged.
- **Environment contract.** Each repository declares an idempotent `bin/prepare` and a ready check
  (a one-line command that prints a literal success or failure string, as SetupBench does). The
  harness runs it before the agent starts and ends the task `env_blocked`, with the log, if the
  check fails. It never lets the agent bootstrap. Isolation tiers: a worktree with a copied warm
  `_build` and `deps` and its own database (default; build time not yet measured); a
  devcontainer only when services collide; a managed remote workspace for fleet or cloud runs.
  This is the same class as issues #163 and #164, where a fresh task checkout cannot find its
  dependencies.

## Governance in the ontology

The S3 loop (tension, driver, proposal, consent, adopted agreement, evaluation) is process state,
and should not depend on one ticket system's workflow engine when the work spans several.

| Step | Becomes |
|---|---|
| Tension with a driver (situation, effect, need, impact) | `Tension`; all four fields required, so a vague one is refused at the action (`ash_rules`) |
| Who may raise, object or decide | Role, Circle, Domain; a domain names the files or systems it controls |
| Blast radius: agent consent or a human round | A decision table (`ash_decisions`). Shared policy, spend and human accountability always require a person |
| Objection test | An objection is valid only if it names an evidenced harm and what would remove it. A model may propose; a person or the table decides (`ash_judgments`) |
| Consent window, silence as consent for a reversible change | Timers (`ash_bpmn`) |
| Adoption | Signed by a person, bound to the version (`ash_signatures`) |
| Logbook | Append-only, hash-chained (`ash_events`, `ash_events_chain`) |
| Evaluate at `review_by` | An overdue review raises a tension automatically |

The adopted text stays in git. An adopted Agreement lands as a pull request through
`integration.land`, and the Agreement row records the commit. The first instance is the programme's
own three-lane protocol: lanes become a Circle with Domains, and the rule "decisions live on the
forge" becomes "decisions live in the ontology and project to the forge".

## Any developer, any provider: profiles

A developer or organisation declares providers in a **profile file**, never in code:

```toml
# .harness/profiles.local.toml   (gitignored; profiles.example.toml is committed)
[work.main]
kind        = "plane"            # plane | jira | linear
base_url    = "https://plane.example.org"
workspace   = "my-team"
credential  = { env = "PLANE_API_TOKEN" }   # a reference, never a value
mapping     = "plane-default"

[repo.github-acme]
kind        = "github"           # github | forgejo
org         = "acme"
credential  = { env = "GITHUB_TOKEN_ACME" }
gate        = "mix precommit && mix test"
```

- Profiles are per developer and are not committed. A committed example shows the shape.
- A credential is a *reference* resolved at call time: an environment variable name, a file, or a
  secret-manager path through a resolver behaviour. A value is never an action argument, a log line
  or a stored row.
- The harness ships with zero provider defaults. A developer with only GitHub configures only that.
- A provider is an adapter behind a behaviour. Moving from one system to another is a profile and a
  mapping change, not a code change. Mappings are data (`ash_mdm`), so a new project's workflow
  needs no release.
- Hosts, organisations and tokens belong to the profile. None is committed to a repository.

## Order

1. **Spike (throwaway):** one item from each of two providers through land, map, match, survive,
   a canonical WorkItem and back out, with the echo recognised. Runs against recorded fixtures
   first, so it spends nothing; real sandboxes come after the fit is known. Decides whether
   `ash_mdm` fits or a thinner core is needed.
   **Ran and passed (2026-12-23, 11 probes, throwaway project, no network):** two fixture payload
   shapes (Plane-style and Linear-style) map onto one canonical attribute set; two systems
   disagreeing on a field keep both assertions with the declared standing rule deciding
   (`most_recent`, `source_rank`, and a person's edit beating any import, retracted cleanly); the
   echo converges — a decision written to both systems, repeated back by both webhooks, changes
   nothing and triggers no second write, while a real later change in one system wins and reaches
   only the other; the fold is order-independent, so a replayed webhook cannot flip a value;
   reference matching separates the same work in two systems from unrelated work. The one refusal
   worth recording: a list-valued source field (`assignees[].email`) is refused as `:ambiguous_list`
   rather than silently taking the first element — multi-valued fields need an explicit declared op
   in the mapping, the same refuse-don't-guess posture as the rest. Verdict: `ash_mdm` fits; no
   thinner core needed.
2. **`ash_repo`:** environment contract and provision gate, then `integration.land`, then
   `pin.move`.
3. **`ash_work`:** two-way for the first two providers, then Jira transitions.
   Landed as harness modules under `Harness.Work`, as `ash_repo` landed, since the harness is
   its first consumer: the canonical item, its references, the assertions and the ingress with
   the echo, the policy as data, and the agent's verbs; then adapters for Plane and Linear's
   notifications. Both systems sort their states into a few workflow groups that are stable
   across projects, so an adapter decodes by group first and lets a per-project table override
   by state name; a state it cannot place says nothing. Writing back to a system, and Jira's
   transitions, are not built.
4. **`ash_governance`:** can run beside the spike; it needs no provider sync.
5. Forgejo and multi-organisation GitHub adapters, scope leases, cross-repository ChangeSets,
   Studio screens, a dispatcher hook that submits a Drive task from a backlog event.

## Not verified

- Whether `ash_mdm`'s golden-record model fits work items: answered by the spike above. Its
  sources were read at the mapping/assertion/survivorship/match surface the spike exercises, not
  in full.
- A downloadable Plane specification to pin.
- Cache-warm worktree build times.
- Dataverse and the Common Data Model were read at the entity headers only. The model borrows
  their pattern (a generic activity base, a task subtype, a polymorphic "regarding" link, a task
  hierarchy) and none of their schema.
