# C1: two test-output defects in two modules

prompt:
  Two independent defects, each in its own module; fix both, each with the smallest change, and
  leave the other module alone while you work on one.
  (1) `Harness.Bench.Suite` is meant to name the test files that failed in an
      ExUnit run's output, and to call a run whose only failure is the known pool
      flake a flake. It names files that did not fail: when the build printed a
      compiler warning or a stack trace that mentions a test file, a run whose
      only failure is the flake comes out as a plain failure. Find the cause and
      fix it with the smallest change. Do not commit.
  (2) When a test run dies in a `setup_all` callback (an unmigrated test database
      is the usual case), `Harness.Tools.TestReport.parse/1` reports no cause:
      `summary_found` is false and `tail` is a wall of compiler warnings, so the
      model never reads that the fix is to migrate. The report should carry the
      first `setup_all` failure's message, without its stacktrace and at most
      six lines, under a new `:setup_error` key (nil when there was none), and
      the tail of a run without a summary should not consist of compiler
      `warning:` blocks (a block runs from the `warning:` line through its `└─`
      location line); when dropping them would leave nothing, keep the raw tail.
      Do not commit.

setup: fixtures/c1.patch

check: checks/c1.exs
