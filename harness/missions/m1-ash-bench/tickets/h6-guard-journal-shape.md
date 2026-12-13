# H6: the loop guards cannot see a live run's tool results

prompt:
  In real runs the loop guards never see a tool result fail: four genuinely
  failing test runs in a row with no edit between them do not end the run with
  `rerun_failing`, and an edit that was refused (an `ok: false` reply) counts
  as a successful edit and resets the repeat counters, so a loop around a
  failing edit is never caught. The same guards behave correctly on bare
  results built by hand in unit tests. Find the cause and fix it with the
  smallest change in this repository's code. Do not commit.

setup: fixtures/h6.patch

check: checks/h6.exs
