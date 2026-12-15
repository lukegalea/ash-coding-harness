# F13: per-run note quotas

prompt:
  Runs can be given a note quota. Add a resource `Harness.NoteQuota` (table
  `note_quotas`) with a required public uuid `run_id` (one quota per run: unique
  in the database and as an Ash identity), a required public integer
  `max_notes` that must be at least 1, and a public creation timestamp
  `inserted_at`. Give it a `:read` action and a create action `:set` that
  accepts `run_id` and `max_notes` and is an upsert on the run: setting the
  quota of a run that already has one changes its `max_notes` instead of
  failing. Only owners may set or read quotas. On `Harness.NoteQuota` add a public
  `notes` relationship (the notes whose `run_id` equals the quota's `run_id`,
  not whose id does), a public aggregate `used` (how many notes the run has) and
  a public integer calculation `remaining` (`max_notes - used`, never below 0).
  On `Harness.Note`, `:record` must fail with an Ash invalid error whose
  message mentions the quota when the note's run already has `max_notes` notes
  or more; notes without a `run_id`, and notes of a run with no quota, are
  unlimited. Lowering a quota below the number of notes the run already has is
  allowed (the run just cannot add more). Register the resource in the domain,
  generate the migration and add unit tests. Do not commit.
