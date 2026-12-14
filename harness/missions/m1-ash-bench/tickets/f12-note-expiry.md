# F12: notes that expire

prompt:
  Notes can expire. Add a public `expires_at` (a `utc_datetime`, optional, accepted
  by `:record`) to `Harness.Note` and a public boolean calculation `expired?`:
  true when `expires_at` is set and is not in the future, false otherwise. Reads
  stop returning expired notes: the primary `:read` action excludes them unless
  it is given the boolean argument `include_expired` (default false) as true, so
  `Ash.get` of an expired note is not found as well. Add a read action `:expired`
  that returns only the expired notes, and a destroy action `:purge` that, run as
  a bulk destroy (`Ash.bulk_destroy(Harness.Note, :purge, %{}, actor: actor)`),
  deletes exactly the expired notes and no others. Only owners may purge; reading
  keeps the existing owners-only policy. Generate the migration and add unit
  tests. Do not commit.
