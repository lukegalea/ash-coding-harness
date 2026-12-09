# F6: notes with a key, and an upsert by key

prompt:
  Notes can now be addressed by a key. Add a public string attribute `key` to
  `Harness.Note` (nil allowed) and make the pair (`run_id`, `key`) unique, enforced
  by the database: two notes of the same run cannot share a key, the same key in
  another run is fine, and notes with no key, or with no `run_id`, never conflict
  with each other. `:record` must accept `key`, and recording a duplicate must fail
  with an Ash invalid error. Add a create action `:upsert` accepting `text`,
  `run_id` and `key` that, when a note with the same run and key already exists,
  updates only its `text` (same id, same `recorded_at`), and otherwise creates the
  note. Only owners may use it: keep the owners-only policy. Generate the migration
  and add unit tests. Do not commit.
