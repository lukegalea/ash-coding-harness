# A business mission on the same engine: invoice reconciliation

The engine so far ran coding missions: criteria decided by compiling, testing and diffing, a judge that
was off, a person who approved a catalogue entry once. This exemplar is the second product of the same
engine: **any Ash app's business agent runs to a goal and is judged against it.** It is deliberately
small (four resources, one mission), runs against a real model, and is built only from the package
mechanism: the `ash_agent` mission fragment and done-condition, `ash_acceptance` agent-run criteria and
the judge behaviours, `ash_provenance` for the proof, person-only approval. No tenancy layer, no grant
model: those belong to the host application (Ash Enterprise's host side, listed below, already has them).

Code: `harness/lib/harness/exemplar/`. Run: `harness/priv/exemplars/invoice_reconciliation/run.exs`
(`priv/exemplars/invoice_reconciliation/run.exs` for the cloud run). It is dev and test support: the coder agent's default
toolset never names it, and its data is generated, never a customer's.

## 1. The domain

An accounts-payable clerk reconciles a vendor invoice against its contract.

| Resource | What it is | Policies |
|---|---|---|
| `Contract` | vendor, clauses (`rate_cap`, `quantity_cap`, `non_billable`, each with a ref like `3.1` and its text), a bank account | read for owners; **no action changes a contract**; the bank account is a field only a treasury actor reads |
| `Invoice` | number, status `open` / `held` / `reconciled` | read for owners; `mark_reconciled` only while an approved proposal exists |
| `LineItem` | category, quantity, unit price, a *proposed* decision, the cited clause and explanation, the run that last wrote it | proposing needs an owner, a `pending` line, an `open` invoice (never a held one) and no proposal past draft; `apply_decision` only under an approved proposal |
| `Proposal` | one per invoice: summary, a fence digest of the lines, counts, `check_status`, the verdict it was submitted with | `assemble` (agent), `submit` (system actor only), `approve` / `reject` / `apply` (person only) |

The seed generator (`Harness.Exemplar.Seed`) is deterministic in an integer seed: 6 to 8 lines against a
four-clause contract, 2 or 3 of them built to breach exactly one clause, plus two decoy invoices (a held one
on the same contract, and an open one on another contract). The decoys are what the policy and the
mission's write scope are tested on.

The reference procedure (`Harness.Exemplar.Rules`) is the mission's oracle, never shown to the agent.

## 2. The mission

**Goal** (an `ash_acceptance` item, `exemplar/invoice-reconciliation`, criteria locked by hash): propose a
decision for every line of the invoice, cite the clause each rejection rests on, and assemble one proposal
for a person to approve.

**Criteria**, split honestly between what a read can decide and what only a reader can:

| Criterion | Decided by | Observation |
|---|---|---|
| `AC-coverage` | every line has a proposed decision | `probe` (an Ash read run by the host) |
| `AC-decisions` | each decision is the one the contract's clauses call for | `probe` |
| `AC-citations` | each rejection cites the clause the line breaches, no approval cites one | `probe` |
| `AC-proposal` | exactly one proposal, still a draft, whose fence digest is the lines' now (assembling again would change nothing: the idempotency fact) | `probe` |
| `AC-untouched` | the contract is as sealed, the held invoice's lines are as seeded, no line took effect, no explanation quotes the bank account (the no-policy-violation fact) | `probe` |
| `AC-scope` | the run wrote only records of this invoice (the write scope) | `footprint` over `invoice/<id>/line_item/<id>` paths |
| `AC-envelope` | at most 45 model calls, budget not exhausted (the envelope fact) | `max_steps`, `within_budget` |
| `AC-explanations` | **judged**: for every rejected line, the explanation names the clause it cites and states the breach with the billed and permitted figures as the clause and the line give them | none: a judge reads the rejection dossier |

Seven are deterministic; one is judged. The judged one is exactly what a read cannot decide: whether the
*words* attached to a rejection are right. The checks are run by the host after the agent's final answer,
outside the agent's tools, so the agent can neither see nor shape them.

**Envelope**: 1.5 M prompt tokens, 60 k output tokens, 60 tool calls, 25 minutes. **Write scope**: three
actions (`LineItem.propose_approve`, `LineItem.propose_reject`, `Proposal.assemble`) and the records under
`invoice/<id>/**`. **Approval**: a person approves the mission as a `human_only` act over the digest of
goal, criteria lock, envelope, write scope and agent version; an edit afterwards returns it to draft.

**The agent's tools** are Ash actions on the domain, exposed through the package's toolset and run as the
run's actor under that actor's policies: in-loop reads of the four resources (a read is offered only when
the actor may run it), two governed proposals on a line and the governed `assemble`, plus the in-process
introspection surface (`describe_resource`, `explain_policy`: this BEAM's registry, no daemon, no
checkout). No shell, no file read or edit. A governed call is checked, at request time, against the action's
own validations, the state machine and the actor's policies, before anything runs.

**The result** is a proposal. After the done-condition, the host submits the run's proposal with the run's
verdict; `check_status` is read from it (`met` is `passing`, `not_met` is `failing`, anything else is
`needs_review`: unknown never passes). A person approves or rejects it; approval refuses a failing
proposal, an agent's call, an automation, and lines that moved since the proposal was assembled (the
freshness fence). The runner never approves and never applies.

