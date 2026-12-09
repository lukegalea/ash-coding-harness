# H3: the suite classifier names failures that did not happen

prompt:
  `Harness.Bench.Suite` is meant to name the test files that failed in an
  ExUnit run's output, and to call a run whose only failure is the known pool
  flake a flake. It names files that did not fail: when the build printed a
  compiler warning or a stack trace that mentions a test file, a run whose
  only failure is the flake comes out as a plain failure. Find the cause and
  fix it with the smallest change. Do not commit.

setup: fixtures/h3.patch

check: checks/h3.exs
