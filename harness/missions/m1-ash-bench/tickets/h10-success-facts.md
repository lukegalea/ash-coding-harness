# H10: the mined mechanism shares leave out the rejected edits

prompt:
  The success-pattern templates (`Harness.Induction.SuccessPatterns`) read
  too well: a cluster's mechanism distribution says `text` about 95%, while
  the live router's bands (text 74-82%, symbol about 7%) are shares of ALL
  `apply_edit` calls and a fifth of the calls are rejected. The per-run
  counts come from `Harness.Induction.SuccessPatterns.Facts.of/1`, which
  counts only the calls whose route succeeded. Count every `apply_edit`
  call: an ok route under its mechanism tag (`"unset"` when the route set
  none), and every call that is not an ok route (a route rejection or a
  failed call) under `"rejected"`. The `files` it returns stay as they are.
  Do not commit.

setup: fixtures/h10.patch

check: checks/h10.exs
