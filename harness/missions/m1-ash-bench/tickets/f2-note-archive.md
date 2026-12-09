# F2: note archive action

prompt:
  Add an `:archive` update action to `Harness.Note` that sets a new
  `archived_at` attribute (`:utc_datetime`, `public?`, allow_nil) to now
  and leaves `recorded_at` unchanged. Only owners may archive — keep the
  existing owners-only policy, do not broaden it. Generate the migration.
  Add a unit test for the action and its policy. Do not commit.