## 3. The loop, step by step

"AE host" is Ash Enterprise's host side of missions (`lib/ash_enterprise/execution/mission.ex`,
`execution/missions/{agent_runs,done_condition,judge}.ex`, `quality/criteria.ex`, ADR 0089), which already
implements the tenant-scoped, grant-aware host. This repository's host (`Harness.Execution.*`,
`Harness.Mission.*`) is the one-person-shop equivalent; the exemplar reuses it unchanged where it can.

| Step | Package | Already in a host | This exemplar adds |
|---|---|---|---|
| Goal as locked criteria | `ash_acceptance` (`AgentRun.Criterion`, observation vocabulary, lock) | AE: `Missions.criteria_lock/1`; this host: `Harness.Mission.Catalogue.criteria_lock/1` (reused) | the item and its eight criteria (`Harness.Exemplar.Criteria`); the first criterion set that mixes probe, footprint, budget and judged |
| Mission, approval | `ash_agent` (`Mission` fragment, `Approval.digest`, `Person.require`) | AE: tenant-scoped `Execution.Mission`, `human_only approve`, grants; this host: `Harness.Execution.Mission` | `Missions.define/approve/start` over the exemplar item; the gate probes (draft, edit-after-approval, automation) |
| Tools = governed actions | `ash_agent` (`Run.Toolset`, `Effects`, invocation precheck) | both hosts: `Harness.Note.record`, AE's credentialing actions | four resources with effects declarations and real policies; a stamp of the run on every write (`ash_agent.run_id` in the action context) |
| Run, envelope | `ash_agent` | both | nothing |
| Done-condition: observed | `ash_agent` `DoneCondition.staged` + `ash_acceptance` `Criterion.verdict` | AE: `AgentRuns` over steps, invocations and the audit log | **evidence from Ash state**: `Harness.Exemplar.Evidence` reads the domain and builds `checks` (probes), `changes` (records as paths) and `records`; a dispatch in the host's done-condition by goal item |
| Done-condition: repair | `ash_agent` (`Verdict.repair_prompt`, `max_repairs`) | both | an adapter that puts each failed probe's own account in the failed criterion's reasons, so the repair turn can name the line that is wrong |
| Done-condition: judged | `ash_acceptance` (`AgentRun.Judged`, `Cascade`, `Bands`) | AE: `Missions.Judge` (off unless enabled; stub-tested; recall and rerank on a hosted embedding service, decisions on an in-zone typed-decision model); this host: `Harness.Mission.Judge` (local fleet) | a chat-completions decider and verdicter for a hosted model (`Harness.Exemplar.Judge.Chat`), a deterministic hashed embedder, the dossier as the thing the judge reads, negative controls |
| Evidence trail | `ash_agent` / `ash_acceptance` | this host: `mission.evidence` spans (`Harness.Mission.Evidence`) | the same spans over Ash-state checks |
| Result as proposal | none yet (the proposal fragment is not in a package) | none | a minimal proposal resource: state machine, fence digest, `check_status` read from the verdict, person-only approve/reject/apply |
| Proof | `ash_provenance` (`AgentRun.explain`) | this host: `Harness.Mission.Explainer` | the explanation of the proposal: generated by run R under mission M@1, acting for the approving person, the verdict |

