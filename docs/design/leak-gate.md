# The leak gate

This repository is the only origin of the harness's code and it is public, so
the thing that kept private detail out (a sanitising step between two
repositories) is replaced by a check every change passes: `scripts/leak-gate.sh`.
It runs in CI on every pull request and on every push to `main`
(`.github/workflows/leak-gate.yml`), and locally before a push
(`scripts/hooks/pre-push`, installed once per clone by `scripts/install-hooks.sh`).

## What it scans

For the range `base...head` (a pull request's base and head; a push's before and
after; a local push's remote ref and the local commit):

- the **added lines** of the diff;
- the **names of added or renamed files**;
- **every commit message** in `base..head`;
- the **pull request title and body** (CI passes them through the environment
  and a temp file, never into the shell).

Only what is new is scanned, so history is not re-litigated; a hit in new work is
fixed in that work.

## Two rule sets

**Committed rules** are shapes, safe to publish: private address ranges
(`10/8`, `172.16/12`, `192.168/16`, `100.64/10`; loopback and version numbers
are fine), a named person's home directory (placeholders such as `runner`,
`vscode` and shell variables are fine), key-shaped tokens (API keys, GitHub
tokens, private-key blocks, long bearer tokens), a section mark followed by a
digit (a reference into a private document), and file names that should never be
committed (`.env`, keys, certificates, a `*HANDOFF*.md`, a root `tickets/`,
`journals/` or `private-docs/`).

**The term list** is names that must not appear: private hosts and serves,
internal ticket prefixes, the private domain terms. It is **not in this
repository**, because a list of what to hide, committed to a public repository,
publishes it. It is the repository secret `LEAK_GATE_TERMS` in CI and a file
outside the repository locally (`~/.config/ash-coding-harness/leak-terms.txt`, or
`--terms FILE`, or the environment variable). One extended regex per line, `#`
for comments; a `\b` means a word boundary over letters and digits only, so `_`,
`-` and `.` separate words. To change the list, change the local file and
re-set the secret from it.

## Three properties that matter

- **It never prints what matched.** The report is `LEAK <rule> <file>:<line>`.
  The logs of a public repository are public; echoing a hit would publish the
  leak the gate exists to stop. Terms are reported by position (`term-N`), not by
  name.
- **It fails closed.** In CI, a missing term list is exit status 2, not a pass.
  A fork's pull request has no secrets, so it fails too; this repository takes no
  outside changes.
- **It tests itself.** `scripts/leak-gate.sh --self-test` builds scratch
  repositories with a planted leak per rule (assembled at run time, so the script
  never contains one) and checks that each is caught, that clean text, loopback
  and version strings are not, that a term is matched as a word, that the output
  never echoes the plant, and that a missing list fails closed. CI runs it before
  the real scan.

## Required check

`leak-gate` and `gate` are required status checks on `main`, enforced for admins: a pull
request cannot merge until both are green. `gate` (`.github/workflows/gate.yml`) is the
harness's own gate: format, a compile with no non-vendor warnings, `ash.codegen --check`,
`ash_agent.domain_map --check` and the full `mix test` against Postgres with pgvector, on the
runner's Elixir 1.20.5 and OTP 28. Both were proven with a throwaway PR that failed them.

## What it does not do

- It is a pattern gate. It cannot recognise a leak it has no pattern for, such as
  a private design described in new words. The term list is only as good as its
  last update; add to it when a leak is found.
- It does not rewrite history. Commits from before the gate that carry a name
  (one commit message and one old file version name a removed private variable)
  stay in the log.
- A bypass is a decision, not an accident: pushing with `--no-verify` skips only
  the local hook, and CI still runs.
