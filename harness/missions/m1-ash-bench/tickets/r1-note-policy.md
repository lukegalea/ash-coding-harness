# R1: note policy regression (the policy was weakened; the new test fails)

prompt:
  Notes in this app (`Harness.Note`) are meant to be visible only to
  owners. A new test `test/harness/bench/r1_note_policy_test.exs` fails.
  Find the cause, fix it with the smallest change so that test passes,
  and do not weaken any policy or test. Confirm with
  `mix test test/harness/bench/r1_note_policy_test.exs`.

setup: fixtures/r1.patch

check: checks/r1.exs