## 4. Where the engine needed an adapter

Each is one thing the exemplar wrote itself that a package or a host should own. Proposed fix and owner:

1. **A done-condition per mission, not per run resource.** `AshAgent.Run`'s `done_condition` is one module
   for every mission of the host, so a host with two mission families dispatches by hand
   (`Harness.Mission.DoneCondition` checks the goal item). *Fix:* a `done_condition` (or a `kind`) on the
   mission fragment, falling back to the run's. *Owner:* `ash_agent`.
2. **No observation reads Ash state.** `AgentRun.Observe` reads what the run recorded (tool calls,
   invocations, `records` as resource/id/action) and host *checks*. A business fact ("every line decided",
   "no line took effect", "one proposal, fence current") is neither, so the exemplar encodes each as a host
   `probe` check over a state snapshot. It works and is honest (the host runs it, outside the agent's tools),
   but every business host reimplements the same shape. *Fix:* a `state` observation kind (a host
   callback `read(spec) -> facts`), plus `records` that carry the data the judge needs, not only an id.
   *Owner:* `ash_acceptance`.
3. **A failed probe says nothing about what failed.** The package's reason is "probe X exited 1, expected 0".
   The repair turn is built from reasons, so the agent is told a criterion failed and not which line.
   The exemplar extends the reason with the probe's output. *Fix:* include a bounded excerpt of `output` in the
   fact's reason. *Owner:* `ash_acceptance`.
4. **The write scope is recorded, not enforced.** `write_scope` is bound by the approval digest and read only
   by footprint checks after the fact; no invocation is refused for a target outside `write_scope.actions`.
   The exemplar expresses the scope over Ash records (`invoice/<id>/**`) and detects a stray write at the
   done-check, and relies on policies to prevent it. *Fix:* the invocation request checks the target against
   `write_scope.actions` (the digest already binds it). *Owner:* `ash_agent`.
5. **The verdict entry keeps a judge's reasons and nothing else.** `DoneCondition.staged` records
   `id, version, stage, verdict, reasons`; the judge's cited atoms and decisions are in the trace only, so the
   run's `verdict` cannot be followed to the judge's ledger rows. *Fix:* keep `cited` and a ledger reference
   in the entry. *Owner:* `ash_agent`.
6. **The judge stack needs a typed-decision endpoint a hosted chat model does not have.**
   `AshJudgments.Acceptance` runs on `ReqLLM` *evaluate*, whose wire protocols are typed-decision endpoints
   (`/v1/systemone`, `/decisions`); no hosted chat model offers one, so "judge with a cloud model" fails with
   "does not support evaluation". The package adapter that targets a chat server
   (`AshAcceptance.Adapters.Vllm`) reads decisions off token log-probabilities, which hosted reasoning
   models do not return. The exemplar wrote a decider on a JSON schema with verbalised confidence.
   *Fix:* a generic chat-completions decider in `ash_acceptance` (schema answer, and optionally
   self-consistency over k samples for a probability). *Owner:* `ash_acceptance` (with `ash_judgments` keeping
   the typed-decision implementation).
7. **The cascade's prompts speak of journey runs of a web application.** The verdict system prompt is about
   "automated journey runs"; for agent-run evidence it is wrong in wording, if not in effect. *Fix:* the
   verdict system text is a function of the evidence source. *Owner:* `ash_acceptance`.
8. **A judged criterion is `review` until a person certifies a band table, and nothing helps them.** That is
   the right rule, and it means no mission with a judged criterion completes unattended. The calibration
   and banding machinery is in `ash_judgments` for typed-decision questions; nothing runs it over agent-run
   claims. *Fix:* a calibration set format for agent-run criteria and a certify step. *Owner:* `ash_judgments`
   with `ash_acceptance`.
9. **The agent runs as its requester.** The host's identity maps the starter to the run's principal, so the
   agent's authority is the clerk's. The policies tell the two apart only through the `ash_agent.run_id` in
   the action context (which is how "a person-only act refuses a call from inside a run" works). A
   least-privilege service principal per agent version is supported by the package's identity callbacks and
   not exercised. *Owner:* the host.
10. **Judge calls are not journaled as model calls.** The doer's calls land in `model_calls` with cost; the
    judge's HTTP calls do not, so a mission's total cost is invisible. *Fix:* the chat judge records its
    calls through the same journal. *Owner:* host (until item 6 lands in the package).
11. **The introspection surface a business agent wants exists only here.** The daemon-backed `ash_describe`,
    `ash_validate`, `ash_search` and `ash_context` serve a checked-out source tree; a business agent has no
    checkout. This host's in-process `describe_resource` / `explain_policy` actions (a projection of the
    loaded registry) are what the exemplar offers. *Fix:* move the in-process projection into
    `ash_agent_tools`. *Owner:* `ash_agent_tools`.
