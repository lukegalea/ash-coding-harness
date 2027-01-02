# `ash_mdm` evaluation for the work-item sync

Issue #234. Evaluated at the pinned commit (`ash_mdm` `eea1c68605291849316de9d3aef6122db54a201c`, `harness/mix.lock`) against `Harness.Work` and the two-provider requirement of #174. The package README, `usage-rules.md`, `docs/pieces.md`, the resource macros and the current `Harness.Work` modules were read; no live provider round trip was run because the harness account has no provider credentials and none may be added.

## Recommendation

**Adopt and extend `ash_mdm`.** Keep the existing `AshMdm.Assertions` / survivorship fold as the provenance and conflict core, add `AshMdm.Mapping` for provider field/state tables, and add match candidates plus a steward queue for cross-provider identity. Keep `Harness.Work.Ref` as the explicit external-id table, `Harness.Work.Outbound` for echo recognition, and provider transport in the adapters/`ash_operations`. Reconcile drift in harness code.

Do not build a second assertion/fold/provenance core, and do not try to make `ash_mdm` own HTTP providers or outboxes: it is master-data mapping, matching and assertion folding, not a sync transport.

## What `ash_mdm` gives as-is

| Surface | Gives | Already used by `Harness.Work`? |
|---|---|---|
| `{:attribute_assertion, ...}` resource macro + `AshMdm.Assertions.fold/3`, `wrap_value/1`, `origin_kinds/0` | Append-only statements with origin (`origin_kind`, `origin_ref`, source, observed_at), dedupe/retraction, declared survivorship (`non_null`, `source_rank`, `most_recent`, `most_complete`, `steward_override`), origin ranking, chain depths and incumbent tie-break | **Yes.** `Harness.Work.Assertion` uses `:attribute_assertion`; `Harness.Work.Fold` calls `AshMdm.Assertions.fold/3`; `Harness.Work.Policy` is the survivorship policy; `Harness.Work.Land` and `Harness.Work` write assertions. |
| `{:mapping, ...}` resource macro, `AshMdm.Mapping.Evaluator/Validator/ContentHash/Diff`, closed operator set | Versioned ingress/egress mappings as data: draft → validate → activate, total accounting, decode tables with defaults, cast validation, immutable versions and diff | **No.** Plane, Linear and GitHub adapters decode state/group/field mappings in code today. |
| `{:match_rule_set, ...}` + `{:match_candidate, ...}` + `AshMdm.Match`, `Match.Describe`, `Learning`, `Tuning`, `Tuning.Split` | Deterministic/fuzzy matching as data, score/explanation/comparisons kept on candidates, host banding (`admit`/`review`/`omit`), steward proposals and measured tuning | **No.** `Harness.Work.Ref` identifies one external thing by `(system, project, external_id)` and rejects a second link as a conflict; there is no cross-system candidate or steward review. |
| `{:completeness_profile, ...}`, `{:attribute_gap, ...}`, `{:resolver, ...}`, `AshMdm.Completeness`, `Resolution` | What a golden lacks and why, rebuildable gaps, and a pure plan for filling gaps | **No.** |
| `AshMdm.Explain`, provenance integration | Explanations on the `ash_provenance` contract, compared values only by digest | Assertions carry provenance; no `Explain` wrapper is built for work items. |

`ash_mdm` ships no policies, screens or tenancy; the host supplies them. It needs PostgreSQL 18 and the harness already carries the required `ash_events` fork and `scoped_env` override in `harness/mix.exs`.

## Measured against #174

### 1. Identity — partial

What exists: `Harness.Work.Ref` has a unique `(system, project, external_id)` and one ref per item per source project; `Harness.Work.link/5` explicitly names an item in another system and refuses a ref already owned by another item as `{:conflict, other_item_id}`. This is stable across round trips and does not guess.

