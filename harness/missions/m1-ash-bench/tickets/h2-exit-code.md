# H2: no tool result from a real run records an exit code

prompt:
  The memory extractor records an exit code for each tool result in a run's
  journal, and the promotion gate trusts it. For results taken from a real
  run's journal the recorded exit code is always missing (nil), even for test
  runs that passed or failed with a known exit status, so no memory is ever
  promoted from a real run. Results built by hand in the unit tests are read
  correctly. Find the cause and fix it with the smallest change. Do not
  commit.

setup: fixtures/h2.patch

check: checks/h2.exs
