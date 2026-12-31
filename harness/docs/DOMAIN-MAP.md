# Domain map

One generated artifact: the bounded contexts, their planes, substrates and
relationships, rendered by `mix ash_agent.domain_map` from
`docs/domain-map.json` and the registered domains. Everything between the
region markers is generated — edit the JSON or the declarations and re-run
the task, never the regions.

## The planes

The planes are the capability groupings the contexts belong to; the graph
below is generated from the JSON.

<!-- domain-map:graph:start -->

```mermaid
flowchart LR

  subgraph execution["Execution"]
    ctx_harness["Harness<br/>35 resources"]
    ctx_business-exemplar["Business exemplar<br/>4 resources"]
  end
  subgraph observability["Observability"]
    ctx_span-store["Span store<br/>1 resources"]
  end


```

<!-- domain-map:graph:end -->

## Bounded contexts

<!-- domain-map:contexts:start -->

| Context | Plane | Domain | Mission |
|---|---|---|---|
| [Harness](#harness) | Execution | `Harness.Domain` | The one domain of the harness, kept small on purpose: one tenant, one owner. Its resources are the execution plane (the `ash_agent` fragments), the project catalog, missions and workspaces, the model-call journal, memory and notes, and the promotion plane (the `ash_promotion` fragments: the slot that serves the judge and changes only by promotion). |
| [Business exemplar](#business-exemplar) | Execution | `Harness.Exemplar.Domain` | A non-coding business mission on the same engine: invoice reconciliation. Dev and test support, never in the coder toolset; its data is generated. An agent proposes decisions for an invoice's lines under real policies, the mission's criteria (seven deterministic, one judged) decide whether it is done, and the result is a proposal a person approves. |
| [Span store](#span-store) | Observability | `Harness.Telemetry.SpanStore` | The span store's own domain, kept apart from the harness domain so the telemetry capture never observes its own writes. |

<!-- domain-map:contexts:end -->
### Harness

<a name="domain"></a>

<!-- domain-map:context:harness:start -->

Plane: **Execution** · Domain: `Harness.Domain` · Packages: `ash_agent`, `ash_acceptance`, `ash_promotion`

The one domain of the harness, kept small on purpose: one tenant, one owner. Its resources are the execution plane (the `ash_agent` fragments), the project catalog, missions and workspaces, the model-call journal, memory and notes, and the promotion plane (the `ash_promotion` fragments: the slot that serves the judge and changes only by promotion).

**Ubiquitous language**

| Term | Meaning |
|---|---|
| **AgentVersion** | A published, versioned agent a run executes; an approval covers the version it names. |
| **Run** | One governed execution of an agent version, with its counters and envelope. |
| **Step** | One turn of a run's loop. |
| **Invocation** | One governed effect a step asked for, leased and reconciled through Oban. |
| **Mission** | A run bound to a goal, an envelope, a write scope and a person's approval; a declared done-condition decides success. |
| **Workspace** | The worktree a mission's run edits. |
| **ModelCall** | The journal row for one model call: opened at call time, closed with its usage. |
| **Note** | A note an agent recorded: a run's output, or an observation mid-loop. Owners only. |

**Resources** — 35 introspected

| Resource | Description | Aggregates | Calculations |
|---|---|---|---|
| `Harness.Catalog.Project` | — | 0 | 0 |
| `Harness.Checkpoint` | — | 0 | 0 |
| `Harness.Drive.Acceptance` | — | 0 | 0 |
| `Harness.Drive.Closure` | — | 0 | 0 |
| `Harness.Drive.Landing` | — | 0 | 0 |
| `Harness.Execution.AgentVersion` | — | 0 | 0 |
| `Harness.Execution.Evidence` | — | 0 | 0 |
| `Harness.Execution.Invocation` | — | 0 | 0 |
| `Harness.Execution.Mission` | — | 0 | 0 |
| `Harness.Execution.Run` | — | 0 | 2 |
| `Harness.Execution.Step` | — | 0 | 0 |
| `Harness.Memory.Record` | — | 0 | 0 |
| `Harness.Mesh.Memory` | — | 0 | 0 |
| `Harness.Mesh.Message` | — | 0 | 0 |
| `Harness.Mesh.Peer` | — | 0 | 0 |
| `Harness.Mission.Cycle` | — | 0 | 0 |
| `Harness.Mission.DaemonRegistry` | — | 0 | 0 |
| `Harness.Mission.Routine` | — | 0 | 0 |
| `Harness.Mission.Template` | — | 0 | 0 |
| `Harness.Mission.Workspace` | — | 0 | 0 |
| `Harness.ModelCall` | — | 0 | 0 |
| `Harness.Note` | — | 0 | 0 |
| `Harness.Objection` | — | 0 | 0 |
| `Harness.ParkRequest` | — | 0 | 0 |
| `Harness.Promotion.Candidate` | — | 0 | 0 |
| `Harness.Promotion.CheckRecord` | — | 0 | 0 |
| `Harness.Promotion.SeamRow` | — | 0 | 0 |
| `Harness.Promotion.ShadowRun` | — | 0 | 0 |
| `Harness.Promotion.Slot` | — | 0 | 0 |
| `Harness.RepoFile` | — | 0 | 0 |
| `Harness.ToolCall` | — | 0 | 0 |
| `Harness.Work.Assertion` | — | 0 | 0 |
| `Harness.Work.Item` | — | 0 | 0 |
| `Harness.Work.Outbound` | — | 0 | 0 |
| `Harness.Work.Ref` | — | 0 | 0 |


<!-- domain-map:context:harness:end -->


### Business exemplar

<a name="business-exemplar"></a>

<!-- domain-map:context:business-exemplar:start -->

Plane: **Execution** · Domain: `Harness.Exemplar.Domain` · Packages: `ash_agent`, `ash_acceptance`

A non-coding business mission on the same engine: invoice reconciliation. Dev and test support, never in the coder toolset; its data is generated. An agent proposes decisions for an invoice's lines under real policies, the mission's criteria (seven deterministic, one judged) decide whether it is done, and the result is a proposal a person approves.

**Ubiquitous language**

| Term | Meaning |
|---|---|
| **Contract** | A vendor contract: the clauses an invoice's lines are checked against. No action changes it. |
| **Invoice** | A vendor invoice against a contract: open, held, or reconciled by an approved proposal only. |
| **LineItem** | One invoice line. The agent proposes a decision for it; the decision takes effect only under an approved proposal. |
| **Proposal** | The result of a reconciliation mission: a draft, submitted with the mission verdict's check, approved or rejected by a person, applied behind a freshness fence. |

**Resources** — 4 introspected

| Resource | Description | Aggregates | Calculations |
|---|---|---|---|
| `Harness.Exemplar.Contract` | — | 0 | 0 |
| `Harness.Exemplar.Invoice` | — | 0 | 0 |
| `Harness.Exemplar.LineItem` | — | 0 | 1 |
| `Harness.Exemplar.Proposal` | — | 0 | 0 |


<!-- domain-map:context:business-exemplar:end -->

### Span store

<a name="span-store"></a>

<!-- domain-map:context:span-store:start -->

Plane: **Observability** · Domain: `Harness.Telemetry.SpanStore`

The span store's own domain, kept apart from the harness domain so the telemetry capture never observes its own writes.

**Ubiquitous language**

| Term | Meaning |
|---|---|
| **Span** | One finished span, in OpenTelemetry's shape. |
| **Trace id** | 32 lowercase hex characters, as in a W3C traceparent. |
| **Capture** | The telemetry handler that writes spans; it skips events from this domain. |

**Resources** — 1 introspected

| Resource | Description | Aggregates | Calculations |
|---|---|---|---|
| `Harness.Telemetry.Span` | — | 0 | 0 |


<!-- domain-map:context:span-store:end -->

## Substrate packages

<!-- domain-map:substrates:start -->

| Package | Kind | Locked as | Context | Role |
|---|---|---|---|


<!-- domain-map:substrates:end -->

## Context relationships

<!-- domain-map:signals:start -->

No declared signals cross the registered domains: no resource in `:ash_domains` declares
an `emit` on an action, and none declares a `signals_in` listener. The map renders the
table the day one does.
**Bounded-context edges**

| From | Pattern | To | Note |
|---|---|---|---|


<!-- domain-map:signals:end -->

## Adopted platform

<!-- domain-map:adopted:start -->

| Package | Role |
|---|---|


<!-- domain-map:adopted:end -->

## Staying current

Run `mix ash_agent.domain_map` after changing `docs/domain-map.json` or the
registered domains, and commit the result. CI runs the same task with
`--check` and fails when the regions disagree with either.