What is missing: `ash_mdm` has no external-provider identity table; its match candidates match staged/golden records or golden pairs, not a provider ref to a ref. There is no candidate/matching or steward queue for deciding that a Plane issue and a Linear issue are the same work. **Extension:** keep `Ref` as the authoritative external-id table, declare a match rule set over `Harness.Work.Item` title/description/ref keys for cross-provider candidates, band `review` to a steward queue, and let only a steward/confirmed match create the second `Ref`. Never auto-link on a fuzzy score.

### 2. Two-way provenance — strong

`Harness.Work.Land` writes `Harness.Work.Assertion` rows with `origin_kind` (`:human`, `:import`, `:judgment`, ...), `origin_ref` (who/which system/project/version), `source` and `observed_at`; `Harness.Work.Fold` materialises the held values; `Harness.Work.Egress` writes only harness-owned statements; `Harness.Work.Outbound` records delivery keys/versions and the incoming echo is skipped. `harness/test/harness/work/adapter_test.exs` and `egress_test.exs` cover signed Plane and Linear notifications, echo recognition and a two-provider round trip through adapter stubs.

Gaps: provider decode still hand-maintains state/group tables in `Harness.Work.Adapter.Plane`/`Linear`/`GitHub`; there is no declarative `AshMdm.Mapping` version for those fields, and no live-provider proof (credential/network gate).

### 3. Conflict semantics — strong for fields, missing for cross-system duplicates

`Harness.Work.Policy` declares per-attribute survivorship (`non_null` for person-owned title/description, `source_rank` with `"harness"` first for state/owner/kind); `Fold` delegates competition to `AshMdm.Assertions.fold/3`, so conflicting statements are resolved by the declared rule with provenance, never silently overwritten. `Harness.Work.Egress` only pushes the standing harness statement.

Gaps: a duplicate identity conflict is rejected at `Ref.link` (`{:conflict, other_item_id}`) rather than queued as a review candidate; equal-rank field conflicts have no tension/steward flow (the fold picks by declared order, with the winning statement visible). Match candidates and a steward queue cover duplicates; a separate tension record is governance work (#176).

### 4. Reconciliation — weak

What exists: `Harness.Work.Import.Plane`/`Import.github` read whole lists as preview/apply; webhooks land changes; `Outbound` stores the version after an egress write. There is no periodic reconciliation that compares canonical items and their refs against provider records, reports drift as data, or repairs it, and no cursor/ledger for incremental reads in the work sync. `ash_mdm`'s completeness/gap planner is per golden attribute, not provider drift. **Extension:** add a harness reconciliation job/table (or use `ash_discrete_business_events` for the source ledger/cursor) that reads each provider, compares provider state/fields with the folded item and latest `Ref`/`Outbound` version, records drift, and feeds repairs as ordinary landings/egress with delivery keys. Unknown/unreadable provider state is `unknown`, never a repair.

## What the host would declare

- `config :ash_mdm, :allowed_targets, %{"Harness.Work.Item" => Harness.Work.Item}` (required by `AshMdm.Mapping`; it fails closed with no list).
- Provider mapping versions (Plane/Linear state groups, per-project overrides, field rules) with `decode` defaults where the mapping is many-to-one; adapters keep only payload/transport code.
- `mdm_mapped_attributes` on `Item` or total mappings covering every governed attribute (`title`, `description`, `state`, `owner`, `kind`).
- Match rule set(s), a host band table, and `AshMdm.Resources` match candidate/macro resources (with their migrations) for cross-provider identity; a steward confirmation writes `Ref.link`.
- Survivorship policy as now (`Harness.Work.Policy`), completeness profiles if gaps are wanted, and host policies on all MDM tables (`ash_mdm` ships none).

## Blockers and follow-ups

- Live two-provider round trip and real provenance rows: **not done**; needs provider credentials/tokens and approval, which the harness account does not have. Tests with recorded/stubbed responses exist for adapters and egress; the real-provider proof remains open.
- No code was refactored in this evaluation; the evaluation recommendation is to adopt-and-extend in small steps: (1) declare Plane/Linear mapping data and migrate state tables; (2) add match-candidate/steward queue with explicit `Ref.link`; (3) add reconciliation/drift; (4) run the live two-provider proof.
