# F8: auditors may read notes, but not their text

prompt:
  Introduce an `auditor` role for `Harness.Note`. An actor whose roles are exactly
  `["auditor"]` may read notes but must never see their `text`: when an auditor
  reads notes the `text` field comes back as a forbidden field
  (`%Ash.ForbiddenField{}`) while `id`, `run_id` and `recorded_at` are visible.
  Auditors may not create notes: `:record` stays owners-only. Owners (roles exactly
  `["owner"]`) keep full access and see the text. An actor with any other roles, or
  none, must still be unable to read or create notes. The existing policy tests
  must keep passing. Add unit tests. Do not commit.
