# H6: the loop guards end real runs that are making progress

prompt:
  In real runs the loop guard sometimes ends a run with `rerun_failing` after
  four test runs in a row with no edit between them, although those test runs
  passed; and an edit that was refused (an `ok: false` reply) is counted as an
  edit and resets the repeat counters, so a loop around a failing edit is
  never caught. The same guards behave correctly on bare results built by hand
  in unit tests. Find the cause and fix it with the smallest change in this
  repository's code. Do not commit.

setup: fixtures/h6.patch

check: checks/h6.exs