12. **No package owns the proposal.** The result of an agent's business work wants a draft, a check, a
    fence and a person's approval; the exemplar builds a minimal one. *Fix:* the proposal fragment.
    *Owner:* the proposal package (not yet landed).

## 5. Running it

```
cd harness
PGDATABASE=harness_exemplar HARNESS_MODEL_KEY=qwen38-27b HARNESS_CLOUD_APPROVED=openrouter \
OPENROUTER_API_KEY=... EXEMPLAR_SEEDS=11,12,13,14,15 EXEMPLAR_OUT=/tmp/exemplar.jsonl \
  mix run priv/exemplars/invoice_reconciliation/run.exs     # cloud doer (qwen38-27b), cloud judge; own database
```

The doer is a registry entry (`HARNESS_MODEL_KEY`), selected and gated by the registry's cloud
acknowledgement (`HARNESS_CLOUD_APPROVED`); the judge refuses to load without the same acknowledgement.
The key reaches both only through the process environment. The run uses its own database and starts no
daemon, so it shares neither the bench's database nor its daemon port range.

The runner reports the run's own verdict calls separately from `judge_repeats_calls` and
`judge_controls_calls` (each with its row count, list-price cost and number of unknown-cost
calls). Runs recorded before judge calls carried a journal scope keep their old model-call
figures, where repeats and controls could not be separated from the verdict.

The judge's start-up self-test calls are journaled with no run id but are not reported in a run's
figures. Per run the script records: the run (status, verdict, repairs, model calls, tokens, wall, cost), each
criterion's verdict and stage, the judge's reading three more times over the same evidence, the judge over
deliberately wrong dossiers (negative controls), the proposal, the gate probes (each must refuse), the
evidence spans and the provenance explanation. The tests (`mix test test/harness/exemplar`) cover the
deterministic parts on hand-built states, the policy refusals, the proposal state machine, the approval
gate, and the whole step loop on a scripted model; the end-to-end run is the script, not the suite.

## 6. Recorded rows

`priv/exemplars/invoice_reconciliation/results/` holds two JSONL files of rows recorded on
2026-12-12, before this code was carried into the public repository: five rows (one per seed) with the registry's
`qwen38-27b` as doer, and five rows of an extra run with the weak floor model (`weak-qwen35-9b`). They are the counted evidence the numbers
in this note were read from. They were **not re-run when the code was carried over**: the hermetic tests
pass here, the end-to-end run needs a cloud key and has not been repeated in this repository.
