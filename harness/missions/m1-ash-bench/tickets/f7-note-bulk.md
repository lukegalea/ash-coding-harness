# F7: record many notes at once

prompt:
  Add a generic action `:record_many` to `Harness.Note`. It takes a required
  argument `texts` (a list of strings) and an optional `run_id` (uuid), and returns
  the list of notes it created, in the order of `texts`, each with that `run_id`.
  It is all-or-nothing: if any text is blank (empty or only whitespace), or the list
  is empty, or it has more than 50 texts, the call fails with an Ash invalid error
  and creates no note at all. Only owners may use it: keep the owners-only policy
  (an actor without the owner role must be forbidden and create nothing). Add unit
  tests. Do not commit.
