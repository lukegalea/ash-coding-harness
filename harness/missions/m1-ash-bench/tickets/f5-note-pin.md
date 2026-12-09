# F5: pin notes, at most three per run

prompt:
  Add a public boolean attribute `pinned` to `Harness.Note` (default false, never
  nil) and two update actions: `:pin` sets it to true and `:unpin` sets it to false.
  Pinning is limited: a run may have at most three pinned notes. Pinning a fourth
  note of the same `run_id` must fail with an Ash invalid error whose message
  mentions the limit; notes that have no `run_id` count together as one group.
  Pinning a note that is already pinned is allowed and is not counted as a fourth
  note. Unpinning frees the slot. Only owners may pin or unpin: keep the existing
  owners-only policy. Generate the migration and add unit tests. Do not commit.
