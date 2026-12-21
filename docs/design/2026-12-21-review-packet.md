# A write that waits for approval has a packet

Status: built in this change. The package pin moves from `7ecc10c` to `64a3610`
(`AshAgent.ReviewPacket`, `AshAgent.ReviewPacket.EditSet`, `AshAgent.ReviewPacket.Escalation`,
and the role agents the next change uses). No table changes, no new dependency.

## What was observed

A person who approves a write sees, today, what the run's journal holds and what the approval row
says. Nothing puts them side by side: which action would run and what it declares, why it was
asked for, with which arguments, which files the run has changed so far, and whether the approval
still binds the request. The package now owns the rules that turn those facts into sections, and
holds no table; a host reads and hands over.

## The decision

- **The host reads, the package shapes.** `Harness.Execution.ReviewPacket.build/3` reads the
  invocation (as the actor given: a reader who may not read it gets `:unreadable`, never an
  empty or a current section), its stored arguments, the run and the edit set, and calls
  `AshAgent.ReviewPacket` for each section. Nothing in the harness decides what a section says.
- **The sections are the ones the harness has facts for:** target, reason, arguments, edits,
  digest, currency, evidence. The package's decisions, due, escalation and questions are about
  decision records, approval tasks and information requests that the harness does not have, so
  they are not offered rather than offered empty ("none" is a claim).
- **The edit set is the journal's.** `Harness.Execution.EditSet` reads `Harness.Edit.Set` (the
  durable set from the digests on each journaled edit) and hands each file's digests to
  `AshAgent.ReviewPacket.EditSet`. The digest is the package's keyed digest over the files'
  digests, under `Harness.Execution.DigestKey`: the same whoever reads it, and nothing in it
  moves unless a file does.
- **An incomplete set has no digest.** The journal holds digests for what the edit tools wrote.
  A call that may write without them (`shell`, `rewrite`, a catalog verb of the `effect` class)
  makes the set `file_edits_not_recorded`: the files it names are listed, the set says it is not
  whole, and no digest is offered. A read-only catalog verb does not. A run with no edits yet has
  an empty, complete, sealed set: what an approval then binds is "nothing written yet".
- **Currency is the approval's own check** (`AshAgent.Invocation.Approval.stale_reason/2`).

## What it does not do

- The edit-set digest is not bound by the approval: the invocation has no column for it, so a
  file that changes after the packet is shown is not a staleness reason here. A reader sees the
  digest and can compare; binding it is a column and a decision, and has no second reader yet.
- The footprint names what the target declares. Writes are not compared with it: the harness
  journals files, not record writes by run, so there is nothing to compare.
- Evidence is the run only. The harness records no decisions or observations to cite.

## Tests

`test/harness/execution/review_packet_test.exs`: the sections of a pending write (a sensitive
argument is named and never shown), a decided request has no packet, an unreadable request is
unreadable in every section, the edit list and files, the digest equals the current digest and
moves with the files, an empty set is sealed, an unjournaled writer leaves the set unsealed, a
read-only verb does not, and a request with no run has no set.
