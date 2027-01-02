# Vendor pins

The `vendor/` checkouts are **gitignored standalone clones** (each keeps its own
`.git`); this file is the tracked pin record. On a fresh machine, re-clone from
the upstream remotes and check out the pinned SHAs, then `devenv up`.

The pins are GitHub commits, so any machine with HTTPS access to
github.com can bootstrap them.

| Repo | Pinned SHA | Branch at pin | mix.exs `elixir:` | Upstream (origin) |
|---|---|---|---|---|
| `ash_agent` | `1ed8dd0822370b820867fce92d162f4b1a62dcf6` | `main` (2027-01-02: #153 a run can be repaired on a host that encrypts its output; includes #152 unfinished checks, a basis set on a create and a route that exits, #151 a done-condition that ends its step is tried three times then a person decides, #150 exact approval basis comparison, #149 review check for Dependabot changes, #148 done-condition follow-ups, and #147 an approval basis that was retired still loads and is never written; earlier #146 review status, #145 naming what a judge, route or recorder raised by its type, #144 named `done_condition` looked up in the host's `done_conditions`, #143 independent-review status, #142 mission-level `done_condition`, #141 a judge's account safely stored, #140 cited atoms and results, #134 delegate amounts, provide seam #130/#131, usage-rules check #132 and docs #133) | `~> 1.20` | `https://github.com/lukegalea/ash_agent.git` |
| `ash_agent_tools` | `0ffe583` | `master` (merge of the #75 ref-pin drop, 2026-12-30: #75's describe_action effects + ash_agent behind the optional-concept gate; the needs/fails ref pin dropped after ash_agent#124 merged) | `~> 1.20` | `https://github.com/lukegalea/ash_agent_tools.git` |
| `ash_judgments` | `48e86314833cdc5f68cb4440e626b04a0a67692c` | `main` (head after #85, 2026-12-30: the Acceptance verdict answers the instrument's confidence; a declared packet asks a companion extraction for its citations; citations asked as one choice per atom; every configuration read through `scoped_env`) | `~> 1.20` | `https://github.com/lukegalea/ash_judgments.git` |
| `ash_acceptance` | `f3ad3e9d20c363fd1316ea2bdc596bf43c29bfe9` | `main` (merge of #77, 2027-01-02: bind a band table to its instrument and read only whole chat answers in range; includes #76 review-status trigger fix, #75 ChatCompletions adapter (now usable; it gives no verdict confidence, so its results stay review), #74 independent-review status and #71 quote/bound/withhold probe output; #70 and #69 were already in the previous pin `a9388fe`. For an adapter that names an instrument (the mission judge's adapter names none at this pin), irrelevant atoms are no longer dropped unless a table covers the instrument, so exemplar results before and after are not directly comparable; the exemplar judge instrument is "harness-chat") | `~> 1.18` | `https://github.com/lukegalea/ash_acceptance.git` |
| `ash_asker` | `15585e6d346a56d2d895a4de834d8bb0aeb7feae` | `main` (head after #2, 2026-12-23: a second host proven in the package's own tests; the key shape the model is told follows the host's `parts`, byte-identical for the default; `Port.Command` takes a `:guard`; 40 tests) | `~> 1.20` | `https://github.com/lukegalea/ash_asker.git` |

## Moving a pin

A pin moves only to a commit whose own tests pass upstream. Work on the packages arrives as a pull
request on the package's repository, which the harness lane reviews against its issue and against
what it does to the harness's callers. The pin then moves in its own pull request here, which names
the upstream issue it closes and shows the harness gate (`mix test`, the lint tests and codegen
checks) green on the new pin. A pin is never moved to a branch head that is not a merged commit.

## Pin log

2027-01-02: `ash_agent` `d23e0886` → `1ed8dd08` — `ash_agent#153` lets a run be repaired on a host that encrypts its output; the range since `d23e0886` also includes `#152` unfinished checks, a basis set on a create and a route that exits; `#151` a done-condition that ends its step is tried three times then a person decides; `#150` an exact stored approval basis comparison; `#149` a review check for Dependabot changes; `#148` done-condition follow-ups (a judge that exits, an unusable lease, the list checked at compile time, a blank name); and `#147` an approval basis that was retired still loads and is never written. Upstream: lukegalea/ash_agent#153, CI green.

2027-01-02: `ash_acceptance` `a9388fe` → `f3ad3e9d` and `ash_agent` `32dfc3a` → `d23e0886` — `ash_acceptance#77` binds a certified band table to the instrument named in the judge components' identities and reads only whole chat answers with a confidence in 0..1; it includes `#76` (review-status trigger fix), `#75` (the ChatCompletions adapter, now usable), `#74` (independent-review status) and `#71` (`"withhold_output" => true` on a probe observation). `#70` and `#69` were already in the previous pin `a9388fe`. The ChatCompletions adapter gives no verdict confidence, so its results stay `review`. For an adapter that names an instrument (the mission judge's adapter names none at this pin), irrelevant atoms are no longer dropped unless a table covers the instrument, so exemplar results before and after are not directly comparable; the exemplar judge instrument is "harness-chat". The harness sets `"withhold_output" => true` on newly built ticket-check probes and keeps its stripping for old rows. `ash_agent#144` lets a mission name `done_condition` only when the harness lists it in `done_conditions`; `#145` names what a judge, route or recorder raised by its type; `#146` fixes the review status trigger. The range also includes `#143` (independent-review status), `#142` (mission-level `done_condition`, already pinned at `32dfc3a`) and `#141` (a judge's account safely stored and cleaned steps of a verdict).

2027-01-02: `ash_agent` `5a84d8e` → `32dfc3a` — the mission-level done-condition (ash_agent#137, #142): a mission's `done_condition` attribute decides its runs, validated and bound by the approval only when set; the stepper uses it over the run resource's. The harness maps need no change.

2027-01-02: `ash_acceptance` `6f7bbc6` → `a9388fe` and `ash_agent` `c8f363b` → `5a84d8e` — the
BusinessExemplar's engine gaps that were small: `#69` a failed probe's reason carries the tail of its
output (ash_acceptance#66); `#70` the verdict system text follows the evidence source (#68); `#140` a
judged criterion's entry keeps the judge's cited atoms and results (ash_agent#139). The range also
includes `ash_agent` `#135` (loop guards restart after each user turn) and `ash_acceptance` `#64`
(text observations check every list). The range includes changes that alter existing behaviour
(the loop guard count, stricter text observations, and the probe-output reason); the contract pin
for ash_agent moves with the table. Upstream: lukegalea/ash_acceptance#69, #70, #64 and lukegalea/ash_agent#140, #135,
CI green.

2027-01-01: `ash_agent` `87abaf6` → `c8f363b` — `#134`: delegate's amount descriptions say
that leaving a meter out gives the most and a refusal says how to ask again; the lead
instructions tell it to leave prompt_tokens, output_tokens, tool_calls and seconds out unless a
child needs less, and the lead is republished (its delegate target digest changed; the other
role agents keep their versions). Also in the pin: `#130` the provide seam (`AshAgent.Provide`,
clock provider, not-provided refusal), `#131` a not-provided refusal can be saved, `#132` the
usage-rules check and updated rules, `#133` provide docs. Upstream: lukegalea/ash_agent#134
and the preceding merges, CI green.

2026-12-31: `ash_agent` `3632f8c` → `69071ff` — program fixes: the return waits for a map nothing
else reads (#122/#128); a park is announced only after it is recorded (#126); a step that started
without a recorded result is not run again unless the host answers (#125); an effect can ask a
person once the run is tainted. No harness code change; full suite green on the new pin.

2026-12-31: `ash_acceptance` `5b82dcc` → `6f7bbc6` — an `exunit` observation on an agent run reads
the checks envelope recorded on a `test` check and decides one committed ExUnit test by
`file::test name` or `ac` tag through `AshAcceptance.Checks` (`#61`); the ExUnit formatter records a
passing test as `passed` rather than `skipped`. Nothing in the harness uses it yet; the pin enables
the ExUnit check kind that runs the file and loads the envelope.

2026-12-30: `ash_judgments` `a8db513` → `48e8631` and `ash_acceptance` `abc4cf22` → `5b82dcc` — the
verdict question answers the instrument's confidence (`#85`) and a declared packet asks a companion
extraction for its citations (`#82`), citations are asked as one choice per atom (`#83`); the verdict
ask-again cascade records `attempts`/`asks` rows and a certified band table states the minimum
confidence it admits (`#60`); agent-run state observations and `untranslated: except:`. Both
packages move to `scoped_env` for configuration reads. The harness judge and its band tables move
with them; `ash` 3.43.2, `ash_json_api` 1.9.0 and `mint` 1.12.2 were already in the harness lock.
2026-12-23: `ash_asker` added at `3072dc8` — a new upstream package (roundtable D7 A): the shared
ontology asker, extracted from the fixture's first cut (Address with the per-type id rules,
Answer, Spend, Port.Ask). Host one is the fixture; the run machinery and the `AshAsker.Host`
behaviour follow in phase 1b/2. Nothing in the harness imports it yet; the pin enables the
fixture swap and the D7 extraction. Made public by the owner the same day.
2026-12-30: ash_agent `bf18e9e4` → `34681f1` — the acceptance record (a person can accept a
completed run, once, bound to the digest: `accepted_digest`/`accepted_by`/`accepted_at`), the
typed park payload, and cached tokens leaving the budget — `ash_agent#115`, `#120`, `#121`.
`Drive.decide(:accept)` records through it; landing requires the record.

2026-12-29: ash_agent `737b3e7` → `bf18e9e4` — typed `AshAgent.Program` (declared tool outputs,
checks between steps, `:actions` naming, preflight verdict) and the execution context for
actions run as tools — `ash_agent#116` and `#117`. Read-only trial of `Program` follows.

2026-12-23: ash_agent `bd1631c` → `737b3e7` — a mission can bound the agents its runs may delegate
to (`admitted_agents`: keys with optional version pins; `nil` keeps today's behaviour and the old
digest, `[]` admits none; part of the approval digest, set at define only; delegate refuses an
agent or version outside the list, resolved through the root run) — `ash_agent#110` via `#111`. The
harness's `missions` table takes the same column in one additive migration.
2026-12-23: ash_agent `4c07959` → `bd1631c` — a run can park for a person and resume with a note
(`ash_agent#106`), and a run that completed or failed continues as a new run (`ash_agent#103`). The
run table gains the columns that record both (two migrations); the harness's `runs` table takes the
same columns in one migration (`park_and_continue_a_run`, additive, with a unique index that lets a
run be continued once). The vendor moves `scoped_env` to v0.2.0 in `mix.lock`. This change moves the
pin only; the harness does not call the new actions yet.

2026-12-21: ash_agent `64a3610` → `4c07959` — the package gathers the facts a run's reading is made from
(`AshAgent.Run.Readings`), keeps what a done-condition read as a row (`AshAgent.Evidence`) and ships the
span store as a fragment (`AshAgent.Span`); the harness uses all three (docs/design/2026-12-21-run-readings-and-evidence.md).
No table of the package changes.

2026-12-21: ash_agent `7ecc10c` → `64a3610` — the package holds the pure rules of a review packet (`AshAgent.ReviewPacket` and its edit set and escalation rules) and the four roles as agents declared in code (`AshAgent.Roles.Agent`). The harness uses the first (docs/design/2026-12-21-review-packet.md); no table changes.

2026-12-21: ash_agent `f5b4dde` → `7ecc10c` — the package ships four fragments for what a run leaves in a
workspace (`AshAgent.Workspace`, `ToolCall`, `Checkpoint`, `Objection`), which the harness now uses in
place of its own (docs/design/2026-12-21-execution-fragments.md). A journaled call may carry
`digest_before` and `digest_after`; a mission records the code revision, policy version and evaluator
suite it was approved under (`code_revision`, `policy_version`, `evaluator_suite`: new columns); an
action may declare the files it writes (`edits:`); a grant change inside a mission's write scope is
refused. The vendor brings `scoped_env` (a git dependency, pure Elixir) in `mix.lock`.

2026-12-18: ash_agent `ce7f70c` → `f5b4dde` — a tool may declare a check of its result, run before
the model reads it (`AshAgent.ResultCheck`); no tool here declares one, and no table changes.
`ash_judgments` and `ash_acceptance` moved to their package heads; both deltas are tests only. The
same change takes the advisory releases of `ash`, `ash_sql`, `decimal`, `hpax`, `mint`, `phoenix` and
`postgrex` in `harness/mix.lock`.

2026-12-18: `ash_agent_tools`, `ash_judgments` and `ash_acceptance` moved to their package heads.
`ash_agent_tools` now depends on `ash_induction` (a git dependency, pure Elixir); the
`ash_acceptance` additions use `ash_paper` only when a host installs it, which the harness does not.

2026-12-17: ash_agent `c883537` → `ce7f70c` — the package now holds a run to what its mission's
approval names, at every call: a live run may call only the targets in `write_scope["actions"]`
(and reads answered inside the tool loop), retiring or revising a mission stops its runs at their
next call, and a run keeps the digest of the approval it started under (`approval_digest`, a new
column). A mission's envelope is one account its runs share (`runs_started`, a new column); each
bench and delegation run already defines its own mission. A scope with `"paths"` is refused unless
the mission resource names a `path_enforcer`: the harness names `Harness.Mission.PathScope`, which
every file tool already consults. A mission defined from an item that names no actions is approved
for its agent version's own tool targets, so a coding run can still call its kit; the exemplar names
its three writes as before. The agent version gains `label` (a new column). What a model call used is
recorded whatever became of its run, and a worker that renews its lease is never taken over.

2026-12-15: ash_agent `30e9862` → `c883537` — the vendored stepper used to count a turn
(`step_count`, `tool_call_count`) in a write after the one that journaled it, so a BEAM stopped
between the two recovered a turn the run had made and never counted (the chaos suite carried it
as a known defect). The fix counts the turn in the journaling write itself and stops the final
write from recounting, and keeps a live outside call's lease renewed by its worker. The harness's
`:after_record_step_before_enqueue` chaos scenario asserts the clean shape again. The vendor
brings `reactor` and `boxic_feel` as new dependencies (tool programs).

```sh
bin/setup-vendors.sh   # clones, or moves clean existing clones, to the SHAs above
```


Rules (programme "Approach"):

- Changes to vendored extensions happen **in the harness repo** as fork edits on
  the checkout; upstream when a phase explicitly says so.
- Bumping a pin = checkout a new SHA here + note the reason and date above.
- The Elixir/OTP floor is the strictest vendored requirement (`~> 1.20` in
  ash_agent) — `devenv.nix` pins Elixir 1.20.x on OTP 28, which satisfies all
  four. If a future bump declares something newer, move the pin in `devenv.nix`.

## Toolchain pin

**Toolchain: Elixir 1.20.5 on OTP 28.5.0.9** (the verified pairing) — the current nixpkgs mainline pair. `devenv.nix` pins nixpkgs to
main rev `3297d2ccc6` (2026-08-28)
(`https://github.com/NixOS/nixpkgs/archive/3297d2ccc6768c8bc31720b7c7d6bd2194446ae5.tar.gz`,
narHash `sha256-WJLsqg9FUFF58DaIzeASIXX5oCNILTqVdlVSZ5F2IPg=` — the NAR
hash of the unpacked tree, as `builtins.fetchTarball` verifies it) and
builds the toolchain on top of it:

- **Erlang 28.5.0.9** via `overrideAttrs` on `beam.interpreters.erlang_28`
  (`version`/`hash` are *builder arguments* — the generic-builder fetches
  the `OTP-${version}` GitHub tag with that hash — so `overrideAttrs`
  rebuilds it completely; `.override` only replaces drv *inputs* and would
  be a silent no-op). Hash `sha256-B1WaKO6q…` = the fetchFromGitHub NAR of
  the `OTP-28.5.0.9` tag, realized through the pinned rev's own fetch
  machinery on 2026-11-30. That same code path reproduces nixpkgs' 28.5.0.5
  pin byte-for-byte, which is the verification that makes the new pin
  trustworthy.
- **Elixir 1.20.5** via a re-import of the rev's
  `pkgs/development/interpreters/elixir/generic-builder.nix` at
  `version = "1.20.5"` (the rev's `1.20.nix` is frozen at 1.20.3 — that
  freeze is why this rev was chosen). Hash `sha256-MsRNaW…` = the
  fetchFromGitHub NAR of the `v1.20.5` tag, same provenance. Built against
  `erlang_28_5_0_9`; OTP compatibility 27–29 as the rev's 1.20.nix.

**Why the rev is this old (unchanged since 2026-11-14, P2):** the P1 pin
was `nixpkgs-26.11pre` rev `c7def046b9a8` (Nov 13 snapshot), whose
`elixir_1_20` at this nixpkgs rev is **1.20.4** — 1.20.4's type checker
crashed the BEAM non-deterministically mid-compile (even a plain
`mix run -e 'IO.inspect(…)'`). The pinned rev is the last main commit
*before* that 1.20.3 → 1.20.4 bump (`e5dfc50fe7`, 2026-08-28); an A/B on
the same rev across two hosts proved the rev is innocent — the crash
class is the toolchain *version*, so the rev stays and the toolchain
moves to the current mainline pair on top of it (above).

## The 11-14 `:safe`-decode incident (why `HarnessTerm` exists)

The harness's `:term`-typed storage attributes (`ModelCall.input/output/usage`,
`Mission.spec`, `RepoFile.content`) use `Harness.Type.HarnessTerm` — the same
bytea external term, decoded **without** the `:safe` flag. Rationale in the
module docs: every term stored is produced by the harness itself (closed loop,
local single-tenant dev store), so an unflagged `binary_to_term/1` is not a
realistic injection risk, and the safe decode proved non-deterministic on the
pinned toolchain. The vendored extensions declare no `:term` storage
attributes (checked 2026-11-14), so the hazard surface is the harness's own
types. (The 2026-11-14 incident surfaced on the original development host and

2026-12-23: `ash_asker` moved `3072dc8` → `281db97` — the second cut (roundtable D7 A, phase 2): the
host behaviour, the run machinery as an Ash domain, the toolset, the evidence re-run and the two
Mix tasks. The fixture is host one and adopts it in the next change; nothing else imports it.
Upstream: lukegalea/ash_asker#1, CI green.

2026-12-23: `ash_asker` moved `281db97` → `15585e6` — phase 3 (roundtable D7 A): a second host in
the package's own tests (its own tables and actor, the p2p item id rule). It found that the text
shown to the model for a source key was the first host's whatever the host's `parts`; it now
follows them, and is byte-identical for the fixture's. The fixture's ref moves with it. Upstream:
lukegalea/ash_asker#2, CI green.

2026-12-31: `ash_agent` moved `69071ff` → `87abaf6` — :fs is legal on a `read_only?`
action (only `:tasks` refused): reading a file does not modify the environment, and
refusing the honest declaration would leave the world unrecorded where it is most
useful. ADR 0101 accepted with this narrowing. The harness's file-reading reads
(`Harness.RepoFile`) declare `needs: [:fs]`; the shell-class tools declare
`needs: [:tasks]`. Upstream: lukegalea/ash_agent#129, CI green.

2026-12-30: `ash_agent` moved `34681f1` → `3632f8c` — `needs` and `fails` on the
effects declaration (ADR 0101, proposed): the closed set `[:clock, :random, :http, :llm, :fs, :tasks]`
enforced by the option's schema, `read_only?` never needs `:fs`/`:tasks`, a `fails` entry defines
`exception/1`, `to_map/1` writes both only when declared so digests hold. The harness's own
declarations gain `needs:` where the action reaches outside (memory_search: `:http` to the
embeddings service; delegate: `:tasks` — it enqueues the run's Oban steps). Upstream:
lukegalea/ash_agent#124, CI green.

2026-12-30: `ash_agent_tools` moved `7ad43c9` → `0ffe583` — `describe_action/2` reports the
action's effects declaration (`effects` always present; `nil` is "no declaration or ash_agent not
loaded", never "no effects"), legend entries for `effects.needs`/`effects.fails`, `ash_agent`
behind the optional-concept gate (`Availability`), `scoped_env` loses its test-only restriction
(coherence with ash_agent's own spec). Consumes ash_agent#124 (the ref pin dropped in
ash_agent_tools master after the merge). Upstream: lukegalea/ash_agent_tools#75 + the
ref-pin drop (CI green), CI green.

2026-12-23: `ash_agent_tools` moved `dd0797a` → `7ad43c9` — the optional modules (`AshBpmn`,
`AshDecisions`) are declared, so a path dependency no longer reprints their compile warnings on
every mix run; the second compile of such a project prints nothing. The harness never hit it
directly (the vendored tree warns only inside path-dependency projects); the asker's fixture build
did. Closes ash_agent_tools#71. Upstream: lukegalea/ash_agent_tools#72, CI green.
