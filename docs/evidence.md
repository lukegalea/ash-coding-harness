# How the results were produced

Backing document for the "How well it works" table in the [README](../README.md). It records
the bench protocol, what was adopted on the evidence, what was turned down, and the weak
spots. The per-decision detail lives in the [design notes](design/README.md).

## The protocol

| Piece | What it does |
|---|---|
| Rule first | Arms, tickets, pass/drop rules and the verdict statistic are written down before any row is read |
| Paired draws | Two arms run adjacent on the same tickets under the same caps; the unit of evidence is the paired per-ticket difference |
| Call-level instruments | Token, wall and refusal measures come from the per-call journal (`Harness.Bench.CallLevel`) as paired ratios with a bootstrap interval; a resolution count on a dozen tickets cannot carry a verdict |
| Contamination detector | Every bench row is annotated `clean` / `probed` / `contaminated` / `tampered` by scanning the run's tool calls for the bench's hidden machinery |
| Repeat-draw pooling | `Harness.Bench.Pool` pools N draws of one arm (pooled sums with a seeded paired percentile bootstrap) and compares an arm with its own earlier draw |
| The corpus | Tickets, hidden checks and setup fixtures live under `harness/missions/m1-ash-bench/`; a replay table pairs run keys with the draws they belong to (`harness/priv/bench/corpora.example.json`) |

## What the evidence supports

- The governed loop: budgets, write scopes, deterministic checks first, journeys next, a judge
  or a person only when the facts cannot decide; acceptance digests over the change and the
  agent version; a stale approval fails closed.
- The command catalog as the default shell surface: on the confirming paired draw, no
  resolution loss with less wall and fewer tokens; refusals fall; raw shell remains the
  journaled fallback.
- `apply_edit` as the default edit tool: structured, locked per path, rebased when the file
  moved under it.
- Stalled model streams retried inside the step lease; the lease is an inactivity limit.

## What was measured and turned down

- Steering in any form — prompt clauses, observation notes, priors, success patterns — moved
  no tool choice across three draws; only deterministic routing did. Those mechanisms stay
  in the tree behind default-off flags.
- Coder-prompt slices priced by a journal replay census (observation notes) were left off.

## Weak spots

- On the hardest tickets the local 27B model can spend the full 45-minute wall cap without
  resolving a ticket.
- A tier saturates once the model masters it; only the discriminating cells carry signal.
- A judged criterion ends in a person's review by design until a band table is certified.
- One draw on a small ticket set is one ticket per effect: read any single-draw number as a
  lead, not a verdict.

## Where the numbers live

- [The bench method and instruments](design/bench-v3-and-instruments.md)
- [The intent plane](design/2026-12-10-intent-plane.md) and [the command catalog](design/2026-12-11-command-catalog.md)
- [Infrastructure fixes](design/infrastructure-fixes.md)
- [The benchmark](benchmark.md): arms, tickets and scoring
