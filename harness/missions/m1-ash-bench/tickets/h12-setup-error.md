# H12: a run that dies in setup_all reports no cause

prompt:
  When a test run dies in a `setup_all` callback (an unmigrated test database
  is the usual case), `Harness.Tools.TestReport.parse/1` reports no cause:
  `summary_found` is false and `tail` is a wall of compiler warnings, so the
  model never reads that the fix is to migrate. The report should carry the
  first `setup_all` failure's message, without its stacktrace and at most
  six lines, under a new `:setup_error` key (nil when there was none), and
  the tail of a run without a summary should not consist of compiler
  `warning:` blocks (a block runs from the `warning:` line through its `└─`
  location line); when dropping them would leave nothing, keep the raw tail.
  Do not commit.

setup: fixtures/h12.patch

check: checks/h12.exs
