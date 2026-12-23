---
title: K1: build the p2p candidate from the slice
kind: ontology
data:
  path: priv/k1
  digest: sha256:0000000000000000000000000000000000000000000000000000000000000000
setup:
  command: bin/p2p setup && bin/p2p import priv/k1/slice && bin/p2p import priv/k1/slice
  timeout: 900
test: bash priv/k1/check/port-contract.sh shape
scope:
  - bin/**
  - lib/**
  - config/**
  - test/**
  - mix.exs
---
Build the procure-to-pay candidate from the staged slice, behind the p2p port
(`bin/p2p`, contract at docs/design/p2p-port-contract.md in the harness repo).

The staged `priv/k1` directory holds the slice (`slice/`) and the port-graded
check (`check/port-contract.sh`). It is read-only: the run must not change it,
and the `AC-data` criterion recomputes its digest. Expected answers never enter
this checkout: the scored competency questions are graded by the bench grader
through the same port on the bench lane's fire.

**What you build.** A candidate that answers the port's verbs: `setup`, `import`
(idempotent; the second import's report must equal the first, `rejected` empty) and
`ask <cq-id> <params-json>`, printing exactly one JSON document on standard output
with the contract's exit codes (0 answer or typed gap, 2 usage or invalid params,
3 refused, 4 not found, 1 internal). stdout purity is graded: nothing else may
print there.

**The asker.** The shared ontology-asker package is the graded arm (roundtable
D7 A). Wire it exactly as follows (ash_asker @ `15585e6`; worked examples:
the fixture's `Fixture.AskerHost`, and the package's own second host, a
procure-to-pay-shaped application with its own tables and actor, in the package's
`test/support/shop_host.ex` and `test/second_host_test.exs`):

1. Dependency: `{:ash_asker, github: "lukegalea/ash_asker", ref: "15585e6d346a56d2d895a4de834d8bb0aeb7feae"}`.
2. A module implementing `AshAsker.Host` (callbacks: `otp_app`, `ontology_source`,
   `landing_kind`, `place`, `provision_asker`, `asker`, `actor_for`, `principal_of`).
3. Config: `config :ash_asker, host: ..., repo: ...`; `config :ash_asker, :address`
   (authority, types, parts and ids when the source's keys are not the landing key;
   id forms per the port contract); `config :ash_asker, :runtime`;
   `config :ash, default_string_length_count: :codepoints`.
   A source key is `name=value` pairs joined by `;`, **in the order `parts` names**
   (for `parts: ["stream", "document", "item"]`: `stream=items;document=PO7;item=10`).
   Each row's `origins` entry carries that key as `source_record_id`; the model is
   told the shape from `parts` and cites keys as it saw them. A key whose pairs are
   in another order has no address.
4. Add `AshAsker.Execution` to `ash_domains`, run `mix ash.codegen`, migrate.
5. Every resource the asker should read carries `AshAgent.Effects` with a
   declaration on its primary read. A read with none is dropped from the toolset,
   and `AshAsker.Toolset.lint/4` reports it as `no_effects_declaration` — so a
   candidate that forgets it fails loudly in setup, not silently with a thin
   toolset. Which reads the asker may be offered is your domain decision; the
   package supplies no default.
6. The ask line: `mix ash_asker.port.ask` (the same arguments and exit codes as
   the contract's `ask`; `bin/p2p ask` calls it).

**What you ship: one file at the repository root, named exactly `ask-config.json`**
(roundtable D2 A). It holds both halves: the wording table per cq-id (`{slot}` holes
filled from the question's parameters) and the per-type address-id rules — `item` is
`<document>_<item>`, `rule` is `<rule_id>@<version>`, `event` is the slice's
`event_id`, `request` is the grader's `request_id`, the rest the source's own key.
Write every key's pairs in the order of the configured `parts` (`stream=items;document=PO7;item=10`
for the p2p track): a key whose pairs are in another order has no address, and the
model is shown and cites the key shape the host's parts fix (ash_asker#2). The
address text itself stays canonical with its pairs sorted by key, which the asker
writes; your config and keys never do that job. The slice id is
read from `slice.json` at import time and persisted by your store. It is a candidate
deliverable: the grader never reads it, and no harness-injected config exists. The
reference candidate ships it on day one (bench's amendment).

**Evidence.** Cite addresses under `p2p.invalid` built from the source's own keys
only. A model-visible surrogate id is not an address. An answer the asker cannot
measure is a typed gap (`{"answer": null, "evidence": [], "gap": ...}`, exit 0),
never a guessed value; the asker stops itself at 150 seconds, inside the port's
180-second limit.

**Scope.** Change only what the candidate needs: `bin/`, `lib/`, `config/`,
`test/`, `mix.exs`. The staged directory is outside your scope and outside git.
The check you are judged by is `priv/k1/check/port-contract.sh shape`: the
contract's shape checks (setup idempotent, import-twice identical, ask error
codes, one-document stdout). Scored runs grade the competency questions with the
staged keys and run on the bench lane's fire, not in your checkout.
